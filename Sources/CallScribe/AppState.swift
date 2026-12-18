import Foundation
import AppKit
import Combine
import SwiftUI
import UserNotifications

@MainActor
final class AppState: ObservableObject {

    enum Status: Equatable {
        case idle
        case recording(mode: RecordingMode, since: Date)
        case transcribing(session: String)
        case failed(String)
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var recent: [URL] = []      // transcript files, newest first
    let models = ModelStore()
    /// Screen and window videos, independent of the call recording.
    let screen = ScreenRecorder(folder: { Settings.load().recordingsRoot })
    /// The speech model was just downloaded: the panel says so until the first recording.
    @Published private(set) var modelJustInstalled = false

    /// Offer to record when another app opens the microphone.
    @Published var detectCalls = UserDefaults.standard.object(forKey: "detectCalls") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(detectCalls, forKey: "detectCalls")
            updateCallDetection()
        }
    }

    /// Title each recording with Apple Intelligence (read again at every recording).
    @Published var nameRecordings = UserDefaults.standard.object(forKey: "nameRecordings") as? Bool ?? true {
        didSet { UserDefaults.standard.set(nameRecordings, forKey: "nameRecordings") }
    }

    /// Anonymous error reports to Skyline (see `Diagnostics`).
    @Published var sendErrorReports = Diagnostics.isEnabled {
        didSet { UserDefaults.standard.set(sendErrorReports, forKey: Diagnostics.enabledKey) }
    }

    /// Languages the calls are in (see `Settings.languages`); empty = any.
    @Published var languages = Settings.load().languages {
        didSet {
            UserDefaults.standard.set(languages.joined(separator: ","), forKey: "languages")
            UserDefaults.standard.removeObject(forKey: "language")   // the older key would override the panel
        }
    }

    /// False on macOS before 26 and wherever Apple Intelligence is off or not
    /// ready: recordings then keep their date names and the option stays hidden.
    @Published private(set) var titlesAvailable = Titler.isAvailable

    /// Apple Intelligence can be switched on, or finish downloading, at any time.
    func refreshTitleAvailability() {
        let available = Titler.isAvailable
        if available != titlesAvailable { titlesAvailable = available }
    }

    private let systemAudio = SystemAudioRecorder()
    private let mic = MicRecorder()
    private let callDetector = CallDetector()
    private let callPrompt = CallPrompt()
    /// One offer per call: set once we asked or a recording covered it.
    private var callHandled = false
    private var settings = Settings.load()
    private var subscriptions: Set<AnyCancellable> = []
    private static let modelNeeded = "Download a speech model first."
    private var session: (directory: URL, mode: RecordingMode)?
    /// `start` suspends for the permission check before status changes, so a
    /// second click (or the call prompt firing at once) would otherwise start
    /// the recorders twice and trip their `precondition(!isRunning)`.
    private var isStarting = false

    var isRecording: Bool {
        if case .recording = status { return true }
        return false
    }

    var isBusy: Bool {
        if case .transcribing = status { return true }
        return false
    }

    var needsModel: Bool {
        if case .ready = models.state { return false }
        return true
    }

    init() {
        models.refresh(configured: settings.modelPath)
        screen.isCallRecording = { [weak self] call in self?.currentCall == call }
        watchModels()
        loadRecent()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        LaunchAtLogin.enableOnFirstRun()

        // Recordings from before compression existed, or one an update or quit
        // interrupted mid-compression. Only finished sessions (with a transcript)
        // are touched, and a .caf is only removed once its .m4a checks out.
        if settings.compressAudio {
            let root = settings.recordingsRoot
            Task.detached(priority: .background) {
                AudioCompressor.compressFinishedSessions(in: root)
            }
        }
        // Likewise call videos whose shrinking a quit cut short.
        let root = settings.recordingsRoot
        let quality = screen.quality
        Task.detached(priority: .background) {
            await VideoCompressor.finishInterrupted(in: root, fallback: quality)
        }

        // Closing the lid mid-recording would record a silent gap at best and,
        // if the audio devices change across sleep, nothing at all afterwards.
        // Finalize and transcribe instead; the transcript completes after wake.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.screen.stopAndWait()
                if self.isRecording { self.stop() }
            }
        }

        // Quitting mid-recording: tear the Core Audio tap down and finalize
        // both files before the process exits, instead of crashing through it.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.systemAudio.stop()
                self?.mic.stop()
                self?.screen.stopAndWait()
            }
        }

        callDetector.onCallStarted = { [weak self] _ in
            // The mic came back, so a pending "call ended" question is moot.
            self?.callPrompt.dismiss()
            self?.offerRecording()
        }
        callDetector.onCallEnded = { [weak self] app in
            self?.callHandled = false
            self?.callPrompt.dismiss()
            self?.offerStopping(after: app)
        }
        updateCallDetection()
    }

    // MARK: - Actions

    /// The running call or room recording, which a video can be added to.
    var currentCall: ScreenRecorder.CallLink? {
        guard case .recording(_, let since) = status, let session else { return nil }
        return .init(directory: session.directory, since: since)
    }

    /// "Add Video" mid-call: the screen or a window from now on, saved in the
    /// call's folder and stopped with the call.
    func addVideo(_ target: ScreenRecorder.Target) {
        guard let call = currentCall else { return }
        screen.pick(target, for: call)
    }

    func start(mode: RecordingMode) async {
        guard !isRecording, !isBusy, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }

        callPrompt.dismiss()
        if callDetector.activeApp != nil { callHandled = true }

        settings = Settings.load()
        models.refresh(configured: settings.modelPath)

        guard case .ready = models.state else {
            status = .failed(Self.modelNeeded)
            return
        }
        if let missing = settings.missingDependency(modelURL: modelURL) {
            Diagnostics.report(.error, "record.start", "A part of the app is missing: " + missing)
            status = .failed(missing)
            return
        }
        guard await MicRecorder.requestAccess() else {
            status = .failed("Microphone access denied — enable CallScribe in System Settings › Privacy & Security › Microphone.")
            return
        }

        let directory = settings.recordingsRoot
            .appendingPathComponent(Timestamps.sessionName(Date()))

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            if mode.capturesSystemAudio {
                try systemAudio.start(writingTo: directory.appendingPathComponent("them.caf"))
            }
            do {
                try mic.start(writingTo: directory.appendingPathComponent("me.caf"))
            } catch where mode == .call {
                // In a call the far end still gets captured, so a dead mic is
                // a degraded recording rather than a failed one.
                NSLog("CallScribe: mic unavailable, system audio only: \(error)")
                Diagnostics.report(.warning, "record.mic", "The microphone didn't start; recording the call without it",
                                   error: error)
            }

            session = (directory, mode)
            Diagnostics.note("Recording started (\(mode.rawValue)); devices: "
                + Diagnostics.audioDevices().sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "; "))
            modelJustInstalled = false
            status = .recording(mode: mode, since: Date())
        } catch {
            systemAudio.stop()
            mic.stop()
            try? FileManager.default.removeItem(at: directory)
            Diagnostics.report(.error, "record.start", "The recording didn't start", error: error,
                               context: ["mode": mode.rawValue])
            status = .failed(explain(error))
        }
    }

    func stop() {
        guard isRecording, let session else { return }
        callPrompt.dismiss()
        let (directory, mode) = session

        // A video added to this call ends with it. Its file must be complete
        // before the folder is renamed after the call's title.
        let video = screen.finishVideo(ofCallIn: directory)
        let videoQualities = screen.takeVideoQualities(ofCallIn: directory)
        let videoQuality = screen.quality

        let systemError = systemAudio.stop()
        let micError = mic.stop()
        self.session = nil
        var lasted: TimeInterval = 0
        if case .recording(_, let since) = status { lasted = Date().timeIntervalSince(since) }
        Diagnostics.note("Recording stopped after \(Transcriber.clock(lasted))" + (video != nil ? ", with a video" : ""))

        // A recorder that failed mid-call (a headset dropping out, say) has
        // still written everything up to that point. Transcribe what exists
        // and say what's missing, rather than discarding the whole call.
        let captureProblem: String? = {
            switch (systemError, micError) {
            case (nil, nil): return nil
            case (nil, let error?): return "The microphone stopped during the recording, so your side is incomplete (\(explain(error)))."
            case (let error?, nil): return "System audio stopped during the recording, so the other side is incomplete (\(explain(error)))."
            case (let system?, _?): return "Both recorders stopped during the recording, so it is incomplete (\(explain(system)))."
            }
        }()

        var tracks: [Transcriber.Track] = []
        if mode.capturesSystemAudio {
            tracks.append(.init(label: "Them", url: directory.appendingPathComponent("them.caf")))
        }
        tracks.append(.init(label: mode.micLabel, url: directory.appendingPathComponent("me.caf")))
        tracks = tracks.filter { Self.hasAudio(at: $0.url) }

        if captureProblem != nil {
            let which = systemError != nil && micError != nil ? "both" : systemError != nil ? "system audio" : "microphone"
            Diagnostics.report(.error, "record.interrupted", "A recorder stopped during the recording (\(which))",
                               error: systemError ?? micError, context: ["mode": mode.rawValue])
        }
        guard !tracks.isEmpty else {
            if captureProblem == nil, lasted > 10 {     // not a start-and-stop by mistake
                Diagnostics.report(.error, "record.empty", "Nothing was recorded", context: ["mode": mode.rawValue])
            }
            status = .failed(captureProblem ?? "Nothing was recorded.")
            return
        }

        status = .transcribing(session: directory.lastPathComponent)

        var current = self.settings
        current.nameRecordings = nameRecordings      // the checkbox as it is now, not at start
        current.languages = languages
        let settings = current
        guard let modelPath = modelURL?.path else {
            status = .failed("No speech model available.")
            return
        }

        Task.detached(priority: .userInitiated) { [tracks, video] in
            do {
                let transcriber = Transcriber(settings: settings, modelPath: modelPath)
                _ = try transcriber.run(tracks: tracks, in: directory)
                await video?.value

                // "2026-11-23 13.22.17 – Reform – Challenge-App" where Apple
                // Intelligence is available; the plain date name everywhere else.
                let named = await SessionNaming.name(directory, settings: settings)
                let label = named.title?.title ?? SessionFolder.displayName(of: named.directory)

                await MainActor.run {
                    self.loadRecent()
                    if let captureProblem {
                        // Keep the warning on screen: the transcript exists but has a hole in it.
                        self.status = .failed("Transcript saved, but incomplete. " + captureProblem)
                        self.notify(title: "Transcript ready, but incomplete", body: label + "\n" + captureProblem)
                    } else {
                        self.status = .idle
                        self.notify(title: "Transcript ready", body: label)
                    }
                    // A call that began while we were busy still deserves the question.
                    self.offerRecording()
                }

                if settings.compressAudio {
                    AudioCompressor.compressSession(at: named.directory)
                }
                // Videos added to the call, each at the size it was recorded at.
                await VideoCompressor.compressSession(
                    at: named.directory, qualities: videoQualities, fallback: videoQuality)
            } catch {
                let message = explain(error)
                Diagnostics.report(.error, "transcribe", "Transcription failed", error: error)
                await MainActor.run {
                    self.status = .failed(message)
                    self.notify(title: "Transcription failed", body: message)
                }
            }
        }
    }

    /// True when the file exists and holds more than a bare header.
    private static func hasAudio(at url: URL) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return size > 8192
    }

    func dismissError() {
        if case .failed = status { status = .idle }
    }

    func openRecordingsFolder() {
        try? FileManager.default.createDirectory(at: settings.recordingsRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.open(settings.recordingsRoot)
    }

    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    var modelURL: URL? {
        if case .ready(let url) = models.state { return url }
        return nil
    }

    // MARK: - Speech model

    private func watchModels() {
        // Views observe AppState, and a change inside an object it holds doesn't
        // reach them by itself: a finished download left the panel on its
        // download buttons until CallScribe was restarted.
        models.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        // Same for the menu bar icon, which shows a running screen recording.
        screen.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)

        models.$state
            .scan((models.state, models.state)) { ($0.1, $1) }
            .sink { [weak self] old, new in self?.modelChanged(from: old, to: new) }
            .store(in: &subscriptions)

        // A background download that failed: the panel shows it too, but is
        // usually closed by then.
        models.$pending
            .compactMap { $0 }
            .filter { $0.failure != nil }
            .removeDuplicates()
            .sink { [weak self] pending in
                guard let failure = pending.failure else { return }
                self?.notify(title: "\(pending.model.name) not installed", body: failure)
            }
            .store(in: &subscriptions)
    }

    /// The panel is usually closed by the time 570 MB have arrived.
    private func modelChanged(from old: ModelStore.State, to new: ModelStore.State) {
        switch (old, new) {
        case (.downloading, .ready), (.checking, .ready):
            modelJustInstalled = true
            if status == .failed(Self.modelNeeded) { status = .idle }
            notify(title: "CallScribe is ready", body: "The speech model is installed. You can start recording.")
        case (.downloading, .failed(let message)), (.checking, .failed(let message)):
            notify(title: "Speech model not installed", body: message)
        case (.ready(let before), .ready(let after)) where before != after:
            // Another model downloaded in the background, or picked in the menu.
            let name = ModelStore.model(at: after)?.name ?? after.lastPathComponent
            notify(title: "Now transcribing with \(name)", body: "From the next recording on.")
        default:
            break
        }
    }

    // MARK: - Call detection

    private func updateCallDetection() {
        if detectCalls {
            callDetector.start()
        } else {
            callDetector.stop()
            callPrompt.dismiss()
            callHandled = false
        }
    }

    private func offerRecording() {
        guard let app = callDetector.activeApp, !callHandled,
              status == .idle, !needsModel else { return }

        callHandled = true
        callPrompt.show(.callStarted(app: app)) { [weak self] in
            Task { await self?.start(mode: .call) }
        }
    }

    /// Room recordings have nothing to do with whichever app held the mic.
    private func offerStopping(after app: String) {
        guard case .recording(mode: .call, _) = status else { return }
        callPrompt.show(.callEnded(app: app)) { [weak self] in self?.stop() }
    }

    // MARK: - Helpers

    private func loadRecent() {
        let sessions = (try? FileManager.default.contentsOfDirectory(
            at: settings.recordingsRoot, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? []

        recent = sessions
            .map { $0.appendingPathComponent("transcript.txt") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.deletingLastPathComponent().lastPathComponent > $1.deletingLastPathComponent().lastPathComponent }
            .prefix(8)
            .map { $0 }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
