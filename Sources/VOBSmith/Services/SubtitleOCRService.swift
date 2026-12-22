import Foundation
import CoreGraphics
import Vision
import CVOBSmithBridge

struct GeneratedSRTTrack: Sendable {
    let trackNumber: Int
    let fileURL: URL
    let iso639_2Language: String
    let cueCount: Int
}

struct SubtitleOCRService {
    private struct RawCue {
        let start: Double
        let end: Double
        let width: Int
        let height: Int
        let pixels: Data
    }

    private final class RawCueCollector {
        var cues: [RawCue] = []
    }

    /// Extracts VobSub bitmaps for each subtitle track in `tracks`, runs native macOS Apple Vision
    /// OCR (`VNRecognizeTextRequest`) in parallel across cues, and writes UTF-8 `.srt` files into `tempDirectory`.
    static func generateSRTFiles(
        dvdDevicePath: String,
        titleIndex: Int,
        tracks: [DVDSubtitleTrack],
        tempDirectory: URL,
        onProgress: @escaping @Sendable (String) -> Void
    ) async -> [GeneratedSRTTrack] {
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var results: [GeneratedSRTTrack] = []
                let total = tracks.count

                for (idx, track) in tracks.enumerated() {
                    let langInfo = mapLanguage(track.language)
                    onProgress("Extracting subtitles \(idx + 1)/\(total) (\(langInfo.displayLabel))…")

                    let collector = RawCueCollector()
                    let unmanaged = Unmanaged.passUnretained(collector).toOpaque()

                    let emitted: Int32 = dvdDevicePath.withCString { cPath in
                        vobsmith_extract_vobsub_cues(
                            cPath,
                            Int32(titleIndex),
                            Int32(track.trackNumber),
                            { userData, startSec, endSec, width, height, pixels in
                                guard let userData, let pixels, width > 0, height > 0 else { return }
                                let box = Unmanaged<RawCueCollector>.fromOpaque(userData).takeUnretainedValue()
                                let byteCount = Int(width) * Int(height)
                                box.cues.append(RawCue(
                                    start: startSec,
                                    end: endSec,
                                    width: Int(width),
                                    height: Int(height),
                                    pixels: Data(bytes: pixels, count: byteCount)
                                ))
                            },
                            unmanaged
                        )
                    }

                    guard emitted > 0, !collector.cues.isEmpty else { continue }

                    let rawCues = collector.cues
                    let cueTotal = rawCues.count
                    onProgress("OCR track \(idx + 1)/\(total) (\(langInfo.displayLabel), \(cueTotal) cues)…")

                    let lock = NSLock()
                    var recognized = Array<(start: Double, end: Double, text: String)?>(repeating: nil, count: cueTotal)
                    var completed = 0

                    DispatchQueue.concurrentPerform(iterations: cueTotal) { i in
                        let raw = rawCues[i]
                        let text: String? = raw.pixels.withUnsafeBytes { buf in
                            guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                            return SubtitleOCRService.recognizeText(
                                grayPixels: base,
                                width: raw.width,
                                height: raw.height,
                                languages: langInfo.bcp47
                            )
                        }
                        lock.lock()
                        if let text, !text.isEmpty {
                            recognized[i] = (start: raw.start, end: raw.end, text: text)
                        }
                        completed += 1
                        let doneNow = completed
                        lock.unlock()

                        if doneNow % 15 == 0 || doneNow == cueTotal {
                            onProgress("OCR track \(idx + 1)/\(total) (\(langInfo.displayLabel)): \(doneNow)/\(cueTotal)…")
                        }
                    }

                    let finalCues = recognized.compactMap { $0 }
                    guard !finalCues.isEmpty else { continue }

                    let srtContent = buildSRT(from: finalCues)
                    let fileURL = tempDirectory.appendingPathComponent("track_\(track.trackNumber)_\(langInfo.iso639_2).srt")
                    do {
                        try srtContent.write(to: fileURL, atomically: true, encoding: .utf8)
                        results.append(GeneratedSRTTrack(
                            trackNumber: track.trackNumber,
                            fileURL: fileURL,
                            iso639_2Language: langInfo.iso639_2,
                            cueCount: finalCues.count
                        ))
                    } catch {
                        continue
                    }
                }

                continuation.resume(returning: results)
            }
        }
    }

    private static func recognizeText(
        grayPixels: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        languages: [String]
    ) -> String? {
        // Upscale 2x onto a padded white canvas so Vision has clean margins and crisp glyphs.
        let scale = 2
        let pad = 24
        let outW = width * scale + pad * 2
        let outH = height * scale + pad * 2

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let srcProvider = CGDataProvider(
            data: Data(bytes: grayPixels, count: width * height) as CFData
        ),
        let srcImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: srcProvider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ),
        let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .high
        ctx.draw(srcImage, in: CGRect(x: pad, y: pad, width: width * scale, height: height * scale))

        guard let paddedImage = ctx.makeImage() else { return nil }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if !languages.isEmpty {
            request.recognitionLanguages = languages
        }

        let handler = VNImageRequestHandler(cgImage: paddedImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observations = request.results, !observations.isEmpty else { return nil }

        // Sort observations top-to-bottom (Vision origin is bottom-left, so higher midY = higher line).
        let sorted = observations.sorted { a, b in
            let dy = a.boundingBox.midY - b.boundingBox.midY
            if abs(dy) > 0.08 {
                return a.boundingBox.midY > b.boundingBox.midY
            }
            return a.boundingBox.minX < b.boundingBox.minX
        }

        var lines: [String] = []
        for obs in sorted {
            if let candidate = obs.topCandidates(1).first {
                let cleaned = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    lines.append(cleaned)
                }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func buildSRT(from rawCues: [(start: Double, end: Double, text: String)]) -> String {
        var cues = rawCues.sorted { $0.start < $1.start }
        // Clamp overlapping end times so consecutive cues never collide.
        for i in 0..<(cues.count - 1) {
            let nextStart = cues[i + 1].start
            if cues[i].end > nextStart - 0.04 {
                cues[i].end = max(cues[i].start + 0.15, nextStart - 0.04)
            }
        }

        var out = ""
        for (idx, cue) in cues.enumerated() {
            out += "\(idx + 1)\n"
            out += "\(formatSRTTime(cue.start)) --> \(formatSRTTime(cue.end))\n"
            out += "\(cue.text)\n\n"
        }
        return out
    }

    private static func formatSRTTime(_ seconds: Double) -> String {
        let totalMs = max(0, Int((seconds * 1000.0).rounded()))
        let h = totalMs / 3_600_000
        let m = (totalMs % 3_600_000) / 60_000
        let s = (totalMs % 60_000) / 1000
        let ms = totalMs % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    private static func mapLanguage(_ raw: String) -> (iso639_2: String, bcp47: [String], displayLabel: String) {
        let lower = raw.lowercased()
        if lower.contains("english") || lower == "eng" || lower == "en" {
            return ("eng", ["en-US"], "English")
        } else if lower.contains("fran") || lower.contains("french") || lower == "fra" || lower == "fre" {
            return ("fra", ["fr-FR"], "French")
        } else if lower.contains("deutsch") || lower.contains("german") || lower == "deu" || lower == "ger" {
            return ("deu", ["de-DE"], "German")
        } else if lower.contains("espa") || lower.contains("spanish") || lower == "spa" {
            return ("spa", ["es-ES"], "Spanish")
        } else if lower.contains("portug") || lower == "por" {
            return ("por", ["pt-PT", "pt-BR"], "Portuguese")
        } else if lower.contains("ital") || lower == "ita" {
            return ("ita", ["it-IT"], "Italian")
        } else if lower.contains("日本") || lower.contains("japan") || lower == "jpn" {
            return ("jpn", ["ja-JP"], "Japanese")
        } else if lower.contains("中文") || lower.contains("chin") || lower == "zho" || lower == "chi" {
            return ("zho", ["zh-Hans", "zh-Hant"], "Chinese")
        } else if lower.contains("한국") || lower.contains("korean") || lower == "kor" {
            return ("kor", ["ko-KR"], "Korean")
        }
        return ("und", ["en-US"], "Unknown")
    }
}
