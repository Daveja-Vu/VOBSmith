import Foundation
import CVOBSmithBridge

enum DVDScannerError: LocalizedError {
    case handBrakeNotFound
    case scanFailed(String)
    case noTitlesFound
    case invalidJSON

    var errorDescription: String? {
        switch self {
        case .handBrakeNotFound:
            return "HandBrakeCLI was not found. Install it via Homebrew (`brew install handbrake`) or set its path in Settings."
        case .scanFailed(let detail):
            return "DVD scan failed: \(detail)"
        case .noTitlesFound:
            return "No playable titles were found in this folder. Make sure it is a valid VIDEO_TS folder."
        case .invalidJSON:
            return "Could not parse HandBrakeCLI scan output."
        }
    }
}

struct DVDScanner {
    /// Runs `HandBrakeCLI -i <dvdDevicePath> -t 0 --scan --json` and parses all titles.
    static func scan(dvdDevicePath: String) async throws -> [DVDTitle] {
        guard let hbPath = BinaryLocator.findHandBrakeCLI() else {
            throw DVDScannerError.handBrakeNotFound
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: hbPath)
                process.arguments = [
                    "--no-dvdnav",
                    "-i", dvdDevicePath,
                    "-t", "0",
                    "--scan",
                    "--json",
                    "--min-duration", "1"
                ]

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                var stdoutData = Data()
                var stderrData = Data()
                let group = DispatchGroup()

                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: DVDScannerError.scanFailed(error.localizedDescription))
                    return
                }

                process.waitUntilExit()
                group.wait()

                let stdoutText = String(data: stdoutData, encoding: .utf8) ?? ""
                let stderrText = String(data: stderrData, encoding: .utf8) ?? ""

                do {
                    var titles = try parseTitleSetJSON(from: stdoutText)
                    if titles.isEmpty {
                        // Some HandBrake versions return non-zero on empty scan
                        let msg = stderrText.split(separator: "\n").suffix(4).joined(separator: "\n")
                        continuation.resume(throwing: msg.isEmpty ? DVDScannerError.noTitlesFound : DVDScannerError.scanFailed(msg))
                    } else {
                        annotateLayoutAndDuplicates(&titles, dvdDevicePath: dvdDevicePath)
                        continuation.resume(returning: titles)
                    }
                } catch {
                    if process.terminationStatus != 0 {
                        let msg = stderrText.split(separator: "\n").suffix(4).joined(separator: "\n")
                        continuation.resume(throwing: DVDScannerError.scanFailed(msg.isEmpty ? "Exit code \(process.terminationStatus)" : msg))
                    } else {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    /// Parses the `JSON Title Set: { ... }` block emitted by `HandBrakeCLI --scan --json`.
    static func parseTitleSetJSON(from output: String) throws -> [DVDTitle] {
        let marker = "JSON Title Set:"
        guard let markerRange = output.range(of: marker) else {
            throw DVDScannerError.noTitlesFound
        }

        let afterMarker = output[markerRange.upperBound...]
        guard let jsonStart = afterMarker.firstIndex(of: "{") else {
            throw DVDScannerError.invalidJSON
        }

        // Balance braces to extract just the JSON Title Set object cleanly.
        var depth = 0
        var inString = false
        var escaped = false
        var jsonEnd: String.Index?

        var idx = jsonStart
        while idx < afterMarker.endIndex {
            let ch = afterMarker[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        jsonEnd = idx
                        break
                    }
                }
            }
            idx = afterMarker.index(after: idx)
        }

        guard let endIdx = jsonEnd else {
            throw DVDScannerError.invalidJSON
        }

        let jsonSubstring = String(afterMarker[jsonStart...endIdx])
        guard let data = jsonSubstring.data(using: .utf8) else {
            throw DVDScannerError.invalidJSON
        }

        let decoded = try JSONDecoder().decode(HBTitleSet.self, from: data)
        return decoded.TitleList.map { hbTitle in
            let totalSeconds = hbTitle.Duration.totalSeconds
            var runningStart: Double = 0
            let chapters: [DVDChapter] = (hbTitle.ChapterList ?? []).enumerated().map { idx, ch in
                let chDur = ch.Duration.totalSeconds
                let chapter = DVDChapter(
                    number: idx + 1,
                    name: ch.Name?.isEmpty == false ? ch.Name! : "Chapter \(idx + 1)",
                    durationSeconds: chDur,
                    startTimeSeconds: runningStart
                )
                runningStart += chDur
                return chapter
            }

            let audioTracks: [DVDAudioTrack] = (hbTitle.AudioList ?? []).enumerated().map { idx, a in
                DVDAudioTrack(
                    trackNumber: a.TrackNumber ?? (idx + 1),
                    language: a.Language ?? a.LanguageCode ?? "Unknown",
                    codec: a.CodecName ?? "Audio",
                    channelLayout: a.ChannelLayoutName ?? "",
                    description: a.Description ?? ""
                )
            }

            let subtitleTracks: [DVDSubtitleTrack] = (hbTitle.SubtitleList ?? []).enumerated().map { idx, s in
                DVDSubtitleTrack(
                    trackNumber: s.TrackNumber ?? (idx + 1),
                    language: s.Language ?? s.LanguageCode ?? "Unknown",
                    format: s.Format ?? s.SourceName ?? "VobSub",
                    description: s.SourceName ?? ""
                )
            }

            let fps: Double
            if let fr = hbTitle.FrameRate, fr.Den > 0 {
                fps = Double(fr.Num) / Double(fr.Den)
            } else {
                fps = 29.97
            }

            let interlaceHint: InterlaceStatus = (hbTitle.InterlaceDetected == true) ? .interlaced : .unknown

            return DVDTitle(
                index: hbTitle.Index,
                durationSeconds: totalSeconds,
                width: hbTitle.Geometry?.Width ?? 720,
                height: hbTitle.Geometry?.Height ?? 480,
                parNum: hbTitle.Geometry?.PAR?.Num ?? 1,
                parDen: hbTitle.Geometry?.PAR?.Den ?? 1,
                frameRate: fps,
                chapters: chapters,
                audioTracks: audioTracks,
                subtitleTracks: subtitleTracks,
                isSelected: totalSeconds >= 30.0,
                interlaceStatus: interlaceHint
            )
        }
    }

    /// Populates each title's physical VTS/sector metadata via `libdvdread`, detects exact cell-range
    /// duplicates (auto-unchecking them), and identifies clip subsets of larger canonical titles.
    static func annotateLayoutAndDuplicates(_ titles: inout [DVDTitle], dvdDevicePath: String) {
        let maxTitles = 99
        var entries = Array(repeating: vobsmith_title_layout_t(), count: maxTitles)
        let count: Int32 = dvdDevicePath.withCString { cPath in
            entries.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return -1 }
                return vobsmith_inspect_dvd_layout(cPath, base, Int32(maxTitles))
            }
        }
        guard count > 0 else { return }

        var layoutByIndex: [Int: vobsmith_title_layout_t] = [:]
        for i in 0..<Int(count) {
            let e = entries[i]
            layoutByIndex[Int(e.title_index)] = e
        }

        for i in titles.indices {
            if let e = layoutByIndex[titles[i].index] {
                titles[i].vtsNumber = Int(e.vts_number)
                titles[i].firstSector = e.first_sector
                titles[i].lastSector = e.last_sector
                titles[i].totalSectors = e.total_sectors
            }
        }

        // Pass 1: Detect exact duplicates (same VTS, cell_hash, and total_sectors).
        // Canonical title is the first (lowest title index) in each group.
        struct DupKey: Hashable {
            let vts: Int
            let hash: UInt64
            let sectors: UInt64
        }
        var canonicalByKey: [DupKey: Int] = [:]
        let sortedIndices = titles.indices.sorted { titles[$0].index < titles[$1].index }
        for i in sortedIndices {
            guard let e = layoutByIndex[titles[i].index], e.total_sectors > 0 else { continue }
            let key = DupKey(vts: Int(e.vts_number), hash: e.cell_hash, sectors: e.total_sectors)
            if let canonicalIndex = canonicalByKey[key] {
                titles[i].duplicateOfTitleIndex = canonicalIndex
                titles[i].isSelected = false
            } else {
                canonicalByKey[key] = titles[i].index
            }
        }

        // Pass 2: Detect subsets (strictly smaller non-duplicate titles contained within a larger
        // canonical title in the same VTS). Pick the largest canonical superset (lowest index tie-break).
        for i in titles.indices {
            guard titles[i].duplicateOfTitleIndex == nil, titles[i].totalSectors > 0 else { continue }
            var bestParentIndex: Int?
            var bestParentSectors: UInt64 = 0
            for j in titles.indices where j != i {
                guard titles[j].duplicateOfTitleIndex == nil,
                      titles[j].vtsNumber == titles[i].vtsNumber,
                      titles[j].totalSectors > titles[i].totalSectors,
                      titles[i].firstSector >= titles[j].firstSector,
                      titles[i].lastSector <= titles[j].lastSector else {
                    continue
                }
                if titles[j].totalSectors > bestParentSectors ||
                    (titles[j].totalSectors == bestParentSectors && (bestParentIndex == nil || titles[j].index < bestParentIndex!)) {
                    bestParentSectors = titles[j].totalSectors
                    bestParentIndex = titles[j].index
                }
            }
            titles[i].subsetOfTitleIndex = bestParentIndex
            if bestParentIndex != nil {
                titles[i].isSelected = false
            }
        }
    }
}

// MARK: - HandBrakeCLI JSON Decodable Structs

private struct HBTitleSet: Decodable {
    let MainFeature: Int?
    let TitleList: [HBTitle]
}

private struct HBTitle: Decodable {
    let Index: Int
    let Duration: HBDuration
    let Geometry: HBGeometry?
    let FrameRate: HBRational?
    let InterlaceDetected: Bool?
    let ChapterList: [HBChapter]?
    let AudioList: [HBAudio]?
    let SubtitleList: [HBSubtitle]?
}

private struct HBDuration: Decodable {
    let Hours: Int?
    let Minutes: Int?
    let Seconds: Int?
    let Ticks: Int64?

    var totalSeconds: Double {
        if let ticks = Ticks, ticks > 0 {
            return Double(ticks) / 90_000.0
        }
        return Double((Hours ?? 0) * 3600 + (Minutes ?? 0) * 60 + (Seconds ?? 0))
    }
}

private struct HBGeometry: Decodable {
    let Width: Int?
    let Height: Int?
    let PAR: HBRational?
}

private struct HBRational: Decodable {
    let Num: Int
    let Den: Int
}

private struct HBChapter: Decodable {
    let Duration: HBDuration
    let Name: String?
}

private struct HBAudio: Decodable {
    let TrackNumber: Int?
    let Language: String?
    let LanguageCode: String?
    let CodecName: String?
    let ChannelLayoutName: String?
    let Description: String?
}

private struct HBSubtitle: Decodable {
    let TrackNumber: Int?
    let Language: String?
    let LanguageCode: String?
    let Format: String?
    let SourceName: String?
}
