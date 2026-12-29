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

// MARK: - MPEG-2 MKV Remux Discovery & Scanning

enum SourceDiscoveryResult: Sendable {
    case dvd
    case mkvFiles([URL], skippedNonMPEG2Count: Int)
    case invalid(String)
}

extension DVDScanner {
    /// Classifies a dropped/picked URL as a DVD (`VIDEO_TS`/`.iso`/`.img`),
    /// a single MPEG-2 `.mkv` remux, a folder of MPEG-2 `.mkv` remuxes, or invalid.
    static func discoverSource(at url: URL) async -> SourceDiscoveryResult {
        // Fast path: valid VIDEO_TS folder or .iso/.img disc image
        if DVDSource.validationError(for: url) == nil {
            return .dvd
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return .invalid("The selected item could not be found.")
        }

        if !isDir.boolValue {
            let ext = url.pathExtension.lowercased()
            guard DVDSource.supportedMKVExtensions.contains(ext) else {
                let extLabel = ext.isEmpty ? "unknown" : ".\(ext)"
                return .invalid("Unsupported file type (\(extLabel)). VOBSmith only opens DVD folders (VIDEO_TS), .iso / .img disc images, and MPEG-2 DVD remux .mkv files.")
            }

            guard let ffprobe = BinaryLocator.findFFprobe() else {
                return .invalid("ffprobe (from ffmpeg) is required to inspect .mkv files. Install it via Homebrew (brew install ffmpeg).")
            }

            return await Task.detached(priority: .userInitiated) {
                guard let codec = probePrimaryVideoCodec(ffprobePath: ffprobe, filePath: url.path) else {
                    return .invalid("Could not read a video stream from this .mkv file.")
                }
                if codec.lowercased() == "mpeg2video" {
                    return .mkvFiles([url], skippedNonMPEG2Count: 0)
                }
                return .invalid("Uses \(codec.uppercased()) video and appears to be already re-encoded. VOBSmith only opens DVD folders (VIDEO_TS), .iso / .img disc images, and MPEG-2 DVD remux .mkv files.")
            }.value
        }

        // Directory without VIDEO_TS: check if it contains MPEG-2 .mkv remuxes
        guard let entries = try? fm.contentsOfDirectory(atPath: url.path) else {
            return .invalid("Could not read the contents of this folder.")
        }

        let mkvURLs = entries
            .filter { $0.lowercased().hasSuffix(".mkv") && !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { url.appendingPathComponent($0) }

        guard !mkvURLs.isEmpty else {
            return .invalid("This folder does not contain a VIDEO_TS folder, DVD .IFO/.VOB files, or MPEG-2 .mkv remuxes.")
        }

        guard let ffprobe = BinaryLocator.findFFprobe() else {
            return .invalid("ffprobe (from ffmpeg) is required to inspect .mkv files. Install it via Homebrew (brew install ffmpeg).")
        }

        return await Task.detached(priority: .userInitiated) {
            var valid: [URL] = []
            var skipped = 0
            for fileURL in mkvURLs {
                if let codec = probePrimaryVideoCodec(ffprobePath: ffprobe, filePath: fileURL.path),
                   codec.lowercased() == "mpeg2video" {
                    valid.append(fileURL)
                } else {
                    skipped += 1
                }
            }
            if valid.isEmpty {
                return .invalid("Found \(mkvURLs.count) .mkv file\(mkvURLs.count == 1 ? "" : "s"), but none contain MPEG-2 DVD video (they appear to be already re-encoded).")
            }
            return .mkvFiles(valid, skippedNonMPEG2Count: skipped)
        }.value
    }

    static func scanMKVFiles(_ urls: [URL]) async throws -> [DVDTitle] {
        guard let ffprobe = BinaryLocator.findFFprobe() else {
            throw DVDScannerError.scanFailed("ffprobe not found. Install ffmpeg via Homebrew (brew install ffmpeg).")
        }

        return try await Task.detached(priority: .userInitiated) {
            var titles: [DVDTitle] = []
            for (idx, url) in urls.enumerated() {
                if let title = probeMKVTitle(ffprobePath: ffprobe, url: url, index: idx + 1) {
                    titles.append(title)
                }
            }
            if titles.isEmpty {
                throw DVDScannerError.noTitlesFound
            }
            return titles
        }.value
    }

    private static func probePrimaryVideoCodec(ffprobePath: String, filePath: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffprobePath)
        proc.arguments = [
            "-v", "error",
            "-select_streams", "v:0",
            "-show_entries", "stream=codec_name",
            "-of", "default=noprint_wrappers=1:nokey=1",
            filePath
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? nil : raw
    }

    private static func probeMKVTitle(ffprobePath: String, url: URL, index: Int) -> DVDTitle? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffprobePath)
        proc.arguments = [
            "-v", "quiet",
            "-print_format", "json",
            "-show_format",
            "-show_streams",
            "-show_chapters",
            url.path
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let root = try? JSONDecoder().decode(FFProbeRoot.self, from: data) else {
            return nil
        }

        let streams = root.streams ?? []
        guard let video = streams.first(where: { $0.codec_type == "video" }) else {
            return nil
        }

        let duration = Double(root.format?.duration ?? "") ?? Double(video.duration ?? "") ?? 0
        let width = video.width ?? 720
        let height = video.height ?? 480

        var parNum = 1
        var parDen = 1
        if let sar = video.sample_aspect_ratio {
            let parts = sar.split(separator: ":")
            if parts.count == 2, let n = Int(parts[0]), let d = Int(parts[1]), n > 0, d > 0 {
                parNum = n
                parDen = d
            }
        }

        let fps = parseRationalFPS(video.r_frame_rate ?? video.avg_frame_rate) ?? 29.97

        var chapters: [DVDChapter] = []
        if let rawChapters = root.chapters, !rawChapters.isEmpty {
            for (cIdx, ch) in rawChapters.enumerated() {
                let start = Double(ch.start_time ?? "") ?? 0
                let end = Double(ch.end_time ?? "") ?? start
                let chDur = max(0, end - start)
                let name = ch.tags?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                chapters.append(DVDChapter(
                    number: cIdx + 1,
                    name: (name?.isEmpty == false ? name! : "Chapter \(cIdx + 1)"),
                    durationSeconds: chDur,
                    startTimeSeconds: start
                ))
            }
        }

        var audioTracks: [DVDAudioTrack] = []
        var audioNum = 0
        for s in streams where s.codec_type == "audio" {
            audioNum += 1
            let lang = s.tags?.language ?? "und"
            let codec = s.codec_name ?? "audio"
            let layout = s.channel_layout ?? "\(s.channels ?? 2)ch"
            let titleTag = s.tags?.title ?? ""
            let desc = titleTag.isEmpty ? "\(lang.uppercased()) (\(codec.uppercased()) \(layout))" : "\(titleTag) (\(codec.uppercased()))"
            audioTracks.append(DVDAudioTrack(
                trackNumber: audioNum,
                language: lang,
                codec: codec,
                channelLayout: layout,
                description: desc
            ))
        }

        var subtitleTracks: [DVDSubtitleTrack] = []
        var subNum = 0
        for s in streams where s.codec_type == "subtitle" {
            subNum += 1
            let lang = s.tags?.language ?? "und"
            let codec = s.codec_name ?? "subtitle"
            let titleTag = s.tags?.title ?? ""
            let desc = titleTag.isEmpty ? "\(lang.uppercased()) (\(codec))" : "\(titleTag) (\(lang.uppercased()))"
            subtitleTracks.append(DVDSubtitleTrack(
                trackNumber: subNum,
                language: lang,
                format: codec,
                description: desc
            ))
        }

        let stem = url.deletingPathExtension().lastPathComponent
        return DVDTitle(
            index: index,
            durationSeconds: max(1, duration),
            width: width,
            height: height,
            parNum: parNum,
            parDen: parDen,
            frameRate: fps,
            chapters: chapters,
            audioTracks: audioTracks,
            subtitleTracks: subtitleTracks,
            isSelected: true,
            sourceFilePath: url.path,
            sourceTitleName: stem
        )
    }

    private static func parseRationalFPS(_ raw: String?) -> Double? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "/")
        if parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]), d > 0 {
            let v = n / d
            return (v > 1 && v < 240) ? v : nil
        }
        return Double(raw)
    }
}

private struct FFProbeRoot: Decodable {
    let format: FFProbeFormat?
    let streams: [FFProbeStream]?
    let chapters: [FFProbeChapter]?
}

private struct FFProbeFormat: Decodable {
    let duration: String?
}

private struct FFProbeStream: Decodable {
    let codec_type: String?
    let codec_name: String?
    let width: Int?
    let height: Int?
    let sample_aspect_ratio: String?
    let avg_frame_rate: String?
    let r_frame_rate: String?
    let duration: String?
    let channels: Int?
    let channel_layout: String?
    let tags: FFProbeTags?
}

private struct FFProbeChapter: Decodable {
    let start_time: String?
    let end_time: String?
    let tags: FFProbeTags?
}

private struct FFProbeTags: Decodable {
    let language: String?
    let title: String?
}
