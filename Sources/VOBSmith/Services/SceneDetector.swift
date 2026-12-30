import Foundation
import CVOBSmithBridge

enum SceneDetectionMode: Hashable, Sendable {
    case blackFrames(minDuration: Double)
    case blackFramesAndSilence(minDuration: Double)

    var minBlackDuration: Double {
        switch self {
        case .blackFrames(let d), .blackFramesAndSilence(let d):
            return d
        }
    }

    var requireSilence: Bool {
        if case .blackFramesAndSilence = self { return true }
        return false
    }

    var displayLabel: String {
        switch self {
        case .blackFrames(let d):
            return String(format: "Black Frames (≥ %.1fs)", d)
        case .blackFramesAndSilence(let d):
            return String(format: "Black Frames + Silence (≥ %.1fs)", d)
        }
    }
}

final class SceneDetectionCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(process: Process) {
        lock.lock()
        let alreadyCancelled = cancelled
        self.process = process
        lock.unlock()
        if alreadyCancelled && process.isRunning {
            process.terminate()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

enum SceneDetectionError: LocalizedError {
    case ffmpegNotFound
    case streamOpenFailed
    case cancelled
    case ffmpegFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .ffmpegNotFound:
            return "ffmpeg is required for scene detection. Install it via Homebrew (brew install ffmpeg)."
        case .streamOpenFailed:
            return "Could not open DVD title for scene detection."
        case .cancelled:
            return "Scene detection cancelled."
        case .ffmpegFailed(let code):
            return "ffmpeg scene detection failed (exit code \(code))."
        }
    }
}

private final class SceneStreamBridge: @unchecked Sendable {
    let writeFD: Int32
    let cancelToken: SceneDetectionCancelToken
    private var lastReportTime: CFAbsoluteTime = 0
    let onProgress: (Double) -> Void

    init(writeFD: Int32, cancelToken: SceneDetectionCancelToken, onProgress: @escaping (Double) -> Void) {
        self.writeFD = writeFD
        self.cancelToken = cancelToken
        self.onProgress = onProgress
    }

    func writeAll(data: UnsafePointer<UInt8>, len: Int) -> Bool {
        var offset = 0
        while offset < len {
            if cancelToken.isCancelled { return false }
            let n = Darwin.write(writeFD, data.advanced(by: offset), len - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    func reportProgress(sectorsDone: UInt64, totalSectors: UInt64) {
        guard totalSectors > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastReportTime >= 0.15 || sectorsDone >= totalSectors {
            lastReportTime = now
            onProgress(min(1.0, Double(sectorsDone) / Double(totalSectors)))
        }
    }
}

struct SceneDetector {
    /// Streams a 1-based DVD title from `libdvdread` into `ffmpeg` running `blackdetect`
    /// (and optionally `silencedetect`), returning non-black `ClipRange` segments with black gaps stripped.
    static func detectScenes(
        dvdDevicePath: String,
        titleIndex: Int,
        titleDurationSeconds: Double,
        sourceFilePath: String? = nil,
        mode: SceneDetectionMode,
        minClipDuration: Double = 30.0,
        cancelToken: SceneDetectionCancelToken,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [ClipRange] {
        guard let ffmpegPath = BinaryLocator.findFFmpeg() else {
            throw SceneDetectionError.ffmpegNotFound
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let minDurStr = String(format: "%.2f", mode.minBlackDuration)
                let sampleFps: Int = {
                    if mode.minBlackDuration <= 0.25 { return 8 }
                    if mode.minBlackDuration <= 0.50 { return 5 }
                    return 4
                }()
                let vf = "setpts=PTS-STARTPTS,fps=\(sampleFps),scale=160:-2:flags=fast_bilinear,blackdetect=d=\(minDurStr):pic_th=0.95:pix_th=0.10"

                var args: [String] = ["-hide_banner", "-threads", "0", "-skip_frame", "noref"]
                if let filePath = sourceFilePath {
                    args += ["-i", filePath]
                } else {
                    args += ["-fflags", "+genpts", "-f", "mpeg", "-i", "pipe:0"]
                }
                args += ["-sn", "-dn", "-vf", vf]

                if mode.requireSilence {
                    args += ["-af", "asetpts=PTS-STARTPTS,silencedetect=noise=-35dB:d=0.4"]
                } else {
                    args += ["-an"]
                }

                args += ["-f", "null", "-"]

                let process = Process()
                process.executableURL = URL(fileURLWithPath: ffmpegPath)
                process.arguments = args

                let stdinPipe: Pipe? = (sourceFilePath == nil) ? Pipe() : nil
                let stderrPipe = Pipe()
                if let stdinPipe {
                    process.standardInput = stdinPipe
                } else {
                    process.standardInput = FileHandle.nullDevice
                }
                process.standardOutput = FileHandle.nullDevice
                process.standardError = stderrPipe

                let stderrLock = NSLock()
                var stderrText = ""
                let isDirectFile = (sourceFilePath != nil)
                let timeRegex = try? NSRegularExpression(pattern: #"time=(\d+):(\d+):(\d+(?:\.\d+)?)"#)
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                    stderrLock.lock()
                    stderrText.append(chunk)
                    stderrLock.unlock()

                    if isDirectFile, titleDurationSeconds > 0, let timeRegex {
                        let ns = chunk as NSString
                        let matches = timeRegex.matches(in: chunk, range: NSRange(location: 0, length: ns.length))
                        if let last = matches.last, last.numberOfRanges >= 4,
                           let h = Double(ns.substring(with: last.range(at: 1))),
                           let m = Double(ns.substring(with: last.range(at: 2))),
                           let s = Double(ns.substring(with: last.range(at: 3))) {
                            let secs = h * 3600 + m * 60 + s
                            onProgress(min(1.0, secs / titleDurationSeconds))
                        }
                    }
                }

                do {
                    try process.run()
                } catch {
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                    return
                }

                cancelToken.attach(process: process)

                var streamResult: Int32 = 0
                if let stdinPipe {
                    let bridge = SceneStreamBridge(
                        writeFD: stdinPipe.fileHandleForWriting.fileDescriptor,
                        cancelToken: cancelToken,
                        onProgress: onProgress
                    )
                    let unmanaged = Unmanaged.passUnretained(bridge).toOpaque()

                    streamResult = dvdDevicePath.withCString { cPath in
                        vobsmith_stream_title_chapters(
                            cPath,
                            Int32(titleIndex),
                            0,
                            0,
                            { userData, data, len, sectorsDone, totalSectors -> Int32 in
                                guard let userData, let data else { return 1 }
                                let b = Unmanaged<SceneStreamBridge>.fromOpaque(userData).takeUnretainedValue()
                                if b.cancelToken.isCancelled { return 1 }
                                if !b.writeAll(data: data, len: len) { return 1 }
                                b.reportProgress(sectorsDone: sectorsDone, totalSectors: totalSectors)
                                return 0
                            },
                            unmanaged
                        )
                    }

                    try? stdinPipe.fileHandleForWriting.close()
                }

                process.waitUntilExit()
                stderrPipe.fileHandleForReading.readabilityHandler = nil

                // Drain any remaining stderr bytes after process exit
                let tailData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                if !tailData.isEmpty, let tailStr = String(data: tailData, encoding: .utf8) {
                    stderrLock.lock()
                    stderrText.append(tailStr)
                    stderrLock.unlock()
                }

                if cancelToken.isCancelled {
                    continuation.resume(throwing: SceneDetectionError.cancelled)
                    return
                }

                if streamResult < 0 {
                    continuation.resume(throwing: SceneDetectionError.streamOpenFailed)
                    return
                }

                let exitCode = process.terminationStatus
                guard exitCode == 0 else {
                    continuation.resume(throwing: SceneDetectionError.ffmpegFailed(exitCode))
                    return
                }

                stderrLock.lock()
                let capturedStderr = stderrText
                stderrLock.unlock()

                let blackGaps = parseBlackIntervals(from: capturedStderr)
                let effectiveGaps: [(start: Double, end: Double)]
                if mode.requireSilence {
                    let silenceGaps = parseSilenceIntervals(from: capturedStderr, fallbackEnd: titleDurationSeconds)
                    if silenceGaps.isEmpty {
                        effectiveGaps = blackGaps
                    } else {
                        effectiveGaps = blackGaps.filter { b in
                            silenceGaps.contains { s in
                                // Overlap with ±0.5s tolerance
                                s.end >= (b.start - 0.5) && s.start <= (b.end + 0.5)
                            }
                        }
                    }
                } else {
                    effectiveGaps = blackGaps
                }

                let clips = buildClipsFromBlackGaps(
                    gaps: effectiveGaps,
                    totalDuration: titleDurationSeconds,
                    minClipDuration: max(1.0, minClipDuration)
                )
                continuation.resume(returning: clips)
            }
        }
    }

    private static func parseBlackIntervals(from text: String) -> [(start: Double, end: Double)] {
        guard let regex = try? NSRegularExpression(
            pattern: #"black_start:([0-9]+(?:\.[0-9]+)?)\s+black_end:([0-9]+(?:\.[0-9]+)?)"#
        ) else { return [] }

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var results: [(Double, Double)] = []
        for m in matches where m.numberOfRanges >= 3 {
            if let s = Double(nsText.substring(with: m.range(at: 1))),
               let e = Double(nsText.substring(with: m.range(at: 2))),
               e > s {
                results.append((s, e))
            }
        }
        return results.sorted { $0.0 < $1.0 }
    }

    private static func parseSilenceIntervals(from text: String, fallbackEnd: Double) -> [(start: Double, end: Double)] {
        guard let startRegex = try? NSRegularExpression(pattern: #"silence_start:\s*([0-9]+(?:\.[0-9]+)?)"#),
              let endRegex = try? NSRegularExpression(pattern: #"silence_end:\s*([0-9]+(?:\.[0-9]+)?)"#) else {
            return []
        }

        var results: [(Double, Double)] = []
        var openStart: Double? = nil

        for line in text.split(separator: "\n") {
            let str = String(line)
            let ns = str as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            if let m = startRegex.firstMatch(in: str, range: fullRange), m.numberOfRanges >= 2,
               let s = Double(ns.substring(with: m.range(at: 1))) {
                openStart = s
            }
            if let m = endRegex.firstMatch(in: str, range: fullRange), m.numberOfRanges >= 2,
               let e = Double(ns.substring(with: m.range(at: 1))) {
                if let s = openStart, e > s {
                    results.append((s, e))
                }
                openStart = nil
            }
        }
        if let s = openStart, fallbackEnd > s {
            results.append((s, fallbackEnd))
        }
        return results
    }

    private static func buildClipsFromBlackGaps(
        gaps: [(start: Double, end: Double)],
        totalDuration: Double,
        minClipDuration: Double
    ) -> [ClipRange] {
        guard !gaps.isEmpty, totalDuration > minClipDuration else { return [] }

        // Merge any overlapping or nearly touching black gaps (< 0.5s apart)
        var merged: [(start: Double, end: Double)] = []
        for gap in gaps {
            if let last = merged.last, gap.start <= last.end + 0.5 {
                merged[merged.count - 1].end = max(last.end, gap.end)
            } else {
                merged.append(gap)
            }
        }

        var clips: [ClipRange] = []
        var cursor = 0.0
        for gap in merged {
            let segStart = max(0, cursor)
            let segEnd = min(totalDuration, gap.start)
            if segEnd - segStart >= minClipDuration {
                clips.append(ClipRange(startSeconds: segStart, endSeconds: segEnd, colorIndex: clips.count))
            }
            cursor = max(cursor, gap.end)
        }

        if totalDuration - cursor >= minClipDuration {
            clips.append(ClipRange(startSeconds: cursor, endSeconds: totalDuration, colorIndex: clips.count))
        }

        return clips
    }
}
