import CryptoKit
import Foundation

/// Whisper models are too big to ship inside the app (and would be re-downloaded
/// on every update), so they're fetched once on first run and kept in
/// Application Support.
@MainActor
final class ModelStore: ObservableObject {

    struct Model: Identifiable, Hashable {
        let id: String              // file name
        let name: String
        let detail: String
        let bytes: Int64
        let sha256: String

        /// Pinned to one revision, so the file always matches `sha256`.
        var url: URL {
            URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/\(id)")!
        }
    }

    nonisolated static let available: [Model] = [
        Model(id: "ggml-large-v3-turbo-q5_0.bin",
              name: "Turbo (recommended)",
              detail: "Best accuracy, fast on Apple Silicon",
              bytes: 574_041_195,
              sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"),
        Model(id: "ggml-small-q5_1.bin",
              name: "Small",
              detail: "Lighter and quicker, noticeably less accurate",
              bytes: 190_085_487,
              sha256: "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb"),
    ]

    enum State: Equatable {
        case missing
        case downloading(progress: Double)
        case checking
        case ready(URL)
        case failed(String)
    }

    @Published private(set) var state: State = .missing

    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?
    /// Counts downloads and cancels, so a cancelled download that reports late
    /// can't touch the one started after it.
    private var attempt = 0

    nonisolated static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("CallScribe/Models", isDirectory: true)
    }

    /// A model already on disk: the configured one, a previously downloaded one,
    /// or a hand-placed file in ~/whisper-models.
    nonisolated static func locateExisting(preferring configured: String?) -> URL? {
        let fm = FileManager.default

        if let configured, fm.fileExists(atPath: configured) {
            return URL(fileURLWithPath: configured)
        }
        for model in available {
            // A file of the wrong size (a login page saved by hotel Wi-Fi, say)
            // counts as not downloaded, so setup offers it again.
            let candidate = directory.appendingPathComponent(model.id)
            let size = (try? fm.attributesOfItem(atPath: candidate.path)[.size] as? Int64) ?? nil
            if size == model.bytes { return candidate }
        }
        // Respect a manually maintained collection.
        let manual = fm.homeDirectoryForCurrentUser.appendingPathComponent("whisper-models")
        if let files = try? fm.contentsOfDirectory(at: manual, includingPropertiesForKeys: nil),
           let match = files.first(where: { $0.lastPathComponent.hasPrefix("ggml-") && $0.pathExtension == "bin" }) {
            return match
        }
        return nil
    }

    private var isInstalling: Bool {
        switch state {
        case .downloading, .checking: return true
        case .missing, .ready, .failed: return false
        }
    }

    func refresh(configured: String?) {
        if isInstalling { return }
        if let existing = Self.locateExisting(preferring: configured) {
            state = .ready(existing)
        } else {
            state = .missing
        }
    }

    func download(_ model: Model) {
        if isInstalling { return }
        state = .downloading(progress: 0)
        attempt += 1
        let attempt = attempt

        let destination = Self.directory.appendingPathComponent(model.id)
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)

        let task = URLSession.shared.downloadTask(with: model.url) { [weak self] temporary, response, error in
            // URLSession deletes `temporary` the moment this handler returns,
            // so checking and moving it cannot be deferred to the main actor.
            let outcome: State?
            if let error {
                outcome = (error as? URLError)?.code == .cancelled
                    ? nil    // cancel() already reset the state
                    : .failed(error.localizedDescription)
            } else if let temporary,
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                Task { @MainActor in
                    guard let self, self.attempt == attempt, case .downloading = self.state else { return }
                    self.state = .checking
                }
                do {
                    if try Self.sha256(of: temporary) == model.sha256 {
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: temporary, to: destination)
                        outcome = .ready(destination)
                    } else {
                        outcome = .failed("The download arrived damaged — please try again.")
                    }
                } catch {
                    outcome = .failed(explain(error))
                }
            } else {
                outcome = .failed("Download failed — check your internet connection.")
            }

            Task { @MainActor in
                guard let self, self.attempt == attempt else { return }
                self.observation = nil
                self.task = nil
                if let outcome { self.state = outcome }
            }
        }

        observation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let percent = (progress.fractionCompleted * 100).rounded(.down) / 100
            Task { @MainActor in
                // Whole percents only: it reports thousands of times.
                guard let self, self.attempt == attempt,
                      case .downloading(let shown) = self.state, shown < percent else { return }
                self.state = .downloading(progress: percent)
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
        state = .missing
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
