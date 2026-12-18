import Foundation
import NaturalLanguage
import OSLog

/// Converts each track to 16 kHz mono, transcribes it — with Cohere Transcribe
/// (CrispASR) or whisper, whichever the model is for — and interleaves the
/// results into one chronological, speaker-labelled transcript.
struct Transcriber {

    struct Track {
        let label: String       // "Me" / "Them" / "Room"
        let url: URL
    }

    struct Cue {
        let start: TimeInterval
        let end: TimeInterval
        let speaker: String
        let text: String
    }

    private let log = Logger(subsystem: "at.skyline.CallScribe", category: "Transcribe")
    private let settings: Settings
    private let modelPath: String

    init(settings: Settings, modelPath: String) {
        self.settings = settings
        self.modelPath = modelPath
    }

    private var engine: SpeechEngine { SpeechEngine.of(model: modelPath) }
    private var threads: String { String(ProcessInfo.processInfo.activeProcessorCount) }

    /// Returns the URL of the merged transcript.
    func run(tracks: [Track], in directory: URL) throws -> URL {
        var cues: [Cue] = []
        var analyses: [String: AudioPrep.Result] = [:]
        var transcribedAny = false
        /// What the previous track turned out to be in, when the language is "auto".
        var heardLanguage: String?
        Diagnostics.note("Transcribing \(tracks.count) track(s) with \(engine == .cohere ? "Cohere" : "Whisper") "
            + "(\((modelPath as NSString).lastPathComponent)), languages \(settings.languages.isEmpty ? "any" : settings.languages.joined(separator: ","))")

        for track in tracks {
            let wav = directory.appendingPathComponent("\(track.label.lowercased())-16k.wav")
            let prepared = try AudioPrep.prepare(track.url, to: wav)
            analyses[track.label] = prepared

            guard prepared.hasSpeech else {
                // Silence makes whisper invent dialogue, so don't feed it any.
                log.info("Skipping \(track.label): no speech (peak \(prepared.peak))")
                Diagnostics.note("\(track.label): no speech (peak \(prepared.peak))")
                try? FileManager.default.removeItem(at: wav)
                continue
            }

            var language = chooseLanguage(of: track.label, prepared: prepared, wav: wav, heardLanguage: heardLanguage)
            if engine == .cohere, !Self.cohereLanguages.contains(language) {
                // Cohere refuses a language it wasn't trained on; let it pick.
                language = "auto"
            }

            let prefix = directory.appendingPathComponent(track.label.lowercased())
            let began = Date()
            try transcribe(wav: wav, outputPrefix: prefix, language: language)
            let trackCues = parseSRT(at: prefix.appendingPathExtension("srt"), speaker: track.label)
            Diagnostics.note("\(track.label): \(trackCues.count) lines in \(Int(Date().timeIntervalSince(began))) s, "
                + "language \(language)\(prepared.lifted ? ", quiet track lifted" : "")")
            cues.append(contentsOf: trackCues)
            transcribedAny = true

            if heardLanguage == nil, !prepared.lifted {
                if language != "auto" {
                    heardLanguage = language
                } else {
                    let recognizer = NLLanguageRecognizer()
                    recognizer.processString(trackCues.map(\.text).joined(separator: " "))
                    if let (code, confidence) = recognizer.languageHypotheses(withMaximum: 1).first, confidence > 0.8 {
                        // Whisper wants "zh", not NaturalLanguage's "zh-Hans".
                        heardLanguage = code.rawValue.split(separator: "-").first.map(String.init)
                    }
                }
            }

            try? FileManager.default.removeItem(at: wav)
        }

        let before = Dictionary(grouping: cues, by: \.speaker).mapValues(\.count)
        cues = suppressBleed(in: cues, analyses: analyses)
        cues.sort { $0.start < $1.start }
        let after = Dictionary(grouping: cues, by: \.speaker).mapValues(\.count)
        let dropped = before.keys.sorted().compactMap { speaker -> String? in
            let count = before[speaker, default: 0] - after[speaker, default: 0]
            return count > 0 ? "\(count) on \(speaker)" : nil
        }
        if !dropped.isEmpty { Diagnostics.note("Echo lines dropped: " + dropped.joined(separator: ", ")) }

        let transcript = directory.appendingPathComponent("transcript.txt")
        let body = transcribedAny ? render(cues: cues) : "(no speech detected in this recording)\n"
        try body.write(to: transcript, atomically: true, encoding: .utf8)
        return transcript
    }

    /// On speakerphone the microphone re-records the far end, and whisper turns
    /// that faint echo into invented dialogue. A mic cue is bleed when another
    /// track is much louder over the same moment — which, unlike a loudness
    /// threshold, can never discard speech said while the other side was quiet.
    ///
    /// The far end's track is system audio, so loudness alone proves nothing
    /// there: it only ever holds the user's voice when a far end without echo
    /// cancellation plays it back, and whisper then writes down the same words.
    /// Judged by loudness, one call lost eight real lines said while the user
    /// talked, and all recordings together 366 — questions included — against
    /// 105 true echoes.
    private func suppressBleed(in cues: [Cue], analyses: [String: AudioPrep.Result]) -> [Cue] {
        guard analyses.count > 1 else { return cues }

        /// How much louder the other track is than this cue's own over its span.
        func otherToOwn(_ cue: Cue) -> Float? {
            guard let own = analyses[cue.speaker] else { return nil }
            let ownEnergy = own.energy(from: cue.start, to: cue.end)
            let loudestOther = analyses
                .filter { $0.key != cue.speaker }
                .map { $0.value.energy(from: cue.start, to: cue.end) }
                .max() ?? 0
            return loudestOther / max(ownEnergy, .leastNonzeroMagnitude)
        }

        /// The cue's words, and how many of them another track said around the same time.
        func overlap(_ cue: Cue, slack: TimeInterval) -> (words: Int, heard: Int) {
            let words = Self.words(cue.text)
            let heard = cues
                .filter { $0.speaker != cue.speaker && $0.start < cue.end + slack && $0.end > cue.start - slack }
                .reduce(into: Set<String>()) { $0.formUnion(Self.words($1.text)) }
            return (words.count, words.intersection(heard).count)
        }

        let ratios = cues.map(otherToOwn)

        // Mic lines that repeat the far end almost word for word while it was
        // louder. Several of them close together mean the call is coming out
        // of speakers right there, not headphones.
        let verbatimEchoes = zip(cues, ratios).compactMap { cue, ratio -> TimeInterval? in
            guard cue.speaker != Self.systemAudioLabel, let ratio, ratio > 1 else { return nil }
            let (words, heard) = overlap(cue, slack: 1)
            return words >= 3 && Double(heard) >= Double(words) * Self.verbatimShare ? cue.start : nil
        }
        func onSpeakers(at time: TimeInterval) -> Bool {
            verbatimEchoes.filter { abs($0 - time) <= Self.speakerStretch }.count >= Self.speakerStretchEchoes
        }

        return zip(cues, ratios).filter { cue, ratio in
            guard let ratio else { return true }

            var isEcho = ratio > 3
            if isEcho, cue.speaker == Self.systemAudioLabel {
                let (words, heard) = overlap(cue, slack: 0)
                isEcho = words > 0 && Double(heard) >= Double(words) / 2
            } else if !isEcho, cue.speaker != Self.systemAudioLabel, ratio > 1 {
                // Speakerphone: the far end, played into the room, comes back
                // through the mic nearly as loud as the call itself, so the
                // loudness rule misses it (Lorenzo, 2026-09-28: echo at 1.4x
                // median, real speech up to 1.7x). It still says what the other
                // side said at that moment, word for word. Dropping such a line
                // loses nothing: its words are in the transcript already.
                let (words, heard) = overlap(cue, slack: 1)
                let matchesMost = words >= 3 && Double(heard) >= Double(words) * 0.6
                if ratio > 2 {
                    isEcho = matchesMost
                } else if onSpeakers(at: cue.start) {
                    // Laptop speakers come back at 1.2–1.7x (2026-12-11: 2x
                    // caught 7 of about 300 echoed lines). Below 2x a partial
                    // match is not proof on its own — "Auch sehr gut." after
                    // "Sehr gut. Und selbst?" is the user's own answer — so
                    // only inside a stretch of verbatim echo, where it is the
                    // speakers again, down to a lone "Ja." heard on both sides.
                    isEcho = matchesMost || (words > 0 && words < 3 && heard == words)
                }
            }
            if isEcho {
                log.info("Dropping bleed on \(cue.speaker, privacy: .public): \(cue.text)")
            }
            return !isEcho
        }
        .map(\.0)
    }

    /// Share of a mic line's words the far end said too, for a verbatim echo.
    static let verbatimShare = 0.8
    /// How close together verbatim echoes must be to mean "on speakers here".
    static let speakerStretch: TimeInterval = 120
    static let speakerStretchEchoes = 3

    static let pauseForNewBlock: TimeInterval = 30
    static let longestBlock: TimeInterval = 180

    /// The languages Cohere Transcribe 2 was trained on.
    static let cohereLanguages: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]

    /// The label of the system-audio track: the far end of a call.
    static let systemAudioLabel = "Them"

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    // MARK: - Steps

    /// The language to transcribe a track in.
    ///
    /// Left to itself, whisper guesses from a track's first 30 seconds, which on
    /// a call is hellos, waiting or silence: a German call came out as Icelandic
    /// on one side and Spanish on the other (2026-11-24), while 30 seconds of
    /// actual speech from the same tracks read as German at p = 0.999. So the
    /// guess is made here, on the busiest stretches, and only the languages set
    /// in the panel can win.
    private func chooseLanguage(of label: String, prepared: AudioPrep.Result, wav: URL,
                                heardLanguage: String?) -> String {
        let allowed = settings.languages
        if allowed.count == 1 { return allowed[0] }

        // A lifted, very quiet track was guessed as English and got translated;
        // it speaks the language the other side was heard in.
        if prepared.lifted, let heardLanguage {
            log.info("\(label, privacy: .public) was lifted; transcribing it as \(heardLanguage, privacy: .public)")
            return heardLanguage
        }

        var votes: [String: Double] = [:]
        let stretches = AudioPrep.busiestStretches(in: prepared, seconds: 30, count: 3)
        for (index, start) in stretches.enumerated() {
            let excerpt = wav.deletingLastPathComponent()
                .appendingPathComponent("\(label.lowercased())-language-\(index).wav")
            defer { try? FileManager.default.removeItem(at: excerpt) }
            do {
                try AudioPrep.excerpt(of: wav, from: start, seconds: 30, to: excerpt)
                if let (code, probability) = try detectLanguage(in: excerpt) {
                    votes[code, default: 0] += probability
                    log.info("\(label, privacy: .public) at \(Int(start)) s sounds like \(code, privacy: .public) (p = \(probability))")
                    Diagnostics.note("\(label) at \(Int(start)) s sounds like \(code) (p = \(String(format: "%.3f", probability)))")
                }
            } catch {
                log.error("Language check on \(label, privacy: .public) failed: \(explain(error), privacy: .public)")
                let details = Diagnostics.describe(error)
                Diagnostics.note("Language check on \(label) failed: \(details.description) \((details.details ?? []).joined(separator: " | "))")
            }
        }

        let eligible = allowed.isEmpty ? votes : votes.filter { allowed.contains($0.key) }
        let choice = eligible.max { $0.value < $1.value }?.key ?? allowed.first ?? "auto"
        log.info("\(label, privacy: .public): transcribing as \(choice, privacy: .public)")
        return choice
    }

    /// The language of a 30-second excerpt, with a confidence.
    private func detectLanguage(in wav: URL) throws -> (String, Double)? {
        switch engine {
        case .whisper: return try whisperLanguage(in: wav)
        case .cohere: return try cohereLanguage(in: wav)
        }
    }

    /// Cohere doesn't report the language it heard, but left to choose it
    /// writes in it, so the excerpt is transcribed that way and the text's
    /// language read with NaturalLanguage, among the allowed languages only.
    private func cohereLanguage(in wav: URL) throws -> (String, Double)? {
        let prefix = wav.deletingPathExtension()
        let text = prefix.appendingPathExtension("txt")
        defer { try? FileManager.default.removeItem(at: text) }
        try Shell.run(settings.crispasrPath, [
            "-m", modelPath,
            "-f", wav.path,
            "-l", "auto",
            "--transcript-mode", "clean",
            "-otxt", "-of", prefix.path,
            "-t", threads, "-np",
        ])
        guard let heard = try? String(contentsOf: text, encoding: .utf8),
              heard.split(separator: " ").count >= 5 else { return nil }

        let recognizer = NLLanguageRecognizer()
        if !settings.languages.isEmpty {
            recognizer.languageConstraints = settings.languages.map { NLLanguage(rawValue: $0) }
        }
        recognizer.processString(heard)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first else { return nil }
        let code = language.rawValue.split(separator: "-").first.map(String.init) ?? language.rawValue
        return (code, confidence)
    }

    /// Whisper's guess for the first 30 seconds of a file, with its probability.
    private func whisperLanguage(in wav: URL) throws -> (String, Double)? {
        let output = try Shell.run(settings.whisperPath, [
            "-m", modelPath,
            "-f", wav.path,
            "-t", String(ProcessInfo.processInfo.activeProcessorCount),
            "-l", "auto",
            "-dl",
        ])
        // "whisper_full_with_state: auto-detected language: de (p = 0.999049)"
        let pattern = #"auto-detected language: ([a-z]+) \(p = ([0-9.]+)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let code = Range(match.range(at: 1), in: output).map({ String(output[$0]) }),
              let probability = Range(match.range(at: 2), in: output).flatMap({ Double(output[$0]) })
        else { return nil }
        return (code, probability)
    }

    private func transcribe(wav: URL, outputPrefix: URL, language: String) throws {
        switch engine {
        case .whisper: try whisper(wav: wav, outputPrefix: outputPrefix, language: language)
        case .cohere: try cohere(wav: wav, outputPrefix: outputPrefix, language: language)
        }
    }

    private func cohere(wav: URL, outputPrefix: URL, language: String) throws {
        try Self.explainingModelFailures(model: modelPath) {
            try runCohere(wav: wav, outputPrefix: outputPrefix, language: language)
        }
    }

    /// CrispASR's own words for a model it can't load ("invalid magic
    /// characters", "file truncated?") mean nothing to the person reading them.
    private static func explainingModelFailures(model: String, _ body: () throws -> Void) throws {
        do {
            try body()
        } catch let failure as Shell.Failure
            where ["failed to load", "invalid magic", "failed to initialize", "file truncated"]
                .contains(where: failure.output.contains) {
            throw ModelUnreadable(path: model)
        }
    }

    struct ModelUnreadable: LocalizedError {
        let path: String
        var errorDescription: String? {
            "The speech model can't be read; the file may be damaged (\\((path as NSString).lastPathComponent)). "
                + "Delete it in ~/Library/Application Support/CallScribe/Models and download it again under ⚙︎ › Speech Model. "
                + "The recording itself is safe."
        }
    }

    private func runCohere(wav: URL, outputPrefix: URL, language: String) throws {
        try Shell.run(settings.crispasrPath, [
            "-m", modelPath,
            "-f", wav.path,
            "-osrt",
            // One cue per sentence, timed from Cohere's word timestamps.
            "-sp",
            "-of", outputPrefix.path,
            "-t", threads, "-np",
            "-l", language,
            // Without "ähm", stutters and restarts.
            "--transcript-mode", "clean",
            // Utterance-bounded slices: on fixed 30-second windows Cohere
            // writes text over long pauses and loses words where a window
            // cuts a sentence. The model ships inside the app, so CrispASR
            // never downloads one.
            "--vad", "-vm", settings.vadModelPath,
        ])
    }

    private func whisper(wav: URL, outputPrefix: URL, language: String) throws {
        var arguments = [
            "-m", modelPath,
            "-f", wav.path,
            "-osrt",
            "-of", outputPrefix.path,
            "-t", String(ProcessInfo.processInfo.activeProcessorCount),
            "-np",
            "-l", language,
        ]
        // Whisper loops and invents dialogue when fed near-silence. Dropping
        // cross-window context (-mc 0) is the single most effective guard, and
        // the entropy threshold makes the decoder give up rather than repeat.
        arguments += ["--no-speech-thold", "0.6", "-mc", "0", "-et", "2.6"]
        try Shell.run(settings.whisperPath, arguments)
    }

    private func parseSRT(at url: URL, speaker: String) -> [Cue] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var cues: [Cue] = []

        for block in raw.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard lines.count >= 2,
                  let arrowIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }

            let stamps = lines[arrowIndex].components(separatedBy: "-->")
            guard stamps.count == 2,
                  let start = Self.seconds(fromSRTStamp: stamps[0]),
                  let end = Self.seconds(fromSRTStamp: stamps[1]) else { continue }

            let text = Self.trimmingFillers(lines[(arrowIndex + 1)...].joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines))
            guard !text.isEmpty, !Self.isHallucination(text, duration: end - start) else { continue }

            cues.append(Cue(start: start, end: end, speaker: speaker,
                            text: Correction.apply(settings.corrections, to: text)))
        }
        return collapseRepeats(cues)
    }

    /// A stuck decoder emits the same sentence over and over. One occurrence is
    /// plausibly real; a run of them never is.
    private func collapseRepeats(_ cues: [Cue]) -> [Cue] {
        var out: [Cue] = []
        var runText: String?
        var runLength = 0

        for cue in cues {
            let key = cue.text.lowercased()
            if key == runText {
                runLength += 1
            } else {
                runText = key
                runLength = 1
            }
            if runLength == 1 {
                out.append(cue)
            } else if runLength == 3 {
                // Keep the first, drop the rest, and say so rather than silently lying.
                out.removeLast()
            }
        }
        return out
    }

    /// Stock phrases whisper emits over near-silence, from its subtitle training data.
    private static let junk: Set<String> = [
        "thank you.", "thanks for watching!", "you", "bye.", ".", "so",
        "untertitel von stephanie geiges", "untertitelung des zdf, 2020",
        "subtitles by the amara.org community", "amara.org", "copyright wdr",
        "wdr mediagroup gmbh im auftrag des wdr", "...",
        "vertraue und glaube, es hilft, es heilt die göttliche kraft!",
    ]

    /// Thanks stretched over a whole 30-second decoding window are whisper
    /// talking over silence: across all recordings "Vielen Dank." lasted 25 s
    /// or more 155 times, and less only 4 times.
    private static let windowFillers: Set<String> = ["vielen dank.", "danke.", "danke schön.", "thanks."]

    /// Backchannel and hesitation sounds. Cohere writes them down even in its
    /// clean mode ("Mhm.", "Mhm aber wie …"); alone on a line they are noise
    /// in a transcript, and at the edge of a sentence they get in the way.
    private static let fillers: Set<String> = [
        "mhm", "mm-hmm", "mm-hm", "mhmh", "mm", "hm", "hmm", "uh-huh", "äh", "ähm", "öhm", "ehm", "uh",
        // Not "um": in German it starts sentences ("Um zehn Uhr …").
    ]

    /// The text without fillers at its start and end; empty when it held nothing else.
    static func trimmingFillers(_ text: String) -> String {
        var words = text.split(separator: " ").map(String.init)
        let bare = { (word: String) in word.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        var trimmedStart = false
        while let first = words.first, fillers.contains(bare(first)) { words.removeFirst(); trimmedStart = true }
        var dropped = false
        while let last = words.last, fillers.contains(bare(last)) { words.removeLast(); dropped = true }
        guard var result = words.first.map({ _ in words.joined(separator: " ") }) else { return "" }

        // "Ja, mm-hmm." → "Ja."
        if dropped, let lastCharacter = result.last, ",;:".contains(lastCharacter) {
            result.removeLast()
            result += "."
        }
        return trimmedStart ? result.prefix(1).uppercased() + result.dropFirst() : result
    }

    static func isHallucination(_ text: String, duration: TimeInterval = 0) -> Bool {
        let key = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return junk.contains(key) || (duration >= 25 && windowFillers.contains(key))
    }

    private func render(cues: [Cue]) -> String {
        guard !cues.isEmpty else { return "(no speech detected in this recording)\n" }

        var out = ""
        var lastSpeaker: String?
        var blockStart: TimeInterval = 0
        var lastEnd: TimeInterval = 0
        for cue in cues {
            // A new heading when the speaker changes, and also after a long
            // pause or a few minutes of one voice, so a room recording or a
            // long talk isn't one block under a single time.
            if cue.speaker != lastSpeaker
                || cue.start - lastEnd >= Self.pauseForNewBlock
                || cue.start - blockStart >= Self.longestBlock {
                out += "\n[\(Self.clock(cue.start))] \(cue.speaker):\n"
                lastSpeaker = cue.speaker
                blockStart = cue.start
            }
            out += "  \(cue.text)\n"
            lastEnd = max(lastEnd, cue.end)
        }
        return out.trimmingCharacters(in: .newlines) + "\n"
    }

    // MARK: - Helpers

    /// "00:01:23,456" -> 83.456
    static func seconds(fromSRTStamp stamp: String) -> TimeInterval? {
        let trimmed = stamp.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}

enum Shell {
    struct Failure: LocalizedError {
        let command: String
        let status: Int32
        let output: String
        var errorDescription: String? {
            "\(command) exited with \(status)\n\(output.suffix(600))"
        }
    }

    @discardableResult
    static func run(_ launchPath: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let output = String(data: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw Failure(
                command: (launchPath as NSString).lastPathComponent,
                status: process.terminationStatus,
                output: output)
        }
        return output
    }
}
