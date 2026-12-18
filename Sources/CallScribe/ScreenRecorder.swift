import AppKit
import AVFoundation
import ScreenCaptureKit
import UserNotifications

/// "Record Screen" and "Record Window": the person points at a display or a
/// window in macOS's own picker, and screen and sound go into one video.
///
/// On its own the video goes to Recordings/CallScribe/Screen Recordings.
/// Added to a running call ("Add Video"), it goes into that call's folder as
/// "video 00.12.34 – Zoom.mp4", named after where in the call it starts, and
/// ends with the call. Nothing is transcribed from the video: the call's own
/// tracks are.
@MainActor
final class ScreenRecorder: NSObject, ObservableObject {

    enum Target {
        case screen
        case window
    }

    enum State: Equatable {
        case idle
        case picking
        case starting
        case recording(since: Date)
        case saving
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    /// The call or room recording a video belongs to.
    struct CallLink: Equatable {
        let directory: URL
        let since: Date
    }

    /// The call the video being picked or recorded belongs to; nil on its own.
    @Published private(set) var call: CallLink?

    /// Whether that call is still being recorded (set by AppState). A video
    /// whose call ended while it was starting is stopped at once.
    var isCallRecording: (CallLink) -> Bool = { _ in true }

    /// Put what the Mac plays into the video.
    @Published var recordsSystemAudio = UserDefaults.standard.object(forKey: "screenSystemAudio") as? Bool ?? true {
        didSet { UserDefaults.standard.set(recordsSystemAudio, forKey: "screenSystemAudio") }
    }

    /// Put the microphone into the video.
    @Published var recordsMicrophone = UserDefaults.standard.object(forKey: "screenMicrophone") as? Bool ?? true {
        didSet { UserDefaults.standard.set(recordsMicrophone, forKey: "screenMicrophone") }
    }

    /// Resolution and size of the finished video.
    @Published var quality = VideoQuality(rawValue: UserDefaults.standard.string(forKey: "screenQuality") ?? "") ?? .standard {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "screenQuality") }
    }

    /// A finished video being made smaller, 0…1; nil when none is.
    @Published private(set) var shrinking: Double?

    private var capture: ScreenCapture?
    /// The quality the running recording was started with.
    private var captureQuality = VideoQuality.standard
    /// The save in progress, for whoever has to wait for the file.
    private var saving: Task<Void, Never>?
    /// The quality each call video was recorded at, by call folder and file
    /// name, for making it smaller once the call is transcribed.
    private var callVideoQualities: [URL: [String: VideoQuality]] = [:]
    private let folder: () -> URL

    init(folder: @escaping () -> URL) {
        self.folder = folder
        super.init()
        // Copies a quit cut short; their originals are untouched.
        VideoCompressor.removeLeftovers(in: folder().appendingPathComponent("Screen Recordings", isDirectory: true))
    }

    static let folderName = "Screen Recordings"

    var isActive: Bool {
        switch state {
        case .idle, .failed: return false
        case .picking, .starting, .recording, .saving: return true
        }
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    // MARK: - Picking

    func pick(_ target: Target, for call: CallLink? = nil) {
        guard !isActive else { return }
        self.call = call

        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = target == .screen
            ? [.singleDisplay]
            : [.singleWindow, .singleApplication]
        // Our own panel is not something to record.
        configuration.excludedBundleIDs = [Bundle.main.bundleIdentifier].compactMap { $0 }
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        // Control Center would otherwise offer CallScribe as a sharing target
        // on its own, outside the panel.
        picker.maximumStreamCount = 0
        picker.add(self)
        picker.isActive = true

        state = .picking
        // The panel would sit on top of what the person wants to point at.
        NSApp.keyWindow?.close()
        picker.present(using: target == .screen ? .display : .window)
    }

    func cancelPicking() {
        guard state == .picking else { return }
        endPicking()
        call = nil
        state = .idle
    }

    private func endPicking() {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
    }

    // MARK: - Recording

    private func begin(with filter: SCContentFilter) async {
        guard state == .picking else { return }
        endPicking()
        // The call ended while the picker was open: don't recreate its folder.
        if let call, !isCallRecording(call) {
            self.call = nil
            state = .idle
            return
        }
        state = .starting
        saving = nil

        let subject = Self.subject(of: filter)
        let directory: URL
        let file: URL
        if let call {
            directory = call.directory
            let offset = Transcriber.clock(Date().timeIntervalSince(call.since))
                .replacingOccurrences(of: ":", with: ".")
            file = Self.unused(directory.appendingPathComponent("video \(offset) – \(subject).mp4"))
        } else {
            directory = folder().appendingPathComponent(Self.folderName, isDirectory: true)
            file = Self.unused(directory.appendingPathComponent(
                "\(Timestamps.sessionName(Date())) – \(subject).mp4"))
        }

        var options = ScreenCapture.Options()
        options.systemAudio = recordsSystemAudio
        options.microphone = recordsMicrophone
        options.longestSide = quality.longestSide
        captureQuality = quality
        if let call {
            callVideoQualities[call.directory, default: [:]][file.lastPathComponent] = quality
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let capture = ScreenCapture(filter: filter, options: options, file: file)
            capture.onEndedByItself = { [weak self] error in
                Task { @MainActor in await self?.endedByItself(error) }
            }
            self.capture = capture
            try await capture.start()
            state = .recording(since: Date())
            Diagnostics.note("Video started: \(call != nil ? "added to a call" : "on its own"), "
                + "\(quality), sound \(options.systemAudio ? "on" : "off"), mic \(options.microphone ? "on" : "off")")
            if capture.isFinished {
                // Ended while starting (the window closed): its report came
                // too early to be acted on.
                await endedByItself(capture.finishError)
            } else if let call, !isCallRecording(call) {
                // The call ended while the stream was starting: its folder is
                // about to be transcribed and renamed, so don't keep writing into it.
                stop()
            }
        } catch {
            capture = nil
            call = nil
            Diagnostics.report(.error, "video.start", "The video didn't start", error: error)
            state = .failed(Self.explain(error))
        }
    }

    /// Ends the video belonging to the call in `directory`, whatever stage it
    /// is in, and returns a task that finishes once its file is complete —
    /// nil when there is nothing to wait for.
    func finishVideo(ofCallIn directory: URL) -> Task<Void, Never>? {
        guard let call, call.directory == directory else { return nil }
        switch state {
        case .picking:
            cancelPicking()
            return nil
        case .starting:
            // begin() stops it as soon as it has started, since the call
            // is over by then; wait for that, then for the save.
            return Task { @MainActor in
                while self.state == .starting {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                await self.saving?.value
            }
        case .recording:
            return stop()
        case .saving:
            return saving
        case .idle, .failed:
            return nil
        }
    }

    /// The quality each video of a call was recorded at, by file name; forgotten afterwards.
    func takeVideoQualities(ofCallIn directory: URL) -> [String: VideoQuality] {
        callVideoQualities.removeValue(forKey: directory) ?? [:]
    }

    /// Ends the video. The returned task finishes once the file is complete,
    /// for a call that must not rename its folder before then.
    @discardableResult
    func stop() -> Task<Void, Never>? {
        guard isRecording, let capture else { return nil }
        state = .saving
        let task = Task {
            do {
                try await capture.stop()
                saved(capture.file, duration: capture.duration)
            } catch {
                failed(error, file: capture.file)
            }
        }
        saving = task
        return task
    }

    /// Quitting or sleeping: finish the file before the process or the
    /// displays go away. Blocks the main thread for at most a few seconds.
    func stopAndWait() {
        switch state {
        case .picking:
            cancelPicking()
            return
        case .starting:
            // Let it start, so there is something to stop.
            spin(until: { self.state != .starting }, seconds: 3)
        default:
            break
        }
        guard isRecording, let capture else {
            // Already saving: just let that finish.
            if state == .saving { spin(until: { self.state != .saving }, seconds: 6) }
            return
        }
        state = .saving
        final class Outcome: @unchecked Sendable { var done = false; var error: Error? }
        let outcome = Outcome()
        Task.detached {
            do { try await capture.stop(timeout: 5) } catch { outcome.error = error }
            await MainActor.run { outcome.done = true }
        }
        spin(until: { outcome.done }, seconds: 6)
        if let error = outcome.error ?? (outcome.done ? nil : ScreenCapture.Failure.timedOut) {
            failed(error, file: capture.file)
        } else {
            saved(capture.file, duration: capture.duration, reveal: false)
        }
    }

    /// Runs the main run loop until `condition` holds or time is up.
    private func spin(until condition: () -> Bool, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    private func endedByItself(_ error: Error?) async {
        guard let capture, isRecording else { return }
        state = .saving
        Diagnostics.note("Video ended by itself" + (error.map { " (\(Diagnostics.describe($0).description))" } ?? ""))
        // After an error the file may exist without being a finished movie.
        if let error, !(await Self.isPlayable(capture.file)) {
            failed(error, file: capture.file)
        } else {
            saved(capture.file, duration: capture.duration)
        }
    }

    private static func isPlayable(_ file: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        let asset = AVURLAsset(url: file)
        guard let playable = try? await asset.load(.isPlayable),
              let duration = try? await asset.load(.duration) else { return false }
        return playable && duration.seconds > 0
    }

    private func saved(_ file: URL, duration: TimeInterval, reveal: Bool = true) {
        let withCall = call != nil
        Diagnostics.note("Video saved: \(Transcriber.clock(duration))")
        capture = nil
        call = nil
        state = .idle
        let length = Transcriber.clock(duration)
        let name = file.deletingPathExtension().lastPathComponent
        if withCall {
            // Made smaller with the call's audio, once its folder has its title;
            // the call's own "Transcript ready" follows.
            notify(title: "Video saved with the call", body: "\(name) · \(length)")
            return
        }
        let finish = { @MainActor [weak self] in
            self?.notify(title: "Screen recording saved", body: "\(name) · \(length)")
            if reveal { NSWorkspace.shared.activateFileViewerSelecting([file]) }
        }
        guard captureQuality.recompresses else { return finish() }

        // The panel shows the progress; a new recording can start meanwhile.
        let quality = captureQuality
        shrinking = 0
        Task.detached(priority: .utility) { [weak self] in
            await VideoCompressor.compress(file, quality: quality) { fraction in
                Task { @MainActor in self?.shrinking = fraction }
            }
            await MainActor.run {
                self?.shrinking = nil
                finish()
            }
        }
    }

    private func failed(_ error: Error, file: URL) {
        capture = nil
        call = nil
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        Diagnostics.report(.error, "video", "The video couldn't be saved", error: error,
                           context: ["fileBytes": String(size)])
        if size == 0 { try? FileManager.default.removeItem(at: file) }
        state = .failed(Self.explain(error))
    }

    func dismissError() {
        if case .failed = state { state = .idle }
    }

    // MARK: - Helpers

    /// The URL itself, or with " 2", " 3" … when a file of that name exists
    /// (two videos of one call in the same second).
    private static func unused(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        for n in 2... {
            let candidate = url.deletingLastPathComponent()
                .appendingPathComponent("\(base) \(n)").appendingPathExtension(url.pathExtension)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return url
    }

    /// "Screen", or the app whose window or windows are recorded.
    private static func subject(of filter: SCContentFilter) -> String {
        var name: String?
        if #available(macOS 15.2, *) {
            switch filter.style {
            case .window: name = filter.includedWindows.first?.owningApplication?.applicationName
            case .application: name = filter.includedApplications.first?.applicationName
            default: break
            }
        }
        let cleaned = (name ?? "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Screen" : cleaned
    }

    private static func explain(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain {
            switch nsError.code {
            case SCStreamError.Code.userDeclined.rawValue:
                return "Screen recording isn't allowed — enable CallScribe in System Settings › Privacy & Security › Screen & System Audio Recording."
            case SCStreamError.Code.failedToStartMicrophoneCapture.rawValue:
                return "The microphone couldn't be recorded. Try again without the microphone, or check System Settings › Privacy & Security › Microphone."
            default:
                break
            }
        }
        return "Screen recording failed: \(error.localizedDescription)"
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

// MARK: - Picker

extension ScreenRecorder: SCContentSharingPickerObserver {

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.cancelPicking() }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        nonisolated(unsafe) let filter = filter
        Task { @MainActor in await self.begin(with: filter) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        let message = Self.explainPickerFailure(error)
        Diagnostics.report(.error, "video.picker", "The screen picker didn't open", error: error)
        Task { @MainActor in
            guard self.state == .picking else { return }
            self.endPicking()
            self.state = .failed(message)
        }
    }

    nonisolated private static func explainPickerFailure(_ error: Error) -> String {
        "The screen picker didn't open: \(error.localizedDescription)"
    }
}
