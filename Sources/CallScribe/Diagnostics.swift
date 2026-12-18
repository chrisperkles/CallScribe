import Foundation
import AppKit
import CoreAudio
import CryptoKit
import SystemConfiguration

/// A local technical log, and anonymous error reports sent to Skyline.
///
/// Problems on colleagues' Macs (a recorder dying mid-call, a speech engine
/// failing, a crash) arrive as an e-mail at Skyline without anyone having to
/// send screenshots. A report carries technical facts only: app and macOS
/// version, the Mac model, the step that failed, the error, the audio
/// devices' types and rates (never their names), the speech model, and the
/// last lines of this log. Never audio, transcripts, titles, names of people
/// or files. Every line passes `scrub` first, and only technical text is
/// ever written to the log. No ID is stored: reports of one app run share a
/// random `run` ID that is gone at quit.
///
/// The log is ~/Library/Logs/CallScribe/CallScribe.log. Reports can be
/// switched off under ⚙︎ › Send Anonymous Error Reports (defaults key
/// `sendErrorReports`); the log is kept either way.
enum Diagnostics {
    enum Kind: String, Codable, Sendable { case error, warning, crash }

    static let endpoint = URL(string: "https://skyline.at/api/callscribe/report")!
    static let enabledKey = "sendErrorReports"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    static var logFile: URL { store.logURL }

    /// The app is running (not `--transcribe` or another command line mode):
    /// reports go out from now on, along with any a crash or a missing
    /// network kept back.
    static func start() {
        store.queue.async {
            store.started = true
            store.append(Date(), "CallScribe \(version) (\(build)) on \(osVersion), \(macModel), \(memoryGB) GB")
            store.sendPending()
            store.scanCrashReports()
        }
    }

    /// One line in the log. Technical text only.
    static func note(_ message: String) {
        let now = Date()
        store.queue.async { store.append(now, message) }
    }

    /// Something went wrong: logged, and reported unless switched off. `stage`
    /// is a short fixed name ("transcribe", "video"); `message` a fixed text
    /// written here, never something the recording contains. The error's
    /// details are taken from `error`.
    static func report(_ kind: Kind, _ stage: String, _ message: String,
                       error: Error? = nil, context: [String: String] = [:]) {
        let details = error.map(describe)
        let now = Date()
        store.queue.async {
            var line = "\(kind.rawValue.uppercased()) \(stage): \(message)"
            if let details { line += " — \(details.domain) \(details.code): \(details.description)" }
            store.append(now, line)
            store.send(Report.make(kind: kind, stage: stage, message: message,
                                   error: details, context: context, log: store.lines, crash: nil))
        }
    }

    /// `CallScribe --report-test`: the report a problem would send from this
    /// Mac, pretty-printed, and with `send` the HTTP status of sending it as a
    /// test (the server mails a test once a day at most, like any problem).
    static func testReport(send: Bool) -> (json: String, status: Int?) {
        let recent = (try? String(contentsOf: store.logURL, encoding: .utf8))?
            .split(separator: "\n").suffix(20).map(String.init) ?? []
        let report = Report.make(kind: .warning, stage: "test", message: "Test report from the command line",
                                 error: nil, context: [:], log: recent, crash: nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = (try? encoder.encode(report)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        guard send, let body = try? JSONEncoder().encode(report) else { return (json, nil) }

        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("CallScribe/\(version)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body
        final class Outcome: @unchecked Sendable { var status = 0 }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        URLSession(configuration: .ephemeral).dataTask(with: request) { _, response, _ in
            outcome.status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        done.wait()
        return (json, outcome.status)
    }

    /// What a crash report (.ips) gives away: see `Store.parseCrash`.
    static func crashSummary(of file: URL) -> Report.Crash? { Store.parseCrash(file) }

    /// Finder, with the log selected.
    @MainActor static func revealLog() {
        store.queue.sync { store.ensureLogFile() }
        NSWorkspace.shared.activateFileViewerSelecting([store.logURL])
    }

    // MARK: - Facts about this Mac

    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    static let run = UUID().uuidString.lowercased()

    static let osVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }()

    /// "Mac16,6", not the name the owner gave the Mac.
    static let macModel: String = sysctlString("hw.model") ?? "unknown"

    static let memoryGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())

    static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The default input and output: kind, maker, rate, channels. Device
    /// names are left out on purpose ("Chris's AirPods").
    static func audioDevices() -> [String: String] {
        var result: [String: String] = [:]
        if let input = AudioDevice.defaultDevice(input: true) {
            result["input"] = input.summary(scope: kAudioObjectPropertyScopeInput)
        }
        if let output = AudioDevice.defaultDevice(input: false) {
            var text = output.summary(scope: kAudioObjectPropertyScopeOutput)
            if output.channels(scope: kAudioObjectPropertyScopeInput) > 0 { text += ", has a microphone" }
            result["output"] = text
        }
        return result
    }

    // MARK: - Anonymising

    /// Removes what could point at a person: home folders, session folder
    /// names (they carry the call's title), e-mail addresses, the user's own
    /// names and the Mac's name.
    static func scrub(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
        for (pattern, replacement) in Self.scrubPatterns {
            s = pattern.stringByReplacingMatches(
                in: s, range: NSRange(s.startIndex..., in: s), withTemplate: replacement)
        }
        for name in identifyingNames {
            s = s.replacingOccurrences(of: name, with: "<name>", options: [.caseInsensitive, .diacriticInsensitive])
        }
        return s
    }

    private static let scrubPatterns: [(NSRegularExpression, String)] = [
        // Other users' home folders.
        (try! NSRegularExpression(pattern: #"/Users/[^/\s"“”']+"#), "~"),
        // "2026-01-05 09.30.00 – Kickoff – Website", a session folder or a
        // standalone video's file name: the date stays, the title goes.
        (try! NSRegularExpression(pattern: #"(\d{4}-\d{2}-\d{2} \d{2}\.\d{2}\.\d{2})[^/\n"“”']*"#), "$1 <title>"),
        (try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#), "<email>"),
    ]

    /// The user's full name and its parts, the account name, the Mac's name.
    private static let identifyingNames: [String] = {
        var names: [String] = []
        let full = NSFullUserName()
        names.append(full)
        names += full.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        names.append(NSUserName())
        if let computer = SCDynamicStoreCopyComputerName(nil, nil) as String? { names.append(computer) }
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String? { names.append(local) }
        // Longest first, so "Anna Muster" goes before "Anna".
        return Array(Set(names.filter { $0.count >= 3 })).sorted { $0.count > $1.count }
    }()

    // MARK: - Errors

    struct ErrorDetails: Codable, Sendable {
        var domain: String
        var code: Int
        var description: String
        var underlying: String?
        var details: [String]?
    }

    /// What an error says, minus anything personal. A speech engine's output
    /// can contain the transcript itself, so of that only its own error lines
    /// are kept.
    static func describe(_ error: Error) -> ErrorDetails {
        let ns = error as NSError
        var description: String
        var details: [String]?
        if let shell = error as? Shell.Failure {
            description = "\(shell.command) exited with \(shell.status)"
            let lines = shell.output
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter(isEngineErrorLine)
                .suffix(8)
                .map { scrub(String($0.prefix(240))) }
            details = lines.isEmpty ? nil : Array(lines)
        } else {
            description = explain(error)
        }
        let underlying = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain) \($0.code)" }
        return ErrorDetails(domain: ns.domain, code: ns.code,
                            description: scrub(String(description.prefix(800))),
                            underlying: underlying, details: details)
    }

    /// whisper-cli and crispasr print the transcript as they go; error lines
    /// start with the engine's own prefixes instead.
    static func isEngineErrorLine(_ line: String) -> Bool {
        guard !line.isEmpty, !line.contains("-->") else { return false }
        let prefixes = ["error", "fatal", "warning:", "crispasr", "whisper_", "ggml_", "GGML_", "main:",
                        "libc++abi", "assertion", "terminate called", "killed", "abort", "failed", "metal"]
        let lower = line.lowercased()
        return prefixes.contains { lower.hasPrefix($0.lowercased()) }
    }

    // MARK: - Report

    struct Report: Codable, Sendable {
        struct App: Codable, Sendable {
            var version: String
            var build: String
            var os: String
            var mac: String
            var arch: String
            var memoryGB: Int
        }
        struct Crash: Codable, Sendable {
            var version: String
            var exception: String
            var termination: String?
            var notes: [String]
            var frames: [String]
        }

        var schema = 1
        var kind: Kind
        var stage: String
        var message: String
        var fingerprint: String
        var app: App
        var run: String
        var context: [String: String]
        var error: ErrorDetails?
        var crash: Crash?
        var log: [String]

        static func make(kind: Kind, stage: String, message: String, error: ErrorDetails?,
                         context: [String: String], log: [String], crash: Crash?) -> Report {
            var facts = audioDevices()
            if let model = UserDefaults.standard.string(forKey: ModelStore.preferenceKey) { facts["speechModel"] = model }
            let settings = Settings.load()
            if let path = settings.modelPath { facts["modelFile"] = (path as NSString).lastPathComponent }
            facts["languages"] = settings.languages.isEmpty ? "any" : settings.languages.joined(separator: ",")
            for (key, value) in context { facts[key] = value }
            facts = facts.mapValues { scrub(String($0.prefix(200))) }

            let message = scrub(String(message.prefix(500)))
            // Same problem, same fingerprint: digits (durations, sizes) don't count.
            let identity = [kind.rawValue, stage, error?.domain ?? "", String(error?.code ?? 0),
                            message.filter { !$0.isNumber }, crash?.frames.first ?? ""]
                .joined(separator: "|")
            let fingerprint = SHA256.hash(data: Data(identity.utf8))
                .prefix(12).map { String(format: "%02x", $0) }.joined()

            return Report(
                kind: kind, stage: stage, message: message, fingerprint: fingerprint,
                app: App(version: Diagnostics.version, build: Diagnostics.build, os: osVersion,
                         mac: macModel, arch: architecture, memoryGB: memoryGB),
                run: Diagnostics.run, context: facts, error: error, crash: crash,
                log: Array(log.suffix(120)))
        }
    }

    fileprivate static let store = Store()
}

// MARK: - Store

/// The log lines, the log file and the report queue. Touched on `queue` only.
private final class Store: @unchecked Sendable {
    let queue = DispatchQueue(label: "at.skyline.CallScribe.diagnostics", qos: .utility)
    var started = false
    private(set) var lines: [String] = []

    let logURL: URL
    private let pendingFolder: URL
    private var logHandle: FileHandle?
    private let session = URLSession(configuration: .ephemeral)
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private static let maxLines = 300
    private static let maxLogBytes = 2_000_000
    private static let perDay = 10
    private static let sameProblemEvery: TimeInterval = 24 * 3600
    private static let keepPendingFor: TimeInterval = 14 * 24 * 3600

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        logURL = home.appendingPathComponent("Library/Logs/CallScribe/CallScribe.log")
        pendingFolder = home.appendingPathComponent("Library/Application Support/CallScribe/Reports")
    }

    // MARK: Log

    func append(_ date: Date, _ message: String) {
        let line = "\(clock.string(from: date)) \(Diagnostics.scrub(message))"
        lines.append(line)
        if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
        write(line + "\n")
    }

    func ensureLogFile() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: logURL.path, contents: nil)
        }
    }

    private func write(_ text: String) {
        if logHandle == nil {
            ensureLogFile()
            logHandle = try? FileHandle(forWritingTo: logURL)
            _ = try? logHandle?.seekToEnd()
        }
        guard let handle = logHandle else { return }
        try? handle.write(contentsOf: Data(text.utf8))
        // One older file is kept beside it.
        if let size = try? handle.offset(), size > UInt64(Self.maxLogBytes) {
            try? handle.close()
            logHandle = nil
            let previous = logURL.deletingPathExtension().appendingPathExtension("1.log")
            try? FileManager.default.removeItem(at: previous)
            try? FileManager.default.moveItem(at: logURL, to: previous)
        }
    }

    // MARK: Reports

    /// Queued on disk first, so one a dead network kept back goes out at the
    /// next launch.
    func send(_ report: Diagnostics.Report) {
        guard started, Diagnostics.isEnabled, allowed(report.fingerprint) else { return }
        guard let data = try? JSONEncoder().encode(report) else { return }
        try? FileManager.default.createDirectory(at: pendingFolder, withIntermediateDirectories: true)
        let file = pendingFolder.appendingPathComponent("\(UUID().uuidString).json")
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        upload(file)
    }

    func sendPending() {
        guard Diagnostics.isEnabled else { return }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: pendingFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.pathExtension == "json" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, Date().timeIntervalSince(modified) > Self.keepPendingFor {
                try? FileManager.default.removeItem(at: file)
            } else {
                upload(file)
            }
        }
    }

    private func upload(_ file: URL) {
        guard let data = try? Data(contentsOf: file) else { return }
        var request = URLRequest(url: Diagnostics.endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("CallScribe/\(Diagnostics.version)", forHTTPHeaderField: "User-Agent")
        request.httpBody = data
        session.dataTask(with: request) { [queue] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            queue.async {
                // Delivered, or refused for good (a malformed report won't get
                // better): gone. Offline, rate-limited or a server error: kept.
                if error == nil, (200..<500).contains(status), status != 429 {
                    try? FileManager.default.removeItem(at: file)
                } else {
                    self.append(Date(), "Report not sent yet (\(error.map { ($0 as NSError).code } ?? status)); trying again at the next launch")
                }
            }
        }.resume()
    }

    /// At most one report per problem a day, and ten a day in all.
    private func allowed(_ fingerprint: String) -> Bool {
        let defaults = UserDefaults.standard
        let now = Date()
        var sent = defaults.dictionary(forKey: "reportedProblems") as? [String: Date] ?? [:]
        sent = sent.filter { now.timeIntervalSince($0.value) < 7 * 24 * 3600 }
        if let last = sent[fingerprint], now.timeIntervalSince(last) < Self.sameProblemEvery {
            return false
        }
        let today = clock.string(from: now).prefix(10)
        let count = defaults.string(forKey: "reportsDay") == String(today) ? defaults.integer(forKey: "reportsToday") : 0
        guard count < Self.perDay else { return false }

        sent[fingerprint] = now
        defaults.set(sent, forKey: "reportedProblems")
        defaults.set(String(today), forKey: "reportsDay")
        defaults.set(count + 1, forKey: "reportsToday")
        return true
    }

    // MARK: Crashes

    /// macOS writes a report for every crash; the ones since the last look
    /// are sent at the next launch: what went wrong and where in the code.
    func scanCrashReports() {
        let defaults = UserDefaults.standard
        let now = Date()
        let since = defaults.object(forKey: "crashReportsSeen") as? Date ?? now.addingTimeInterval(-7 * 24 * 3600)
        defaults.set(now, forKey: "crashReportsSeen")

        // macOS moves reports into Retired/ once it has dealt with them.
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports")
        let files = [folder, folder.appendingPathComponent("Retired")].flatMap { folder in
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }
        let crashes = files
            .filter { $0.lastPathComponent.hasPrefix("CallScribe") && $0.pathExtension == "ips" }
            .compactMap { file -> (URL, Date)? in
                guard let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate, date > since else { return nil }
                return (file, date)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(3)

        for (file, _) in crashes {
            guard let crash = Self.parseCrash(file) else { continue }
            append(Date(), "CRASH in \(crash.version): \(crash.exception)")
            send(.make(kind: .crash, stage: "crash", message: crash.exception, error: nil,
                       context: [:], log: [], crash: crash))
        }
    }

    /// A .ips file: one line of JSON about the app, then the report as JSON.
    /// Only the exception, the termination reason, the app's own messages
    /// and the crashed thread's code locations are taken.
    static func parseCrash(_ file: URL) -> Diagnostics.Report.Crash? {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let split = text.firstIndex(of: "\n"),
              let header = try? JSONSerialization.jsonObject(with: Data(text[..<split].utf8)) as? [String: Any],
              header["bug_type"] as? String == "309",
              let body = try? JSONSerialization.jsonObject(with: Data(text[split...].utf8)) as? [String: Any]
        else { return nil }

        let version = "\(header["app_version"] as? String ?? "?") (\(header["build_version"] as? String ?? "?"))"
        let exceptionInfo = body["exception"] as? [String: Any] ?? [:]
        var exception = [exceptionInfo["type"], exceptionInfo["signal"]]
            .compactMap { $0 as? String }.joined(separator: " ")
        if let subtype = exceptionInfo["subtype"] as? String { exception += " — \(subtype)" }
        if exception.isEmpty { exception = "Crash" }

        let terminationInfo = body["termination"] as? [String: Any]
        let termination = terminationInfo.map { info in
            [info["namespace"] as? String, info["indicator"] as? String].compactMap { $0 }.joined(separator: ": ")
        }

        var notes: [String] = []
        if let asi = body["asi"] as? [String: [String]] {
            notes = asi.values.flatMap { $0 }.prefix(6).map { Diagnostics.scrub(String($0.prefix(400))) }
        }

        let images = (body["usedImages"] as? [[String: Any]] ?? []).map { image in
            image["name"] as? String ?? ((image["path"] as? String).map { ($0 as NSString).lastPathComponent } ?? "?")
        }
        func describe(_ frames: [[String: Any]]) -> [String] {
            frames.prefix(30).map { frame in
                let index = frame["imageIndex"] as? Int ?? -1
                let image = images.indices.contains(index) ? images[index] : "?"
                var text = "\(image) +\(frame["imageOffset"] as? Int ?? 0)"
                if let symbol = frame["symbol"] as? String {
                    text += " \(symbol) + \(frame["symbolLocation"] as? Int ?? 0)"
                }
                return Diagnostics.scrub(String(text.prefix(300)))
            }
        }
        var frames: [String] = []
        if let backtrace = body["lastExceptionBacktrace"] as? [[String: Any]], !backtrace.isEmpty {
            frames = ["Exception backtrace:"] + describe(backtrace)
        }
        if let threads = body["threads"] as? [[String: Any]] {
            let faulting = body["faultingThread"] as? Int ?? 0
            if threads.indices.contains(faulting), let crashed = threads[faulting]["frames"] as? [[String: Any]] {
                frames += ["Crashed thread:"] + describe(crashed)
            }
        }
        return .init(version: version, exception: Diagnostics.scrub(exception),
                     termination: termination.map(Diagnostics.scrub),
                     notes: notes, frames: Array(frames.prefix(40)))
    }
}

// MARK: - Audio devices

private struct AudioDevice {
    let id: AudioObjectID

    static func defaultDevice(input: Bool) -> AudioDevice? {
        var address = AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return AudioDevice(id: id)
    }

    /// "Bluetooth, Apple Inc., 24000 Hz, 1 ch"
    func summary(scope: AudioObjectPropertyScope) -> String {
        var parts = [transport]
        if let maker = manufacturer, !maker.isEmpty { parts.append(maker) }
        if let rate = sampleRate { parts.append("\(Int(rate)) Hz") }
        parts.append("\(channels(scope: scope)) ch")
        return parts.joined(separator: ", ")
    }

    var transport: String {
        guard let value: UInt32 = scalar(kAudioDevicePropertyTransportType) else { return "unknown" }
        switch value {
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth LE"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless:
            return "iPhone (Continuity)"
        default:
            let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
            return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "other"
        }
    }

    var sampleRate: Double? { scalar(kAudioDevicePropertyNominalSampleRate) }

    /// The maker, which names a company ("Apple Inc.", "Zoom Video
    /// Communications"), never the owner.
    var manufacturer: String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyManufacturer,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() else { return nil }
        return string as String
    }

    func channels(scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func scalar<T: Numeric & BitwiseCopyable>(_ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}
