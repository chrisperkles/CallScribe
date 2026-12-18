import CryptoKit
import Foundation

/// Speech models are too big to ship inside the app (and would be re-downloaded
/// on every update), so they're fetched once and kept in Application Support.
///
/// One model is active at a time. With none yet, the panel shows the one-time
/// setup (`state`). With one active, another can be downloaded in the
/// background (`pending`) while recording and transcribing carry on; once it
/// checks out it becomes the active one.
@MainActor
final class ModelStore: ObservableObject {

    struct Model: Identifiable, Hashable, Sendable {
        let id: String              // file name
        let name: String
        let detail: String
        let bytes: Int64
        let sha256: String
        /// Hugging Face repository and the revision the file is pinned to, so
        /// it always matches `sha256`.
        let repository: String
        let revision: String
        /// Shown in setup and in the Speech Model menu.
        var offered = true

        var url: URL {
            URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(id)")!
        }

        var engine: SpeechEngine { SpeechEngine.of(model: id) }

        /// "2.3 GB", "505 MB".
        var size: String {
            bytes >= 1_000_000_000
                ? String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
                : "\(bytes / 1_000_000) MB"
        }
    }

    /// Best first: with several downloaded, the first one wins unless the user
    /// picked another.
    nonisolated static let available: [Model] = [
        // Cohere Transcribe 2.0 (CohereLabs, Apache 2.0), as GGUF for CrispASR,
        // 8-bit. On a German call it fixed whisper's misheard words and runs
        // about three times faster; it doesn't invent text over silence.
        Model(id: "cohere-transcribe-2-q8_0.gguf",
              name: "Cohere Transcribe 2",
              detail: "Best accuracy, recommended",
              bytes: 2_313_732_064,
              sha256: "4f9e7fa9b5af1f4f993d6984f2218ffa38502a8578dc821f99aecefbea561820",
              repository: "cstr/cohere-transcribe-2.0-GGUF",
              revision: "2965d8452a2b9f951439f66bc287ec469a4118af"),
        Model(id: "cohere-transcribe-2-nano-q8_0.gguf",
              name: "Cohere Transcribe 2 nano",
              detail: "Small and quick, about as accurate as Whisper Turbo",
              bytes: 504_498_240,
              sha256: "190d17c4cc5eb57cea55d4b8dae41ec1c033c6f7e8a7bd1efcd526d0cc4e9037",
              repository: "cstr/cohere-transcribe-2.0-nano-GGUF",
              revision: "9a191d6b52e9f34aeb69411cb801c0ec4931f857"),
        Model(id: "ggml-large-v3-turbo-q5_0.bin",
              name: "Whisper Turbo",
              detail: "The previous engine, 99 languages",
              bytes: 574_041_195,
              sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
              repository: "ggerganov/whisper.cpp",
              revision: "5359861c739e955e79d9a303bcbc70fb988958b1"),
        Model(id: "ggml-small-q5_1.bin",
              name: "Whisper Small",
              detail: "Lighter and quicker, noticeably less accurate",
              bytes: 190_085_487,
              sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb",
              repository: "ggerganov/whisper.cpp",
              revision: "5359861c739e955e79d9a303bcbc70fb988958b1",
              offered: false),
    ]

    nonisolated static var offered: [Model] { available.filter(\.offered) }

    /// The model the person picked in the menu (defaults key `speechModel`).
    nonisolated static let preferenceKey = "speechModel"

    enum State: Equatable {
        case missing
        case downloading(progress: Double)
        case checking
        case ready(URL)
        case failed(String)
    }

    /// A download next to an active model.
    struct Pending: Equatable {
        let model: Model
        var progress: Double = 0
        var checking = false
        var failure: String?
    }

    @Published private(set) var state: State = .missing
    @Published private(set) var pending: Pending?

    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?
    /// Counts downloads and cancels, so a cancelled download that reports late
    /// can't touch the one started after it.
    private var attempt = 0

    nonisolated static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("CallScribe/Models", isDirectory: true)
    }

    /// A model of ours that is completely downloaded, or nil.
    nonisolated static func downloaded(_ model: Model) -> URL? {
        // A file of the wrong size (a login page saved by hotel Wi-Fi, say)
        // counts as not downloaded, so it is offered again.
        let candidate = directory.appendingPathComponent(model.id)
        let size = (try? FileManager.default.attributesOfItem(atPath: candidate.path)[.size] as? Int64) ?? nil
        return size == model.bytes ? candidate : nil
    }

    /// Ours, for a model file on disk.
    nonisolated static func model(at url: URL) -> Model? {
        available.first { $0.id == url.lastPathComponent }
    }

    /// A model already on disk: the configured one, the one picked in the menu,
    /// a previously downloaded one (best first), or a hand-placed file in
    /// ~/whisper-models.
    nonisolated static func locateExisting(preferring configured: String?) -> URL? {
        let fm = FileManager.default

        if let configured, fm.fileExists(atPath: configured) {
            return URL(fileURLWithPath: configured)
        }
        if let picked = UserDefaults.standard.string(forKey: preferenceKey),
           let model = available.first(where: { $0.id == picked }),
           let url = downloaded(model) {
            return url
        }
        for model in available {
            if let url = downloaded(model) { return url }
        }
        // Respect a manually maintained collection.
        let manual = fm.homeDirectoryForCurrentUser.appendingPathComponent("whisper-models")
        if let files = try? fm.contentsOfDirectory(at: manual, includingPropertiesForKeys: nil),
           let match = files.first(where: { $0.lastPathComponent.hasPrefix("ggml-") && $0.pathExtension == "bin" }) {
            return match
        }
        return nil
    }

    /// The active model, if it is one of ours.
    var activeModel: Model? {
        if case .ready(let url) = state { return Self.model(at: url) }
        return nil
    }

    var activeURL: URL? {
        if case .ready(let url) = state { return url }
        return nil
    }

    /// A download or check is running (a failed background download doesn't count).
    var isInstalling: Bool {
        if pending != nil, pending?.failure == nil { return true }
        switch state {
        case .downloading, .checking: return true
        case .missing, .ready, .failed: return false
        }
    }

    func refresh(configured: String?) {
        switch state {
        case .downloading, .checking: return
        default: break
        }
        if let existing = Self.locateExisting(preferring: configured) {
            state = .ready(existing)
        } else {
            state = .missing
        }
    }

    /// Makes a model the active one: at once when it is on disk, after
    /// downloading it otherwise.
    func use(_ model: Model) {
        guard !isInstalling else { return }
        // Picking in the menu replaces a path set by hand with `defaults
        // write … modelPath`, which would otherwise win at the next recording.
        UserDefaults.standard.removeObject(forKey: "modelPath")
        dismissFailure()
        if Self.downloaded(model) != nil {
            UserDefaults.standard.set(model.id, forKey: Self.preferenceKey)
            refresh(configured: nil)
        } else {
            download(model)
        }
    }

    func download(_ model: Model) {
        guard !isInstalling else { return }
        // With a model active this runs in the background and the panel keeps
        // working; without one it is the setup screen.
        let inBackground = activeURL != nil
        if inBackground {
            pending = Pending(model: model)
        } else {
            state = .downloading(progress: 0)
        }
        attempt += 1
        let attempt = attempt

        let destination = Self.directory.appendingPathComponent(model.id)
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)

        let task = URLSession.shared.downloadTask(with: model.url) { [weak self] temporary, response, error in
            // URLSession deletes `temporary` the moment this handler returns,
            // so checking and moving it cannot be deferred to the main actor.
            let outcome: Result<URL, DownloadFailure>?
            if let error {
                outcome = (error as? URLError)?.code == .cancelled
                    ? nil    // cancel() already reset the state
                    : .failure(DownloadFailure(message: error.localizedDescription))
            } else if let temporary,
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                Task { @MainActor in
                    guard let self, self.attempt == attempt else { return }
                    self.showChecking(inBackground: inBackground)
                }
                do {
                    if try Self.sha256(of: temporary) == model.sha256 {
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        outcome = .success(destination)
                    } else {
                        outcome = .failure(DownloadFailure(message: "The download arrived damaged — please try again."))
                        // A dropped connection is the person's network; a wrong
                        // checksum may be ours (a moved file on Hugging Face).
                        Diagnostics.report(.warning, "model.download", "The model download arrived damaged",
                                           context: ["model": model.id])
                    }
                } catch {
                    outcome = .failure(DownloadFailure(message: explain(error)))
                    Diagnostics.report(.warning, "model.download", "The downloaded model couldn't be put in place",
                                       error: error, context: ["model": model.id])
                }
            } else {
                outcome = .failure(DownloadFailure(message: "Download failed — check your internet connection."))
                if let http = response as? HTTPURLResponse {
                    Diagnostics.report(.warning, "model.download", "The model server answered \(http.statusCode)",
                                       context: ["model": model.id])
                }
            }

            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.observation = nil
                self.task = nil
                guard let outcome else { return }
                self.finish(model, outcome, inBackground: inBackground)
            }
        }

        observation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let percent = (progress.fractionCompleted * 100).rounded(.down) / 100
            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.showProgress(percent, inBackground: inBackground)
            }
        }

        self.task = task
        task.resume()
    }

    func cancel() {
        attempt += 1
        task?.cancel()
        task = nil
        observation = nil
        if pending != nil {
            pending = nil
        } else {
            state = .missing
        }
    }

    func dismissFailure() {
        if pending?.failure != nil { pending = nil }
    }

    // MARK: - Download steps

    private struct DownloadFailure: Error {
        let message: String
    }

    /// Whole percents only: it reports thousands of times.
    private func showProgress(_ percent: Double, inBackground: Bool) {
        if inBackground {
            guard var current = pending, !current.checking, current.progress < percent else { return }
            current.progress = percent
            pending = current
        } else {
            guard case .downloading(let shown) = state, shown < percent else { return }
            state = .downloading(progress: percent)
        }
    }

    private func showChecking(inBackground: Bool) {
        if inBackground {
            pending?.checking = true
        } else if case .downloading = state {
            state = .checking
        }
    }

    private func finish(_ model: Model, _ outcome: Result<URL, DownloadFailure>, inBackground: Bool) {
        switch outcome {
        case .success(let url):
            UserDefaults.standard.set(model.id, forKey: Self.preferenceKey)
            pending = nil
            state = .ready(url)
        case .failure(let failure):
            if inBackground {
                pending?.checking = false
                pending?.failure = failure.message
            } else {
                state = .failed(failure.message)
            }
        }
    }

    nonisolated private static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 4 << 20) }), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
