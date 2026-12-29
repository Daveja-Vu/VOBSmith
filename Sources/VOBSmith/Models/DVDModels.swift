import Foundation

/// Sort order for displaying a DVD's title list.
enum TitleSortOrder: String, Codable, Sendable, CaseIterable, Identifiable {
    case titleNumber = "title_number"
    case discOrder = "disc_order"
    case durationDescending = "duration_desc"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .titleNumber: return "Title Number"
        case .discOrder: return "Disc Order (VTS / Sector)"
        case .durationDescending: return "Duration (Longest First)"
        }
    }
}

/// Detected or user-inspected interlacing classification for a DVD title.
enum InterlaceStatus: String, Codable, Sendable, CaseIterable {
    case unknown = "Unknown"
    case analyzing = "Checking…"
    case interlaced = "Interlaced"
    case progressive = "Progressive"
    case mixed = "Mixed / Telecine"

    var recommendedDeinterlace: DeinterlaceMode {
        switch self {
        case .interlaced:
            return .bwdifBob
        case .mixed:
            return .decombBob
        case .progressive:
            return .off
        case .unknown, .analyzing:
            return .bwdifBob
        }
    }
}

struct DVDChapter: Identifiable, Hashable, Codable, Sendable {
    let number: Int
    let name: String
    let durationSeconds: Double
    let startTimeSeconds: Double

    var id: Int { number }

    var formattedDuration: String {
        Self.formatTime(durationSeconds)
    }

    var formattedStart: String {
        Self.formatTime(startTimeSeconds)
    }

    static func formatTime(_ totalSeconds: Double) -> String {
        let secs = max(0, Int(totalSeconds.rounded()))
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

struct DVDAudioTrack: Identifiable, Hashable, Codable, Sendable {
    let trackNumber: Int
    let language: String
    let codec: String
    let channelLayout: String
    let description: String

    var id: Int { trackNumber }

    var displayLabel: String {
        if !description.isEmpty {
            return "Track \(trackNumber): \(description)"
        }
        return "Track \(trackNumber): \(language) (\(codec) \(channelLayout))"
    }
}

struct DVDSubtitleTrack: Identifiable, Hashable, Codable, Sendable {
    let trackNumber: Int
    let language: String
    let format: String
    let description: String

    var id: Int { trackNumber }

    var displayLabel: String {
        if !description.isEmpty {
            return "Sub \(trackNumber): \(description)"
        }
        return "Sub \(trackNumber): \(language) (\(format))"
    }
}

struct ClipRange: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var startSeconds: Double
    var endSeconds: Double
    var customName: String
    var colorIndex: Int

    init(
        id: UUID = UUID(),
        startSeconds: Double,
        endSeconds: Double,
        customName: String = "",
        colorIndex: Int = 0
    ) {
        self.id = id
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.customName = customName
        self.colorIndex = colorIndex
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        startSeconds = try c.decode(Double.self, forKey: .startSeconds)
        endSeconds = try c.decode(Double.self, forKey: .endSeconds)
        customName = try c.decodeIfPresent(String.self, forKey: .customName) ?? ""
        colorIndex = try c.decodeIfPresent(Int.self, forKey: .colorIndex) ?? abs(id.hashValue)
    }

    var durationSeconds: Double {
        max(1, endSeconds - startSeconds)
    }
}

struct DVDTitle: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    /// 1-based DVD title index (matches HandBrakeCLI `-t` and mpv `dvd://<index-1>` or `dvd://<index>`).
    let index: Int
    let durationSeconds: Double
    let width: Int
    let height: Int
    let parNum: Int
    let parDen: Int
    let frameRate: Double
    let chapters: [DVDChapter]
    let audioTracks: [DVDAudioTrack]
    let subtitleTracks: [DVDSubtitleTrack]

    /// Physical disc layout metadata (from libdvdread)
    var vtsNumber: Int
    var firstSector: UInt32
    var lastSector: UInt32
    var totalSectors: UInt64
    /// If non-nil, this title has identical cell sector ranges to an earlier canonical title.
    var duplicateOfTitleIndex: Int?
    /// If non-nil, this title's cells are a strict subset of a larger canonical title in the same VTS.
    var subsetOfTitleIndex: Int?

    /// User selection & per-title overrides
    var isSelected: Bool
    var customOutputName: String
    /// When non-nil, this title comes directly from an MPEG-2 `.mkv` remux file rather than a `VIDEO_TS`/ISO disc.
    var sourceFilePath: String?
    /// Optional default title label (e.g. `.mkv` filename stem) used when `customOutputName` is empty.
    var sourceTitleName: String?
    var interlaceStatus: InterlaceStatus
    /// When `nil`, inherits the DVD's default deinterlace mode.
    var deinterlaceOverride: DeinterlaceMode?
    /// When `nil`, uses the title's first available audio track.
    var selectedAudioTrackNumber: Int?
    /// Optional 1-based chapter range (when `nil`, encodes from Chapter 1 to last chapter).
    var startChapter: Int?
    var endChapter: Int?
    /// When true (and title has >1 chapters), queues one output file per chapter in the selected range.
    var splitByChapter: Bool
    /// Optional custom In/Out clip timestamps in seconds (active draft range).
    var clipStartSeconds: Double?
    var clipEndSeconds: Double?
    /// Saved multi-clip ranges marked on this title.
    var savedClips: [ClipRange]
    /// When true and 2+ clips are marked on this title, combines all clips into a single file with chapters.
    var combineClipsIntoSingleFile: Bool

    init(
        id: UUID = UUID(),
        index: Int,
        durationSeconds: Double,
        width: Int,
        height: Int,
        parNum: Int = 1,
        parDen: Int = 1,
        frameRate: Double = 29.97,
        chapters: [DVDChapter] = [],
        audioTracks: [DVDAudioTrack] = [],
        subtitleTracks: [DVDSubtitleTrack] = [],
        vtsNumber: Int = 0,
        firstSector: UInt32 = 0,
        lastSector: UInt32 = 0,
        totalSectors: UInt64 = 0,
        duplicateOfTitleIndex: Int? = nil,
        subsetOfTitleIndex: Int? = nil,
        isSelected: Bool = true,
        customOutputName: String = "",
        sourceFilePath: String? = nil,
        sourceTitleName: String? = nil,
        interlaceStatus: InterlaceStatus = .unknown,
        deinterlaceOverride: DeinterlaceMode? = nil,
        selectedAudioTrackNumber: Int? = nil,
        startChapter: Int? = nil,
        endChapter: Int? = nil,
        splitByChapter: Bool = false,
        clipStartSeconds: Double? = nil,
        clipEndSeconds: Double? = nil,
        savedClips: [ClipRange] = [],
        combineClipsIntoSingleFile: Bool = false
    ) {
        self.id = id
        self.index = index
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.parNum = parNum
        self.parDen = parDen
        self.frameRate = frameRate
        self.chapters = chapters
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.vtsNumber = vtsNumber
        self.firstSector = firstSector
        self.lastSector = lastSector
        self.totalSectors = totalSectors
        self.duplicateOfTitleIndex = duplicateOfTitleIndex
        self.subsetOfTitleIndex = subsetOfTitleIndex
        self.isSelected = isSelected
        self.customOutputName = customOutputName
        self.sourceFilePath = sourceFilePath
        self.sourceTitleName = sourceTitleName
        self.interlaceStatus = interlaceStatus
        self.deinterlaceOverride = deinterlaceOverride
        self.selectedAudioTrackNumber = selectedAudioTrackNumber
        self.startChapter = startChapter
        self.endChapter = endChapter
        self.splitByChapter = splitByChapter
        self.clipStartSeconds = clipStartSeconds
        self.clipEndSeconds = clipEndSeconds
        self.savedClips = savedClips
        self.combineClipsIntoSingleFile = combineClipsIntoSingleFile
    }

    var hasCustomClipRange: Bool {
        clipStartSeconds != nil || clipEndSeconds != nil
    }

    var hasAnyClips: Bool {
        !savedClips.isEmpty || hasCustomClipRange
    }

    var allClipsForQueue: [ClipRange] {
        var result = savedClips
        if hasCustomClipRange {
            result.append(ClipRange(startSeconds: effectiveClipStart, endSeconds: effectiveClipEnd))
        }
        return result
    }

    var effectiveClipStart: Double {
        max(0, min(clipStartSeconds ?? 0, durationSeconds))
    }

    var effectiveClipEnd: Double {
        let start = effectiveClipStart
        let rawEnd = clipEndSeconds ?? durationSeconds
        return max(start, min(rawEnd, durationSeconds))
    }

    var effectiveClipDuration: Double {
        max(1, effectiveClipEnd - effectiveClipStart)
    }

    var effectiveAudioTrackNumber: Int? {
        if let chosen = selectedAudioTrackNumber, audioTracks.contains(where: { $0.trackNumber == chosen }) {
            return chosen
        }
        return audioTracks.first?.trackNumber
    }

    var formattedDuration: String {
        DVDChapter.formatTime(durationSeconds)
    }

    var aspectRatioLabel: String {
        guard height > 0, parDen > 0 else { return "\(width)×\(height)" }
        let displayWidth = Double(width) * Double(parNum) / Double(parDen)
        let ratio = displayWidth / Double(height)
        if abs(ratio - (16.0 / 9.0)) < 0.12 {
            return "16:9"
        } else if abs(ratio - (4.0 / 3.0)) < 0.12 {
            return "4:3"
        }
        return String(format: "%.2f:1", ratio)
    }

    var resolutionSummary: String {
        "\(width)×\(height) (\(aspectRatioLabel)) • \(String(format: "%.2f", frameRate)) fps"
    }

    /// Chapters with sub-1.5s dummy/layer-break spacer cells filtered out (falls back to all chapters if none qualify).
    var displayChapters: [DVDChapter] {
        let meaningful = chapters.filter { $0.durationSeconds >= 1.5 }
        return meaningful.isEmpty ? chapters : meaningful
    }

    /// Returns the 0-based index into `displayChapters` matching `time` seconds.
    func currentDisplayChapterIndex(at time: Double) -> Int? {
        let list = displayChapters
        guard !list.isEmpty else { return nil }
        var matched = 0
        for (idx, ch) in list.enumerated() {
            if time + 0.35 >= ch.startTimeSeconds {
                matched = idx
            } else {
                break
            }
        }
        return matched
    }

    func effectiveOutputBaseName(dvdName: String) -> String {
        let trimmed = customOutputName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return Self.sanitizeFilename(trimmed)
        }
        if let sourceTitleName, !sourceTitleName.isEmpty {
            return Self.sanitizeFilename(sourceTitleName)
        }
        return Self.sanitizeFilename(String(format: "%@ - Title %02d", dvdName, index))
    }

    static func sanitizeFilename(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw.components(separatedBy: forbidden).joined(separator: "-")
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct DVDSource: Identifiable, Hashable, Codable, Sendable {
    static let supportedImageExtensions: Set<String> = ["iso", "img"]
    static let supportedMKVExtensions: Set<String> = ["mkv"]

    let id: UUID
    /// Path to a `VIDEO_TS` folder, its parent folder, an `.iso` / `.img` disc image, or an MPEG-2 `.mkv` file/folder.
    let folderURL: URL
    /// Display name derived from the DVD folder, disc image, or MKV filename.
    var displayName: String
    /// Optional custom subfolder name inside the output directory; defaults to `displayName` when empty.
    var customSubfolderName: String = ""
    /// Non-empty when this source is a single MPEG-2 `.mkv` file or a folder of MPEG-2 `.mkv` files.
    var mkvFileURLs: [URL] = []
    var titles: [DVDTitle]
    var settings: EncodeSettings
    var isScanning: Bool
    var scanError: String?

    init(
        id: UUID = UUID(),
        folderURL: URL,
        displayName: String? = nil,
        customSubfolderName: String = "",
        mkvFileURLs: [URL] = [],
        titles: [DVDTitle] = [],
        settings: EncodeSettings = EncodeSettings(),
        isScanning: Bool = false,
        scanError: String? = nil
    ) {
        self.id = id
        self.folderURL = folderURL
        if let displayName {
            self.displayName = displayName
        } else {
            let ext = folderURL.pathExtension.lowercased()
            if Self.supportedImageExtensions.contains(ext) || Self.supportedMKVExtensions.contains(ext) {
                self.displayName = folderURL.deletingPathExtension().lastPathComponent
            } else if folderURL.lastPathComponent.uppercased() == "VIDEO_TS" {
                self.displayName = folderURL.deletingLastPathComponent().lastPathComponent
            } else {
                self.displayName = folderURL.lastPathComponent
            }
        }
        self.customSubfolderName = customSubfolderName
        self.mkvFileURLs = mkvFileURLs
        self.titles = titles
        self.settings = settings
        self.isScanning = isScanning
        self.scanError = scanError
    }

    var isMKVSource: Bool {
        !mkvFileURLs.isEmpty || Self.supportedMKVExtensions.contains(folderURL.pathExtension.lowercased())
    }

    var effectiveSubfolderName: String {
        let trimmed = customSubfolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return DVDTitle.sanitizeFilename(trimmed.isEmpty ? displayName : trimmed)
    }

    var isDiscImage: Bool {
        Self.supportedImageExtensions.contains(folderURL.pathExtension.lowercased())
    }

    /// Validates that `url` points to either a supported disc image (`.iso`/`.img`)
    /// or a DVD folder containing a `VIDEO_TS` structure (`.IFO`/`.VOB` files).
    /// Returns `nil` if valid, or a user-facing error description if invalid.
    static func validationError(for url: URL) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return "The selected item could not be found."
        }

        if !isDir.boolValue {
            let ext = url.pathExtension.lowercased()
            if supportedImageExtensions.contains(ext) {
                return nil
            }
            let extLabel = ext.isEmpty ? "unknown" : ".\(ext)"
            return "Unsupported file type (\(extLabel)). VOBSmith only opens DVD folders (VIDEO_TS) and .iso / .img disc images."
        }

        guard let entries = try? fm.contentsOfDirectory(atPath: url.path) else {
            return "Could not read the contents of this folder."
        }

        if let videoTSName = entries.first(where: { $0.uppercased() == "VIDEO_TS" }) {
            let videoTSURL = url.appendingPathComponent(videoTSName)
            var subIsDir: ObjCBool = false
            if fm.fileExists(atPath: videoTSURL.path, isDirectory: &subIsDir),
               subIsDir.boolValue,
               directoryContainsDVDStructure(videoTSURL) {
                return nil
            }
            return "Found a VIDEO_TS folder, but it does not contain valid DVD .IFO/.VOB files."
        }

        if directoryContainsDVDStructure(url) {
            return nil
        }

        return "This folder does not contain a VIDEO_TS folder or DVD .IFO/.VOB files. VOBSmith only opens DVD folders and .iso / .img disc images."
    }

    private static func directoryContainsDVDStructure(_ dirURL: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirURL.path) else {
            return false
        }
        let upper = entries.map { $0.uppercased() }
        let hasVideoTSIFO = upper.contains("VIDEO_TS.IFO")
        let hasVTSIFO = upper.contains(where: { $0.hasPrefix("VTS_") && $0.hasSuffix(".IFO") })
        let hasVOB = upper.contains(where: { $0.hasSuffix(".VOB") })
        return hasVideoTSIFO || (hasVTSIFO && hasVOB)
    }

    /// Returns the actual path to pass to HandBrakeCLI / mpv / libdvdread.
    var dvdDevicePath: String {
        if isDiscImage {
            return folderURL.path
        }
        let videoTS = folderURL.appendingPathComponent("VIDEO_TS")
        if FileManager.default.fileExists(atPath: videoTS.path) {
            return folderURL.path
        }
        if folderURL.lastPathComponent.uppercased() == "VIDEO_TS" {
            return folderURL.deletingLastPathComponent().path
        }
        return folderURL.path
    }
}
