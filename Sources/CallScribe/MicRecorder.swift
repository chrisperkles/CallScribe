import Foundation
import AVFoundation
import OSLog
import os
import ObjCExceptionCatcher

/// Records the default input device to its own file, so the transcript can tell
/// your voice apart from the other side of the call.
///
/// @unchecked: control state is only touched on the main thread; the tap block
/// gets its own reference to the file and reaches `writeFailure` under a lock.
final class MicRecorder: @unchecked Sendable {

    private let log = Logger(subsystem: "at.skyline.CallScribe", category: "Mic")
    private var engine: AVAudioEngine?
    private var destination: URL?
    private var file: AVAudioFile?
    private let writeFailure = OSAllocatedUnfairLock<Error?>(initialState: nil)
    private var configurationObserver: NSObjectProtocol?

    private(set) var isRunning = false

    static func requestAccess() async -> Bool {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { return true }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Blocking variant for the command-line self-test.
    static func requestAccessSynchronously() -> Bool {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { return true }
        let semaphore = DispatchSemaphore(value: 0)
        let result = Box()
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            result.value = granted
            semaphore.signal()
        }
        semaphore.wait()
        return result.value
    }

    func start(writingTo url: URL) throws {
        precondition(!isRunning)

        destination = url
        do {
            try attachAndStart()
        } catch {
            tearDownEngine()
            file = nil
            destination = nil
            try? FileManager.default.removeItem(at: url)
            throw error
        }

        isRunning = true
    }

    @discardableResult
    func stop() -> Error? {
        guard isRunning else { return nil }
        isRunning = false

        tearDownEngine()
        file = nil
        destination = nil

        return writeFailure.withLock { failure in
            defer { failure = nil }
            return failure
        }
    }

    // MARK: - Internals

    private func attachAndStart() throws {
        do {
            try startFreshEngine()
        } catch {
            // The input can change format between reading it and tapping it:
            // a Bluetooth headset switching profile as the mic opens does exactly
            // that. A second engine sees the settled format.
            log.notice("Mic start failed, retrying on a fresh engine: \(error.localizedDescription, privacy: .public)")
            Diagnostics.note("Mic start failed, retrying on a fresh engine: \(Diagnostics.describe(error).description)")
            try startFreshEngine()
        }
    }

    /// A new engine per start binds to the current default input at its current
    /// format. One kept alive since launch can report a stale format (a headset
    /// last seen at 24 kHz, now running at 48 kHz), and tapping it with that
    /// format raises an Objective-C exception.
    private func startFreshEngine() throws {
        tearDownEngine()

        let engine = AVAudioEngine()
        var input: AVAudioInputNode!
        var exceptionError: NSError?
        guard CSCatchObjCException({ input = engine.inputNode }, &exceptionError) else {
            throw exceptionError ?? NSError(domain: "at.skyline.CallScribe", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Could not attach to the microphone"])
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "at.skyline.CallScribe", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Input device reported an unusable format — is a microphone connected?"
            ])
        }

        if file == nil, let destination {
            file = try AVAudioFile(
                forWriting: destination,
                settings: format.settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved)
        }
        guard let file else { return }

        // After a device switch the hardware format can differ from the file's;
        // convert live rather than abandon the rest of the recording.
        let converter = format == file.processingFormat
            ? nil
            : AVAudioConverter(from: format, to: file.processingFormat)
        // A 3-channel input (the built-in mic array while a call app runs voice
        // processing on it) has a discrete layout the converter can't map onto
        // mono: it leaves the channel map at [-1] and writes digital silence
        // without an error. 47 minutes of a call were lost that way after
        // AirPods disconnected (2026-11-24). Take the first input channel.
        if let converter, converter.channelMap.contains(-1) {
            let last = Int(format.channelCount) - 1
            converter.channelMap = (0..<Int(file.processingFormat.channelCount)).map { min($0, last) as NSNumber }
            log.notice("Mic switched to \(format.channelCount) channels; recording channel 1")
            Diagnostics.note("Mic switched to \(format.channelCount) channels at \(Int(format.sampleRate)) Hz; recording channel 1")
        }

        // The block holds the file itself rather than reading `self.file`, so
        // a buffer still in flight after `stop()` never races the property.
        let installed = CSCatchObjCException({
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                self?.write(buffer, to: file, through: converter)
            }
            engine.prepare()
        }, &exceptionError)
        guard installed else {
            throw exceptionError ?? NSError(domain: "at.skyline.CallScribe", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Could not attach to the microphone"])
        }

        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine

        // Sleep/wake or an input-device switch stops the engine without a peep;
        // without this the UI keeps counting while nothing is written.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    private func tearDownEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    private func handleConfigurationChange() {
        guard isRunning else { return }
        do {
            try attachAndStart()
            log.info("Mic capture restarted after a configuration change")
            Diagnostics.note("Mic restarted after a device change; input now \(Diagnostics.audioDevices()["input"] ?? "?")")
        } catch {
            writeFailure.withLock { $0 = $0 ?? error }
            log.error("Mic restart after configuration change failed: \(error.localizedDescription, privacy: .public)")
            Diagnostics.note("Mic restart after a device change failed: \(Diagnostics.describe(error).description)")
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile, through converter: AVAudioConverter?) {
        guard writeFailure.withLock({ $0 == nil }) else { return }
        do {
            if let converter {
                try file.write(from: converter.convertLive(buffer))
            } else {
                try file.write(from: buffer)
            }
        } catch {
            writeFailure.withLock { $0 = error }
            log.error("Mic write failed: \(error.localizedDescription, privacy: .public)")
            Diagnostics.note("Mic write failed: \(Diagnostics.describe(error).description)")
        }
    }
}


/// Tiny reference cell so a completion handler can hand a value back across a semaphore.
private final class Box: @unchecked Sendable {
    var value = false
}
