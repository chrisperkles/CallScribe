import AVFoundation

/// Shrinks a finished screen video. ScreenCaptureKit writes at a bitrate of its
/// own choosing that can't be set — about 19 Mbit/s for a busy 1080p screen,
/// 8.6 GB an hour — so the file is re-encoded afterwards at a fixed one, the
/// way AudioCompressor does for call audio. Sound is copied as it is.
///
/// The original is only replaced once the smaller copy has been checked; any
/// failure leaves it untouched.
enum VideoCompressor {

    /// Average video bitrate for a quality, in bits per second.
    static func bitrate(width: Int, height: Int, quality: VideoQuality) -> Int {
        // Bits per pixel per second, tuned on screen content (text, UI, a
        // talking head): 1080p → 3 Mbit/s, 720p → 1.4 Mbit/s.
        let pixels = Double(width * height)
        return Int(pixels * quality.bitsPerPixel)
    }

    /// Re-encodes `file` in place. Returns false (and leaves the file as it
    /// was) when the copy can't be made or doesn't check out.
    @discardableResult
    static func compress(_ file: URL, quality: VideoQuality,
                         progress: (@Sendable (Double) -> Void)? = nil) async -> Bool {
        guard quality.recompresses else { return true }
        let temporary = file.deletingLastPathComponent()
            .appendingPathComponent(".\(file.deletingPathExtension().lastPathComponent).shrinking.mp4")
        try? FileManager.default.removeItem(at: temporary)

        do {
            let source = AVURLAsset(url: file)
            let duration = try await source.load(.duration).seconds
            guard duration > 0,
                  let video = try await source.loadTracks(withMediaType: .video).first else {
                Diagnostics.report(.warning, "video.shrink", "The video has no picture or no length")
                return false
            }
            let audio = try await source.loadTracks(withMediaType: .audio)
            let size = try await video.load(.naturalSize)
            let transform = try await video.load(.preferredTransform)
            let audioFormats = try await audio.asyncMap { try await $0.load(.formatDescriptions).first }

            let width = Int(size.width), height = Int(size.height)
            let bitsPerSecond = bitrate(width: width, height: height, quality: quality)

            // Already small enough (a still window): nothing to gain.
            let fileBits = Double((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0) * 8
            if fileBits / duration < Double(bitsPerSecond) * 1.3 { return true }

            // The encode blocks its thread for minutes: a thread of its own,
            // not one of Swift's few shared ones.
            nonisolated(unsafe) let sourceAsset = source, videoTrack = video, audioTracks = audio
            nonisolated(unsafe) let formats = audioFormats
            let ok = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try transcode(
                            source: sourceAsset, video: videoTrack, audio: audioTracks, audioFormats: formats,
                            width: width, height: height, transform: transform,
                            bitsPerSecond: bitsPerSecond, duration: duration, to: temporary, progress: progress)
                    })
                }
            }
            guard ok else {
                try? FileManager.default.removeItem(at: temporary)
                Diagnostics.report(.warning, "video.shrink", "Making the video smaller didn't finish",
                                   context: ["size": "\(width)x\(height)", "quality": "\(quality)"])
                return false
            }

            // Same length (within a frame or two), and actually smaller.
            let copy = AVURLAsset(url: temporary)
            let copyDuration = try await copy.load(.duration).seconds
            let copySize = (try? FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? Int) ?? 0
            let originalSize = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            guard abs(copyDuration - duration) < 0.5, copySize > 0, copySize < originalSize else {
                NSLog("CallScribe: video copy rejected (\(copyDuration) s vs \(duration) s, \(copySize) vs \(originalSize) bytes)")
                Diagnostics.report(.warning, "video.shrink", "The smaller copy didn't check out; original kept",
                                   context: ["copy": "\(Int(copyDuration)) s, \(copySize / 1_000_000) MB",
                                             "original": "\(Int(duration)) s, \(originalSize / 1_000_000) MB"])
                try? FileManager.default.removeItem(at: temporary)
                return false
            }
            _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
            Diagnostics.note("Video made smaller: \(width)x\(height), \(originalSize / 1_000_000) → \(copySize / 1_000_000) MB")
            return true
        } catch {
            NSLog("CallScribe: video compression failed: \(error.localizedDescription)")
            Diagnostics.report(.warning, "video.shrink", "Making the video smaller failed", error: error)
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
    }

    /// Every video in a call folder ("video 00.12.34 – Zoom.mp4"), one after
    /// another, each at the quality it was recorded at (by file name), else `fallback`.
    static func compressSession(at directory: URL, qualities: [String: VideoQuality] = [:],
                                fallback: VideoQuality) async {
        removeLeftovers(in: directory)
        for file in videos(in: directory) {
            await compress(file, quality: qualities[file.lastPathComponent] ?? fallback)
        }
    }

    /// Call videos whose shrinking a quit cut short: the half-written copy
    /// goes, and the video is made smaller again.
    static func finishInterrupted(in root: URL, fallback: VideoQuality) async {
        let fm = FileManager.default
        let sessions = (try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for session in sessions where SessionFolder.isSession(session) {
            let names = (try? fm.contentsOfDirectory(atPath: session.path)) ?? []
            guard names.contains(where: { $0.hasPrefix(".") && $0.hasSuffix(".shrinking.mp4") }) else { continue }
            await compressSession(at: session, fallback: fallback)
        }
    }

    private static func videos(in directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("video ") && $0.pathExtension == "mp4" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Half-written copies from a compression that a quit interrupted.
    static func removeLeftovers(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(".") && name.hasSuffix(".shrinking.mp4") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: - Reader → writer

    private static func transcode(
        source: AVURLAsset, video: AVAssetTrack, audio: [AVAssetTrack], audioFormats: [CMFormatDescription?],
        width: Int, height: Int, transform: CGAffineTransform, bitsPerSecond: Int,
        duration: Double, to output: URL, progress: (@Sendable (Double) -> Void)?
    ) throws -> Bool {
        let reader = try AVAssetReader(asset: source)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        // The index at the front: the file plays while still downloading
        // (a link in a chat, a browser).
        writer.shouldOptimizeForNetworkUse = true

        let videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitsPerSecond,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoExpectedSourceFrameRateKey: 30,
            ] as [String: Any],
        ])
        videoIn.expectsMediaDataInRealTime = false
        videoIn.transform = transform
        writer.add(videoIn)

        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = [(videoOut, videoIn)]
        for (track, format) in zip(audio, audioFormats) {
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            reader.add(out)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            pairs.append((out, input))
        }

        guard reader.startReading(), writer.startWriting() else {
            NSLog("CallScribe: video compression didn't start: \(String(describing: reader.error ?? writer.error))")
            return false
        }
        writer.startSession(atSourceTime: .zero)

        // Reported once per percent, not once per frame.
        final class LastReported: @unchecked Sendable { var percent = -1 }
        let reported = LastReported()

        let group = DispatchGroup()
        for (index, (out, input)) in pairs.enumerated() {
            nonisolated(unsafe) let out = out
            nonisolated(unsafe) let input = input
            nonisolated(unsafe) let reader = reader
            nonisolated(unsafe) let writer = writer
            let isVideo = index == 0
            group.enter()
            // Marks the input finished and leaves the group exactly once. Only
            // ever called on this input's own serial queue.
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            let end = {
                guard !once.done else { return }
                once.done = true
                input.markAsFinished()
                group.leave()
            }
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "CallScribe.VideoCompressor.\(index)")) {
                while input.isReadyForMoreMediaData {
                    guard reader.status == .reading, let sample = out.copyNextSampleBuffer() else {
                        end()
                        return
                    }
                    if isVideo, let progress {
                        let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                        let percent = time.isFinite ? min(100, Int(time / duration * 100)) : 0
                        if percent > reported.percent {
                            reported.percent = percent
                            progress(Double(percent) / 100)
                        }
                    }
                    if !input.append(sample) {
                        // The writer failed; it won't ask for more, so end
                        // here or the wait below never returns.
                        reader.cancelReading()
                        end()
                        return
                    }
                }
                // Not ready because the writer failed rather than because it
                // is busy: it won't call again.
                if writer.status == .failed || writer.status == .cancelled { end() }
            }
        }
        group.wait()

        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()

        guard reader.status == .completed, writer.status == .completed else {
            NSLog("CallScribe: video compression ended with reader \(reader.status.rawValue) writer \(writer.status.rawValue): \(String(describing: writer.error ?? reader.error))")
            return false
        }
        return true
    }
}

/// How big a screen video ends up.
enum VideoQuality: String, CaseIterable, Identifiable, Sendable {
    /// 720p, small enough to send around.
    case small
    /// 1080p: text stays readable, about 1.4 GB an hour.
    case standard
    /// As ScreenCaptureKit records it, up to 4K. Large.
    case full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .small: return "Small · 720p"
        case .standard: return "Standard · 1080p"
        case .full: return "Full · up to 4K"
        }
    }

    var detail: String {
        switch self {
        case .small: return "about 0.6 GB per hour"
        case .standard: return "about 1.4 GB per hour"
        case .full: return "up to 10 GB per hour"
        }
    }

    /// Longest side of the recorded picture, in pixels.
    var longestSide: CGFloat {
        switch self {
        case .small: return 1280
        case .standard: return 1920
        case .full: return 3840
        }
    }

    var recompresses: Bool { self != .full }

    var bitsPerPixel: Double {
        switch self {
        case .small: return 1.5
        case .standard: return 1.45
        case .full: return 0
        }
    }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result: [T] = []
        result.reserveCapacity(count)
        for element in self { result.append(try await transform(element)) }
        return result
    }
}
