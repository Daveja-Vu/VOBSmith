import Foundation

enum ContainerFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case mkv = "mkv"
    case mp4 = "mp4"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mkv: return "MKV (.mkv)"
        case .mp4: return "MP4 (.mp4)"
        }
    }

    var handBrakeFormat: String {
        switch self {
        case .mkv: return "av_mkv"
        case .mp4: return "av_mp4"
        }
    }

    var fileExtension: String { rawValue }
}

enum VideoCodec: String, Codable, Sendable, CaseIterable, Identifiable {
    case hevc = "hevc"
    case avc = "avc"
    case av1 = "av1"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hevc: return "HEVC (H.265)"
        case .avc: return "AVC (H.264)"
        case .av1: return "AV1"
        }
    }

    var shortLabel: String {
        switch self {
        case .hevc: return "HEVC"
        case .avc: return "AVC"
        case .av1: return "AV1"
        }
    }
}

enum VideoEncoderBackend: String, Codable, Sendable, CaseIterable, Identifiable {
    case hardware = "hardware"
    case software = "software"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hardware: return "Hardware (VideoToolbox)"
        case .software: return "Software (CPU)"
        }
    }

    var shortLabel: String {
        switch self {
        case .hardware: return "VideoToolbox"
        case .software: return "Software"
        }
    }
}

enum SoftwareEncoderPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case veryfast = "veryfast"
    case faster = "faster"
    case fast = "fast"
    case medium = "medium"
    case slow = "slow"
    case slower = "slower"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .veryfast: return "Very Fast"
        case .faster: return "Faster"
        case .fast: return "Fast"
        case .medium: return "Medium"
        case .slow: return "Slow"
        case .slower: return "Slower"
        }
    }

    /// Numeric preset value for HandBrakeCLI's `svt_av1` / `svt_av1_10bit` encoders.
    var svtAV1Preset: String {
        switch self {
        case .veryfast: return "8"
        case .faster: return "7"
        case .fast: return "6"
        case .medium: return "5"
        case .slow: return "4"
        case .slower: return "3"
        }
    }
}

enum DeinterlaceMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case bwdifBob = "bwdif_bob"
    case decombBob = "decomb_bob"
    case off = "off"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bwdifBob: return "BWDIF Bob (2× FPS)"
        case .decombBob: return "Decomb Bob (Selective 2×)"
        case .off: return "Off (Progressive)"
        }
    }

    var shortLabel: String {
        switch self {
        case .bwdifBob: return "Bob 2×"
        case .decombBob: return "Decomb 2×"
        case .off: return "Off"
        }
    }
}

enum AudioCodecMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case aac = "ca_aac"
    case passthrough = "copy"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .aac: return "AAC (CoreAudio)"
        case .passthrough: return "Passthrough (Original)"
        }
    }
}

enum SubtitleMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case none = "none"
    case ocrSRT = "ocr_srt"
    case passthroughAll = "passthrough_all"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "None"
        case .ocrSRT: return "Convert to Text (OCR)"
        case .passthroughAll: return "Pass Through (VobSub)"
        }
    }
}

enum SubtitleLanguageFilter: String, Codable, Sendable, CaseIterable, Identifiable {
    case english = "eng"
    case all = "all"
    case french = "fra"
    case german = "deu"
    case spanish = "spa"
    case portuguese = "por"
    case italian = "ita"
    case japanese = "jpn"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .all: return "All Languages"
        case .french: return "French"
        case .german: return "German"
        case .spanish: return "Spanish"
        case .portuguese: return "Portuguese"
        case .italian: return "Italian"
        case .japanese: return "Japanese"
        }
    }

    func filterTracks(_ tracks: [DVDSubtitleTrack]) -> [DVDSubtitleTrack] {
        guard !tracks.isEmpty else { return [] }
        if self == .all { return tracks }

        let matched = tracks.filter { Self.isoCode(for: $0.language) == self.rawValue }
        if !matched.isEmpty {
            return matched
        }

        // If the disc didn't tag any subtitle languages (all "Unknown"), fall back to Track 1.
        let allUntagged = tracks.allSatisfy { Self.isoCode(for: $0.language) == "und" }
        if allUntagged, let first = tracks.first {
            return [first]
        }
        return []
    }

    static func isoCode(for raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("english") || lower == "eng" || lower == "en" { return "eng" }
        if lower.contains("fran") || lower.contains("french") || lower == "fra" || lower == "fre" { return "fra" }
        if lower.contains("deutsch") || lower.contains("german") || lower == "deu" || lower == "ger" { return "deu" }
        if lower.contains("espa") || lower.contains("spanish") || lower == "spa" { return "spa" }
        if lower.contains("portug") || lower == "por" { return "por" }
        if lower.contains("ital") || lower == "ita" { return "ita" }
        if lower.contains("日本") || lower.contains("japan") || lower == "jpn" { return "jpn" }
        if lower.contains("中文") || lower.contains("chin") || lower == "zho" || lower == "chi" { return "zho" }
        if lower.contains("한국") || lower.contains("korean") || lower == "kor" { return "kor" }
        return "und"
    }
}

enum CropMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto = "auto"
    case none = "none"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto-Crop Black Bars"
        case .none: return "None (Full Frame)"
        }
    }
}

enum OverwritePolicy: String, Codable, Sendable, CaseIterable, Identifiable {
    case ask = "ask"
    case keepBoth = "keep_both"
    case overwrite = "overwrite"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ask: return "Ask Before Overwriting"
        case .keepBoth: return "Keep Both (Auto-Number)"
        case .overwrite: return "Always Overwrite"
        }
    }
}

enum ProcessingMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case encode = "encode"
    case remux = "remux"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .encode: return "Encode"
        case .remux: return "Remux Only (Lossless)"
        }
    }

    var shortLabel: String {
        switch self {
        case .encode: return "Encode"
        case .remux: return "Remux Only"
        }
    }
}

struct EncodeSettings: Hashable, Codable, Sendable {
    var processingMode: ProcessingMode = .encode
    var remuxIncludeSubtitles: Bool = true
    var container: ContainerFormat = .mkv
    var videoCodec: VideoCodec = .hevc
    var encoderBackend: VideoEncoderBackend = .hardware
    var use10Bit: Bool = true
    /// VideoToolbox quality (0–100; higher = better; ~60–68 is high archival quality).
    var videoQuality: Int = 62
    /// Software x264/x265 Constant Quality RF (0–51; lower = better; ~18–22 is high quality).
    var softwareQualityRF: Int = 20
    var softwarePreset: SoftwareEncoderPreset = .medium
    var deinterlaceMode: DeinterlaceMode = .bwdifBob
    var cropMode: CropMode = .auto
    var audioCodec: AudioCodecMode = .aac
    var audioBitrateKbps: Int = 256
    var includeAllAudioTracks: Bool = false
    var subtitleMode: SubtitleMode = .none
    var subtitleLanguage: SubtitleLanguageFilter = .english
    var saveSRTSidecar: Bool = false
    var preserveChapters: Bool = true
    var createDVDSubfolder: Bool = true
    var autoStartQueue: Bool = false
    var clearQueueOnExit: Bool = false
    var overwritePolicy: OverwritePolicy = .ask
    var notifyOnQueueComplete: Bool = true
    var playSoundOnComplete: Bool = true
    var outputDirectoryPath: String = EncodeSettings.defaultOutputDirectory

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        processingMode = try c.decodeIfPresent(ProcessingMode.self, forKey: .processingMode) ?? .encode
        remuxIncludeSubtitles = try c.decodeIfPresent(Bool.self, forKey: .remuxIncludeSubtitles) ?? true
        container = try c.decodeIfPresent(ContainerFormat.self, forKey: .container) ?? .mkv
        videoCodec = try c.decodeIfPresent(VideoCodec.self, forKey: .videoCodec) ?? .hevc
        encoderBackend = try c.decodeIfPresent(VideoEncoderBackend.self, forKey: .encoderBackend) ?? .hardware
        use10Bit = try c.decodeIfPresent(Bool.self, forKey: .use10Bit) ?? true
        videoQuality = try c.decodeIfPresent(Int.self, forKey: .videoQuality) ?? 62
        softwareQualityRF = try c.decodeIfPresent(Int.self, forKey: .softwareQualityRF) ?? 20
        softwarePreset = try c.decodeIfPresent(SoftwareEncoderPreset.self, forKey: .softwarePreset) ?? .medium
        deinterlaceMode = try c.decodeIfPresent(DeinterlaceMode.self, forKey: .deinterlaceMode) ?? .bwdifBob
        cropMode = try c.decodeIfPresent(CropMode.self, forKey: .cropMode) ?? .auto
        audioCodec = try c.decodeIfPresent(AudioCodecMode.self, forKey: .audioCodec) ?? .aac
        audioBitrateKbps = try c.decodeIfPresent(Int.self, forKey: .audioBitrateKbps) ?? 256
        includeAllAudioTracks = try c.decodeIfPresent(Bool.self, forKey: .includeAllAudioTracks) ?? false
        subtitleMode = try c.decodeIfPresent(SubtitleMode.self, forKey: .subtitleMode) ?? .none
        subtitleLanguage = try c.decodeIfPresent(SubtitleLanguageFilter.self, forKey: .subtitleLanguage) ?? .english
        saveSRTSidecar = try c.decodeIfPresent(Bool.self, forKey: .saveSRTSidecar) ?? false
        preserveChapters = try c.decodeIfPresent(Bool.self, forKey: .preserveChapters) ?? true
        createDVDSubfolder = try c.decodeIfPresent(Bool.self, forKey: .createDVDSubfolder) ?? true
        autoStartQueue = try c.decodeIfPresent(Bool.self, forKey: .autoStartQueue) ?? false
        clearQueueOnExit = try c.decodeIfPresent(Bool.self, forKey: .clearQueueOnExit) ?? false
        overwritePolicy = try c.decodeIfPresent(OverwritePolicy.self, forKey: .overwritePolicy) ?? .ask
        notifyOnQueueComplete = try c.decodeIfPresent(Bool.self, forKey: .notifyOnQueueComplete) ?? true
        playSoundOnComplete = try c.decodeIfPresent(Bool.self, forKey: .playSoundOnComplete) ?? true
        outputDirectoryPath = try c.decodeIfPresent(String.self, forKey: .outputDirectoryPath) ?? EncodeSettings.defaultOutputDirectory
    }

    /// Apple VideoToolbox does not support hardware AV1 encoding.
    var supportsHardwareEncoding: Bool {
        videoCodec != .av1
    }

    var effectiveEncoderBackend: VideoEncoderBackend {
        supportsHardwareEncoding ? encoderBackend : .software
    }

    /// VideoToolbox H.264 only supports 8-bit encoding.
    var supports10Bit: Bool {
        !(videoCodec == .avc && effectiveEncoderBackend == .hardware)
    }

    var effective10Bit: Bool {
        use10Bit && supports10Bit
    }

    var effectiveEncoderPreset: String {
        videoCodec == .av1 ? softwarePreset.svtAV1Preset : softwarePreset.rawValue
    }

    var handBrakeVideoEncoder: String {
        switch (videoCodec, effectiveEncoderBackend, effective10Bit) {
        case (.hevc, .hardware, true):  return "vt_h265_10bit"
        case (.hevc, .hardware, false): return "vt_h265"
        case (.hevc, .software, true):  return "x265_10bit"
        case (.hevc, .software, false): return "x265"
        case (.avc, .hardware, _):      return "vt_h264"
        case (.avc, .software, true):   return "x264_10bit"
        case (.avc, .software, false):  return "x264"
        case (.av1, _, true):           return "svt_av1_10bit"
        case (.av1, _, false):          return "svt_av1"
        }
    }

    var effectiveQualityValue: Int {
        switch effectiveEncoderBackend {
        case .hardware: return videoQuality
        case .software: return softwareQualityRF
        }
    }

    var qualityShortLabel: String {
        switch effectiveEncoderBackend {
        case .hardware: return "Q\(videoQuality)"
        case .software: return "RF \(softwareQualityRF)"
        }
    }

    var effectiveContainer: ContainerFormat {
        processingMode == .remux ? .mkv : container
    }

    var encoderSummaryBadge: String {
        if processingMode == .remux {
            return "Lossless MKV • Stream Copy"
        }
        let depth = effective10Bit ? "10-bit" : "8-bit"
        let backend: String
        switch (videoCodec, effectiveEncoderBackend) {
        case (_, .hardware):      backend = "VideoToolbox"
        case (.hevc, .software):  backend = "x265"
        case (.avc, .software):   backend = "x264"
        case (.av1, _):           backend = "SVT-AV1"
        }
        return "\(videoCodec.shortLabel) \(depth) • \(backend)"
    }

    static var defaultOutputDirectory: String {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        return (movies ?? URL(fileURLWithPath: NSHomeDirectory()))
            .appendingPathComponent("VOBSmith")
            .path
    }
}

struct EncodePreset: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var name: String
    var isBuiltIn: Bool
    var settings: EncodeSettings

    init(id: UUID = UUID(), name: String, isBuiltIn: Bool = false, settings: EncodeSettings) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.settings = settings
    }

    /// Applies this preset's encoding parameters while preserving the user's output folder and workflow preferences.
    func applied(preserving base: EncodeSettings) -> EncodeSettings {
        var result = settings
        result.outputDirectoryPath = base.outputDirectoryPath
        result.createDVDSubfolder = base.createDVDSubfolder
        result.autoStartQueue = base.autoStartQueue
        result.clearQueueOnExit = base.clearQueueOnExit
        result.overwritePolicy = base.overwritePolicy
        result.notifyOnQueueComplete = base.notifyOnQueueComplete
        result.playSoundOnComplete = base.playSoundOnComplete
        return result
    }

    static let builtInPresets: [EncodePreset] = {
        var archivalHEVC = EncodeSettings()
        archivalHEVC.videoCodec = .hevc
        archivalHEVC.encoderBackend = .hardware
        archivalHEVC.use10Bit = true
        archivalHEVC.videoQuality = 62
        archivalHEVC.container = .mkv
        archivalHEVC.deinterlaceMode = .bwdifBob
        archivalHEVC.audioCodec = .aac
        archivalHEVC.audioBitrateKbps = 256
        archivalHEVC.cropMode = .auto

        var compactAV1 = EncodeSettings()
        compactAV1.videoCodec = .av1
        compactAV1.encoderBackend = .software
        compactAV1.use10Bit = true
        compactAV1.softwareQualityRF = 24
        compactAV1.softwarePreset = .fast
        compactAV1.container = .mkv
        compactAV1.deinterlaceMode = .bwdifBob
        compactAV1.audioCodec = .aac
        compactAV1.audioBitrateKbps = 192
        compactAV1.cropMode = .auto

        var compatMP4 = EncodeSettings()
        compatMP4.videoCodec = .avc
        compatMP4.encoderBackend = .hardware
        compatMP4.use10Bit = false
        compatMP4.videoQuality = 62
        compatMP4.container = .mp4
        compatMP4.deinterlaceMode = .bwdifBob
        compatMP4.audioCodec = .aac
        compatMP4.audioBitrateKbps = 192
        compatMP4.cropMode = .auto

        var losslessAudio = EncodeSettings()
        losslessAudio.videoCodec = .hevc
        losslessAudio.encoderBackend = .hardware
        losslessAudio.use10Bit = true
        losslessAudio.videoQuality = 65
        losslessAudio.container = .mkv
        losslessAudio.deinterlaceMode = .bwdifBob
        losslessAudio.audioCodec = .passthrough
        losslessAudio.includeAllAudioTracks = true
        losslessAudio.cropMode = .none

        var losslessRemux = EncodeSettings()
        losslessRemux.processingMode = .remux
        losslessRemux.container = .mkv
        losslessRemux.remuxIncludeSubtitles = true
        losslessRemux.preserveChapters = true

        return [
            EncodePreset(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111101")!,
                name: "Archival HEVC 10-bit (Hardware)",
                isBuiltIn: true,
                settings: archivalHEVC
            ),
            EncodePreset(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111102")!,
                name: "Compact AV1 10-bit (SVT-AV1)",
                isBuiltIn: true,
                settings: compactAV1
            ),
            EncodePreset(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111103")!,
                name: "Compatible H.264 MP4 (Hardware)",
                isBuiltIn: true,
                settings: compatMP4
            ),
            EncodePreset(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111104")!,
                name: "Full Frame + Original Audio (MKV)",
                isBuiltIn: true,
                settings: losslessAudio
            ),
            EncodePreset(
                id: UUID(uuidString: "11111111-1111-1111-1111-111111111105")!,
                name: "Lossless Remux (MKV — No Re-Encode)",
                isBuiltIn: true,
                settings: losslessRemux
            )
        ]
    }()
}

enum JobStatus: String, Codable, Sendable {
    case queued = "Queued"
    case encoding = "Encoding"
    case completed = "Completed"
    case failed = "Failed"
    case cancelled = "Cancelled"

    var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }
}

enum MergeChapterMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case perTitle = "per_title"
    case includeInternal = "include_internal"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .perTitle: return "One Chapter per Title"
        case .includeInternal: return "Include Internal Chapters"
        }
    }
}

struct MergeSegment: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    let titleIndex: Int
    let sourceFilePath: String?
    var chapterName: String
    let durationSeconds: Double
    let effectiveDeinterlace: DeinterlaceMode
    let audioTrackNumber: Int?
    let subtitleTracks: [DVDSubtitleTrack]
    let internalChapters: [DVDChapter]
    let aspectRatioLabel: String
    let frameRate: Double

    init(
        id: UUID = UUID(),
        titleIndex: Int,
        sourceFilePath: String? = nil,
        chapterName: String,
        durationSeconds: Double,
        effectiveDeinterlace: DeinterlaceMode,
        audioTrackNumber: Int?,
        subtitleTracks: [DVDSubtitleTrack] = [],
        internalChapters: [DVDChapter] = [],
        aspectRatioLabel: String = "4:3",
        frameRate: Double = 29.97
    ) {
        self.id = id
        self.titleIndex = titleIndex
        self.sourceFilePath = sourceFilePath
        self.chapterName = chapterName
        self.durationSeconds = durationSeconds
        self.effectiveDeinterlace = effectiveDeinterlace
        self.audioTrackNumber = audioTrackNumber
        self.subtitleTracks = subtitleTracks
        self.internalChapters = internalChapters
        self.aspectRatioLabel = aspectRatioLabel
        self.frameRate = frameRate
    }
}

struct MergeConfig: Hashable, Codable, Sendable {
    var segments: [MergeSegment]
    var chapterMode: MergeChapterMode = .perTitle
    var normalizeFrameRate: Bool = false

    /// Target CFR string when normalizing mixed interlaced + progressive titles (59.94 for NTSC, 50 for PAL).
    var normalizedFrameRateString: String {
        let hasPAL = segments.contains { abs($0.frameRate - 25.0) < 0.5 }
        return hasPAL ? "50" : "59.94"
    }
}

struct QueueJob: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    let dvdName: String
    let dvdDevicePath: String
    let sourceFilePath: String?
    let titleIndex: Int
    let titleDurationSeconds: Double
    var outputFilePath: String
    let settings: EncodeSettings
    let effectiveDeinterlace: DeinterlaceMode
    let audioTrackNumber: Int?
    let allAudioTrackNumbers: [Int]
    let subtitleTracks: [DVDSubtitleTrack]
    let startChapter: Int?
    let endChapter: Int?
    let clipStartSeconds: Double?
    let clipEndSeconds: Double?
    let combinedClips: [ClipRange]?
    let chapters: [DVDChapter]
    var allowOverwrite: Bool = false
    var mergeConfig: MergeConfig? = nil

    var status: JobStatus = .queued
    var statusDetail: String? = nil
    var progress: Double = 0.0
    var currentFPS: Double = 0.0
    var etaSeconds: Int = 0
    var errorMessage: String?
    var logTail: String = ""
    var createdAt: Date = Date()
    var startedAt: Date?
    var completedAt: Date?

    init(
        id: UUID,
        dvdName: String,
        dvdDevicePath: String,
        sourceFilePath: String? = nil,
        titleIndex: Int,
        titleDurationSeconds: Double,
        outputFilePath: String,
        settings: EncodeSettings,
        effectiveDeinterlace: DeinterlaceMode,
        audioTrackNumber: Int?,
        allAudioTrackNumbers: [Int] = [],
        subtitleTracks: [DVDSubtitleTrack] = [],
        startChapter: Int? = nil,
        endChapter: Int? = nil,
        clipStartSeconds: Double? = nil,
        clipEndSeconds: Double? = nil,
        combinedClips: [ClipRange]? = nil,
        chapters: [DVDChapter] = [],
        allowOverwrite: Bool = false,
        mergeConfig: MergeConfig? = nil
    ) {
        self.id = id
        self.dvdName = dvdName
        self.dvdDevicePath = dvdDevicePath
        self.sourceFilePath = sourceFilePath
        self.titleIndex = titleIndex
        self.titleDurationSeconds = titleDurationSeconds
        self.outputFilePath = outputFilePath
        self.settings = settings
        self.effectiveDeinterlace = effectiveDeinterlace
        self.audioTrackNumber = audioTrackNumber
        self.allAudioTrackNumbers = allAudioTrackNumbers
        self.subtitleTracks = subtitleTracks
        self.startChapter = startChapter
        self.endChapter = endChapter
        self.clipStartSeconds = clipStartSeconds
        self.clipEndSeconds = clipEndSeconds
        self.combinedClips = combinedClips
        self.chapters = chapters
        self.allowOverwrite = allowOverwrite
        self.mergeConfig = mergeConfig
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        dvdName = try c.decode(String.self, forKey: .dvdName)
        dvdDevicePath = try c.decode(String.self, forKey: .dvdDevicePath)
        sourceFilePath = try c.decodeIfPresent(String.self, forKey: .sourceFilePath)
        titleIndex = try c.decode(Int.self, forKey: .titleIndex)
        titleDurationSeconds = try c.decode(Double.self, forKey: .titleDurationSeconds)
        outputFilePath = try c.decode(String.self, forKey: .outputFilePath)
        settings = try c.decode(EncodeSettings.self, forKey: .settings)
        effectiveDeinterlace = try c.decode(DeinterlaceMode.self, forKey: .effectiveDeinterlace)
        audioTrackNumber = try c.decodeIfPresent(Int.self, forKey: .audioTrackNumber)
        allAudioTrackNumbers = try c.decodeIfPresent([Int].self, forKey: .allAudioTrackNumbers) ?? []
        subtitleTracks = try c.decodeIfPresent([DVDSubtitleTrack].self, forKey: .subtitleTracks) ?? []
        startChapter = try c.decodeIfPresent(Int.self, forKey: .startChapter)
        endChapter = try c.decodeIfPresent(Int.self, forKey: .endChapter)
        clipStartSeconds = try c.decodeIfPresent(Double.self, forKey: .clipStartSeconds)
        clipEndSeconds = try c.decodeIfPresent(Double.self, forKey: .clipEndSeconds)
        combinedClips = try c.decodeIfPresent([ClipRange].self, forKey: .combinedClips)
        chapters = try c.decodeIfPresent([DVDChapter].self, forKey: .chapters) ?? []
        allowOverwrite = try c.decodeIfPresent(Bool.self, forKey: .allowOverwrite) ?? false
        mergeConfig = try c.decodeIfPresent(MergeConfig.self, forKey: .mergeConfig)
        status = try c.decodeIfPresent(JobStatus.self, forKey: .status) ?? .queued
        statusDetail = try c.decodeIfPresent(String.self, forKey: .statusDetail)
        progress = try c.decodeIfPresent(Double.self, forKey: .progress) ?? 0.0
        currentFPS = try c.decodeIfPresent(Double.self, forKey: .currentFPS) ?? 0.0
        etaSeconds = try c.decodeIfPresent(Int.self, forKey: .etaSeconds) ?? 0
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        logTail = try c.decodeIfPresent(String.self, forKey: .logTail) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
    }

    var isMergedJob: Bool {
        mergeConfig != nil
    }

    var isRemuxJob: Bool {
        settings.processingMode == .remux && !isMergedJob
    }

    var hasCustomClipRange: Bool {
        clipStartSeconds != nil || clipEndSeconds != nil
    }

    var isCombinedClipsJob: Bool {
        (combinedClips?.count ?? 0) >= 2
    }

    var outputFilename: String {
        URL(fileURLWithPath: outputFilePath).lastPathComponent
    }

    var formattedETA: String {
        guard etaSeconds > 0 else { return "--:--" }
        return DVDChapter.formatTime(Double(etaSeconds))
    }
}
