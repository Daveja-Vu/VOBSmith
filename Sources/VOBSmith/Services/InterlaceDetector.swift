import Foundation
import CVOBSmithBridge

struct InterlaceDetector {
    private struct IdetCounts {
        var singleTFF = 0
        var singleBFF = 0
        var singleProg = 0
        var multiTFF = 0
        var multiBFF = 0
        var multiProg = 0
        var repTop = 0
        var repBottom = 0

        var singleInterlaced: Int { singleTFF + singleBFF }
        var singleDetermined: Int { singleInterlaced + singleProg }
        var multiInterlaced: Int { multiTFF + multiBFF }
        var multiDetermined: Int { multiInterlaced + multiProg }

        mutating func merge(_ other: IdetCounts) {
            singleTFF += other.singleTFF
            singleBFF += other.singleBFF
            singleProg += other.singleProg
            // Only merge multi-frame carry-over counts when this sample had real single-frame motion.
            // Static/low-motion shots (e.g. <20 determined single frames) can cause idet's multi-frame
            // detector to propagate a few static progressive frames across hundreds of undetermined frames.
            if other.singleDetermined >= 20 {
                multiTFF += other.multiTFF
                multiBFF += other.multiBFF
                multiProg += other.multiProg
            }
            repTop += other.repTop
            repBottom += other.repBottom
        }
    }

    /// Samples 3 points (20%, 50%, 75%) from the given DVD title via `libdvdread`, pipes each
    /// through `ffmpeg -vf idet`, and aggregates motion-validated counts to classify whether the
    /// title is interlaced, progressive, or mixed/telecined.
    static func detect(
        dvdDevicePath: String,
        titleIndex: Int,
        sourceFilePath: String? = nil,
        durationSeconds: Double = 0
    ) async -> InterlaceStatus {
        guard let ffmpegPath = BinaryLocator.findFFmpeg() else {
            return .unknown
        }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let sampleFractions = [0.20, 0.50, 0.75]
                var total = IdetCounts()

                if let filePath = sourceFilePath {
                    let dur = max(10.0, durationSeconds)
                    for fraction in sampleFractions {
                        let startSec = max(0, dur * fraction)
                        if let counts = analyzeFileSample(
                            ffmpegPath: ffmpegPath,
                            filePath: filePath,
                            startSeconds: startSec
                        ) {
                            total.merge(counts)
                        }
                    }
                } else {
                    for fraction in sampleFractions {
                        if let counts = analyzeSample(
                            ffmpegPath: ffmpegPath,
                            dvdDevicePath: dvdDevicePath,
                            titleIndex: titleIndex,
                            startFraction: fraction
                        ) {
                            total.merge(counts)
                        }
                    }
                }

                let status = classify(total)
                continuation.resume(returning: status)
            }
        }
    }

    private static func analyzeFileSample(
        ffmpegPath: String,
        filePath: String,
        startSeconds: Double
    ) -> IdetCounts? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = [
            "-hide_banner",
            "-ss", String(format: "%.2f", startSeconds),
            "-i", filePath,
            "-vf", "idet",
            "-frames:v", "160",
            "-an",
            "-sn",
            "-f", "null",
            "-"
        ]
        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            return nil
        }
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: stderrData, encoding: .utf8) else { return nil }
        return parseIdetCounts(text)
    }

    private static func analyzeSample(
        ffmpegPath: String,
        dvdDevicePath: String,
        titleIndex: Int,
        startFraction: Double
    ) -> IdetCounts? {
        let sampleSize = 8 * 1024 * 1024 // 8 MB (~150–250 frames of DVD MPEG-2)
        var buffer = Data(count: sampleSize)
        let bytesRead: Int64 = dvdDevicePath.withCString { cPath in
            buffer.withUnsafeMutableBytes { rawBuf in
                guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return vobsmith_read_title_sample(cPath, Int32(titleIndex), startFraction, ptr, sampleSize)
            }
        }

        guard bytesRead > 65536 else {
            return nil
        }
        let sampleData = buffer.prefix(Int(bytesRead))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = [
            "-hide_banner",
            "-loglevel", "info",
            "-f", "mpeg",
            "-i", "pipe:0",
            "-vf", "idet",
            "-frames:v", "160",
            "-an",
            "-sn",
            "-f", "null",
            "-"
        ]

        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        var stderrData = Data()
        let group = DispatchGroup()

        do {
            try process.run()
        } catch {
            return nil
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        DispatchQueue.global(qos: .utility).async {
            let chunkSize = 256 * 1024
            var offset = 0
            while offset < sampleData.count {
                let end = min(offset + chunkSize, sampleData.count)
                let slice = sampleData[offset..<end]
                do {
                    try stdinPipe.fileHandleForWriting.write(contentsOf: slice)
                } catch {
                    break
                }
                offset = end
            }
            try? stdinPipe.fileHandleForWriting.close()
        }

        process.waitUntilExit()
        group.wait()

        guard let output = String(data: stderrData, encoding: .utf8) else {
            return nil
        }
        return parseIdetCounts(output)
    }

    private static func parseIdetCounts(_ stderr: String) -> IdetCounts {
        var c = IdetCounts()
        for line in stderr.split(separator: "\n") {
            let s = String(line)
            if s.contains("Multi frame detection:") {
                c.multiTFF = extractInt(after: "TFF:", in: s)
                c.multiBFF = extractInt(after: "BFF:", in: s)
                c.multiProg = extractInt(after: "Progressive:", in: s)
            } else if s.contains("Single frame detection:") {
                c.singleTFF = extractInt(after: "TFF:", in: s)
                c.singleBFF = extractInt(after: "BFF:", in: s)
                c.singleProg = extractInt(after: "Progressive:", in: s)
            } else if s.contains("Repeated Fields:") {
                c.repTop = extractInt(after: "Top:", in: s)
                c.repBottom = extractInt(after: "Bottom:", in: s)
            }
        }
        return c
    }

    private static func classify(_ c: IdetCounts) -> InterlaceStatus {
        let interlaced: Int
        let determined: Int
        if c.multiDetermined >= 25 {
            interlaced = c.multiInterlaced
            determined = c.multiDetermined
        } else if c.singleDetermined >= 25 {
            interlaced = c.singleInterlaced
            determined = c.singleDetermined
        } else {
            return .unknown
        }

        let interlacedRatio = Double(interlaced) / Double(determined)
        let repeated = c.repTop + c.repBottom
        let repeatedRatio = Double(repeated) / Double(max(1, determined))

        if interlacedRatio >= 0.30 {
            return .interlaced
        } else if interlacedRatio >= 0.08 || (repeated >= 20 && repeatedRatio >= 0.12) {
            return .mixed
        } else {
            // Only declare progressive when we had genuine single-frame motion evidence.
            return c.singleDetermined >= 25 ? .progressive : .unknown
        }
    }

    private static func extractInt(after key: String, in line: String) -> Int {
        guard let range = line.range(of: key) else { return 0 }
        let tail = line[range.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
        let digits = tail.prefix(while: { $0.isNumber })
        return Int(digits) ?? 0
    }
}
