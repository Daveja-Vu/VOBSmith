import Foundation

enum BinaryLocator {
    private static let handBrakeOverrideKey = "VOBSmith.HandBrakeCLIPath"
    private static let ffmpegOverrideKey = "VOBSmith.FFmpegPath"

    static var handBrakeOverridePath: String {
        get { UserDefaults.standard.string(forKey: handBrakeOverrideKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: handBrakeOverrideKey) }
    }

    static var ffmpegOverridePath: String {
        get { UserDefaults.standard.string(forKey: ffmpegOverrideKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: ffmpegOverrideKey) }
    }

    static func findHandBrakeCLI() -> String? {
        var candidates: [String] = []
        let override = handBrakeOverridePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty {
            candidates.append(override)
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/HandBrakeCLI").path {
            candidates.append(bundled)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/HandBrakeCLI",
            "/usr/local/bin/HandBrakeCLI",
            "/Applications/HandBrakeCLI"
        ])
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func findFFmpeg() -> String? {
        var candidates: [String] = []
        let override = ffmpegOverridePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty {
            candidates.append(override)
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/ffmpeg").path {
            candidates.append(bundled)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg"
        ])
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func findFFprobe() -> String? {
        var candidates: [String] = []
        if let ffmpeg = findFFmpeg() {
            let sibling = URL(fileURLWithPath: ffmpeg)
                .deletingLastPathComponent()
                .appendingPathComponent("ffprobe")
                .path
            candidates.append(sibling)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/ffprobe",
            "/usr/local/bin/ffprobe"
        ])
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
