import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// One screen recording: a ScreenCaptureKit stream that writes straight into a
/// movie file (SCRecordingOutput, macOS 15). No frames pass through CallScribe.
///
/// H.264 in .mp4, because it plays everywhere, and because ScreenCaptureKit's
/// HEVC came out 3.4x larger for the same screen. Mac sound and microphone are
/// mixed into one audio track. Mac sound means what apps play (Zoom, Safari,
/// Music); bare command-line tools such as `afplay` are not captured.
///
/// Kept free of UI so it can be driven from a test harness with a filter built
/// from `SCShareableContent`; the app gets its filter from the system picker.
final class ScreenCapture: NSObject, @unchecked Sendable {

    struct Options: Sendable {
        /// What the Mac plays (call audio, a video, alert sounds).
        var systemAudio = true
        /// The default microphone, for talking over what's on screen.
        var microphone = true
        /// The longest side of the video in pixels; larger content is scaled down.
        var longestSide: CGFloat = 1920
        var framesPerSecond: Int32 = 30
    }

    enum Failure: LocalizedError {
        case nothingRecorded
        case timedOut

        var errorDescription: String? {
            switch self {
            case .nothingRecorded: return "The screen recording stopped before anything was saved."
            case .timedOut: return "The screen recording did not finish saving."
            }
        }
    }

    let file: URL
    /// Called once, on an arbitrary queue, when the stream ends without `stop()`:
    /// the person used the system's own stop control, the window closed, a display
    /// went away. The file is finished by then (or the error says why not).
    var onEndedByItself: (@Sendable (Error?) -> Void)?

    private let filter: SCContentFilter
    private let options: Options
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private let lock = NSLock()
    /// Everyone waiting in `stop()`, by ticket.
    private var waiting: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var finished = false
    private var finishErrorValue: Error?
    private var stopping = false
    /// The output's length at the moment it finished, for after it is gone.
    private var finalDuration: TimeInterval = 0

    init(filter: SCContentFilter, options: Options, file: URL) {
        self.filter = filter
        self.options = options
        self.file = file
        super.init()
    }

    /// Size in pixels for a filter: the content at its own resolution, scaled
    /// down to fit 4K. H.264 encoders and many players stop at 4096 px, and a
    /// 5K or 6K display at full size makes files nobody can open on Windows.
    static func pixelSize(for filter: SCContentFilter, limit: CGFloat = 3840) -> (width: Int, height: Int) {
        let scale = CGFloat(filter.pointPixelScale)
        var width = filter.contentRect.width * scale
        var height = filter.contentRect.height * scale
        let longest = max(width, height)
        if longest > limit {
            width *= limit / longest
            height *= limit / longest
        }
        // Encoders want even dimensions.
        func even(_ value: CGFloat) -> Int { max(2, Int(value.rounded()) & ~1) }
        return (even(width), even(height))
    }

    func start() async throws {
        let configuration = SCStreamConfiguration()
        let size = Self.pixelSize(for: filter, limit: options.longestSide)
        configuration.width = size.width
        configuration.height = size.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: options.framesPerSecond)
        configuration.showsCursor = true
        configuration.queueDepth = 6
        configuration.capturesAudio = options.systemAudio
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        if options.microphone {
            configuration.captureMicrophone = true
            configuration.microphoneCaptureDeviceID = AVCaptureDevice.default(for: .audio)?.uniqueID
        }

        let recording = SCRecordingOutputConfiguration()
        recording.outputURL = file
        recording.outputFileType = .mp4
        recording.videoCodecType = .h264

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        let output = SCRecordingOutput(configuration: recording, delegate: self)

        try stream.addRecordingOutput(output)

        lock.withLock {
            self.stream = stream
            self.output = output
        }
        do {
            try await stream.startCapture()
        } catch {
            lock.withLock {
                self.stream = nil
                self.output = nil
            }
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// The file is complete, or failed for good (`finishError`).
    var isFinished: Bool { lock.withLock { finished } }
    var finishError: Error? { lock.withLock { finishErrorValue } }

    /// Length recorded so far, or in all once finished.
    var duration: TimeInterval {
        let (output, final) = lock.withLock { (self.output, self.finalDuration) }
        guard let output else { return final }
        return Self.seconds(output.recordedDuration)
    }

    private static func seconds(_ time: CMTime) -> TimeInterval {
        time.seconds.isFinite ? time.seconds : 0
    }

    /// Ends the recording and waits until the movie file is complete.
    func stop(timeout: TimeInterval = 20) async throws {
        let (stream, done, error) = lock.withLock { () -> (SCStream?, Bool, Error?) in
            stopping = true
            return (self.stream, finished, finishErrorValue)
        }
        // Already over (the system's own stop control, a closed window): the
        // file is as complete as it will get.
        if done {
            if let error { throw error }
            return
        }
        guard let stream else { throw Failure.nothingRecorded }

        // Taking the output off finalizes the file; stopping the stream first
        // can end it before the last frames are written. Only once the file is
        // done does the stream stop: stopping it right away made macOS 15's
        // replayd finalize the same writer a second time and crash (AVAssetWriter
        // "endSessionAtSourceTime: cannot call method when status is 1", the app
        // sees RPRecordingErrorDomain -5814 and gets no file; macOS 15.7 VM,
        // 2026-12-07). macOS 27 tolerated either order.
        if let output = lock.withLock({ self.output }) {
            try? stream.removeRecordingOutput(output)
        }
        do {
            try await waitForFinish(timeout: timeout)
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try? await stream.stopCapture()
    }

    /// Waits for `completed()`, or gives up after `timeout`. Whichever comes
    /// first takes the continuation out from under the lock and resumes it,
    /// so it is resumed exactly once. (A task group can't race the two: it
    /// waits for all its children, and a continuation ignores cancellation.)
    private func waitForFinish(timeout: TimeInterval) async throws {
        let ticket = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if finished {
                let error = finishErrorValue
                lock.unlock()
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                return
            }
            waiting[ticket] = continuation
            lock.unlock()

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                let expired = self.lock.withLock { self.waiting.removeValue(forKey: ticket) }
                expired?.resume(throwing: Failure.timedOut)
            }
        }
    }

    /// The file is done (or failed): wake `stop()`, or report the ending.
    private func completed(_ error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        finishErrorValue = error
        let waiters = Array(waiting.values)
        waiting = [:]
        let endedByItself = !stopping
        if let output { finalDuration = Self.seconds(output.recordedDuration) }
        stream = nil
        output = nil
        lock.unlock()

        for waiter in waiters {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
        if endedByItself { onEndedByItself?(error) }
    }
}

extension ScreenCapture: SCStreamDelegate, SCRecordingOutputDelegate {

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // The system's stop button, a closed window, a display unplugged. The
        // recording output finishes the file and reports separately; this only
        // covers a stream that dies before the output ever started.
        let (output, started) = lock.withLock { (self.output, self.output.map { $0.recordedDuration.seconds > 0 } ?? false) }
        guard let output, started else {
            completed(error)
            return
        }
        try? stream.removeRecordingOutput(output)
        // Should the output stay silent after its stream died, judge by the file.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [file] in
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            self.completed(size > 0 ? nil : error)
        }
    }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {}

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        completed(error)
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        completed(nil)
    }
}
