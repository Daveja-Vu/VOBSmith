import Foundation

@MainActor
final class EncodeQueueManager: ObservableObject {
    @Published var jobs: [QueueJob] = []
    @Published var isProcessing: Bool = false
    @Published var isPaused: Bool = false

    private var activeProcess: Process?
    private var activeJobID: UUID?
    private var sleepActivity: NSObjectProtocol?
    private let queueFileURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let dir = appSupport.appendingPathComponent("VOBSmith", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.queueFileURL = dir.appendingPathComponent("queue.json")
        loadPersistedQueue()
    }

    var queuedCount: Int {
        jobs.filter { $0.status == .queued }.count
    }

    var completedCount: Int {
        jobs.filter { $0.status == .completed }.count
    }

    var activeJob: QueueJob? {
        guard let activeJobID else { return nil }
        return jobs.first { $0.id == activeJobID }
    }

    func enqueue(_ newJobs: [QueueJob], autoStart: Bool = true) {
        jobs.append(contentsOf: newJobs)
        saveQueue()
        if autoStart && !isProcessing && !isPaused {
            startNextIfNeeded()
        }
    }

    func startQueue() {
        if isPaused, let process = activeProcess, process.isRunning {
            // Resume suspended HandBrakeCLI process immediately
            kill(process.processIdentifier, SIGCONT)
            isPaused = false
            return
        }
        isPaused = false
        if !isProcessing {
            startNextIfNeeded()
        }
    }

    func pauseQueue() {
        isPaused = true
        if let process = activeProcess, process.isRunning {
            // Immediately suspend HandBrakeCLI so CPU/GPU encoding pauses cleanly
            kill(process.processIdentifier, SIGSTOP)
        }
    }

    func cancelActiveJob() {
        guard let process = activeProcess, let jobID = activeJobID else { return }
        if isPaused, process.isRunning {
            // Must resume before SIGTERM so the process can handle termination
            kill(process.processIdentifier, SIGCONT)
            isPaused = false
        }
        if let idx = jobs.firstIndex(where: { $0.id == jobID }) {
            jobs[idx].status = .cancelled
            jobs[idx].statusDetail = nil
            jobs[idx].completedAt = Date()
        }
        process.terminate()
    }

    func removeJob(_ jobID: UUID) {
        if jobID == activeJobID {
            cancelActiveJob()
        }
        jobs.removeAll { $0.id == jobID }
        saveQueue()
    }

    func retryJob(_ jobID: UUID, autoStart: Bool = false) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[idx].status.isTerminal else { return }
        jobs[idx].status = .queued
        jobs[idx].statusDetail = nil
        jobs[idx].progress = 0
        jobs[idx].currentFPS = 0
        jobs[idx].etaSeconds = 0
        jobs[idx].errorMessage = nil
        jobs[idx].logTail = ""
        jobs[idx].startedAt = nil
        jobs[idx].completedAt = nil
        saveQueue()
        if autoStart && !isProcessing && !isPaused {
            startNextIfNeeded()
        }
    }

    func moveJobUp(_ jobID: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }), idx > 0 else { return }
        guard jobs[idx].status != .encoding && jobs[idx - 1].status != .encoding else { return }
        jobs.swapAt(idx, idx - 1)
        saveQueue()
    }

    func moveJobDown(_ jobID: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }), idx < jobs.count - 1 else { return }
        guard jobs[idx].status != .encoding && jobs[idx + 1].status != .encoding else { return }
        jobs.swapAt(idx, idx + 1)
        saveQueue()
    }

    func moveJobToTop(_ jobID: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[idx].status == .queued else { return }
        let targetIdx = jobs.firstIndex(where: { $0.status == .queued }) ?? 0
        guard idx != targetIdx else { return }
        let item = jobs.remove(at: idx)
        jobs.insert(item, at: targetIdx)
        saveQueue()
    }

    func clearFinishedJobs() {
        jobs.removeAll { $0.status == .completed || $0.status == .cancelled }
        saveQueue()
    }

    func moveJobs(from source: IndexSet, to destination: Int) {
        jobs.move(fromOffsets: source, toOffset: destination)
        saveQueue()
    }

    func shutdown() {
        if let process = activeProcess, process.isRunning {
            if isPaused {
                kill(process.processIdentifier, SIGCONT)
            }
            process.terminate()
        }
        endSleepPrevention()
        saveQueue()
    }

    // MARK: - Execution Engine

    private func startNextIfNeeded() {
        guard !isPaused else {
            endSleepPrevention()
            return
        }
        guard let nextIdx = jobs.firstIndex(where: { $0.status == .queued }) else {
            isProcessing = false
            activeJobID = nil
            endSleepPrevention()
            saveQueue()
            return
        }

        guard let hbPath = BinaryLocator.findHandBrakeCLI() else {
            jobs[nextIdx].status = .failed
            jobs[nextIdx].errorMessage = "HandBrakeCLI not found."
            saveQueue()
            isProcessing = false
            endSleepPrevention()
            return
        }

        isProcessing = true
        beginSleepPrevention()

        // Safety net: if a file appeared on disk after queueing and overwrite wasn't explicitly approved,
        // auto-number the output filename so we never silently clobber an existing file.
        if !jobs[nextIdx].allowOverwrite && FileManager.default.fileExists(atPath: jobs[nextIdx].outputFilePath) {
            let otherPaths = Set(jobs.indices.filter { $0 != nextIdx }.map { jobs[$0].outputFilePath })
            jobs[nextIdx].outputFilePath = Self.uniqueOutputPath(for: jobs[nextIdx].outputFilePath, avoiding: otherPaths)
        }

        let job = jobs[nextIdx]
        activeJobID = job.id
        jobs[nextIdx].status = .encoding
        jobs[nextIdx].statusDetail = nil
        jobs[nextIdx].startedAt = Date()
        jobs[nextIdx].progress = 0
        jobs[nextIdx].errorMessage = nil
        jobs[nextIdx].logTail = ""
        saveQueue()

        // Ensure output directory exists
        let outDir = URL(fileURLWithPath: job.outputFilePath).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        } catch {
            jobs[nextIdx].status = .failed
            jobs[nextIdx].errorMessage = "Could not create output folder: \(error.localizedDescription)"
            jobs[nextIdx].completedAt = Date()
            activeJobID = nil
            saveQueue()
            startNextIfNeeded()
            return
        }

        let filteredSubtitleTracks = job.settings.subtitleLanguage.filterTracks(job.subtitleTracks)
        if job.settings.subtitleMode == .ocrSRT && !filteredSubtitleTracks.isEmpty {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("VOBSmith-OCR-\(job.id.uuidString)", isDirectory: true)
            jobs[nextIdx].statusDetail = "Preparing subtitle OCR…"

            Task { @MainActor [weak self] in
                guard let self else { return }
                let srtTracks = await SubtitleOCRService.generateSRTFiles(
                    dvdDevicePath: job.dvdDevicePath,
                    titleIndex: job.titleIndex,
                    tracks: filteredSubtitleTracks,
                    tempDirectory: tempDir,
                    onProgress: { [weak self] message in
                        Task { @MainActor [weak self] in
                            guard let self, let idx = self.jobs.firstIndex(where: { $0.id == job.id }) else { return }
                            self.jobs[idx].statusDetail = message
                        }
                    }
                )

                guard let idx = self.jobs.firstIndex(where: { $0.id == job.id }),
                      self.jobs[idx].status == .encoding else {
                    try? FileManager.default.removeItem(at: tempDir)
                    return
                }
                self.jobs[idx].statusDetail = nil
                let args = Self.buildHandBrakeArguments(for: job, ocrSRTTracks: srtTracks)
                self.runHandBrakeProcess(
                    hbPath: hbPath,
                    arguments: args,
                    jobID: job.id,
                    outputFilePath: job.outputFilePath,
                    tempCleanupDir: tempDir
                )
            }
        } else {
            let args = Self.buildHandBrakeArguments(for: job)
            runHandBrakeProcess(hbPath: hbPath, arguments: args, jobID: job.id, outputFilePath: job.outputFilePath)
        }
    }

    nonisolated static func uniqueOutputPath(for rawPath: String, avoiding reservedPaths: Set<String> = []) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: rawPath) && !reservedPaths.contains(rawPath) {
            return rawPath
        }
        let url = URL(fileURLWithPath: rawPath)
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent

        var counter = 2
        while counter < 10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidatePath = dir.appendingPathComponent(candidateName).path
            if !fm.fileExists(atPath: candidatePath) && !reservedPaths.contains(candidatePath) {
                return candidatePath
            }
            counter += 1
        }
        return rawPath
    }

    nonisolated static func buildHandBrakeArguments(
        for job: QueueJob,
        ocrSRTTracks: [GeneratedSRTTrack] = []
    ) -> [String] {
        var args: [String] = [
            "--no-dvdnav",
            "-i", job.dvdDevicePath,
            "-t", "\(job.titleIndex)",
            "-o", job.outputFilePath,
            "-f", job.settings.container.handBrakeFormat,
            "-e", job.settings.handBrakeVideoEncoder,
            "-q", "\(job.settings.effectiveQualityValue)",
            "--auto-anamorphic",
            "--json"
        ]

        if job.settings.effectiveEncoderBackend == .software {
            args.append(contentsOf: ["--encoder-preset", job.settings.effectiveEncoderPreset])
        }

        // Deinterlacing & frame rate
        switch job.effectiveDeinterlace {
        case .bwdifBob:
            args.append(contentsOf: ["--bwdif=bob", "--no-comb-detect", "--pfr", "-r", "60"])
        case .decombBob:
            args.append(contentsOf: ["--comb-detect", "--decomb=bob", "--pfr", "-r", "60"])
        case .off:
            args.append(contentsOf: ["--no-deinterlace", "--no-decomb", "--vfr"])
        }

        // Audio
        if let track = job.audioTrackNumber {
            args.append(contentsOf: ["-a", "\(track)"])
            switch job.settings.audioCodec {
            case .aac:
                args.append(contentsOf: ["-E", "ca_aac", "-B", "\(job.settings.audioBitrateKbps)"])
            case .passthrough:
                args.append(contentsOf: ["-E", "copy"])
            }
        } else {
            args.append(contentsOf: ["-a", "none"])
        }

        // Subtitles
        switch job.settings.subtitleMode {
        case .none:
            break
        case .ocrSRT:
            if !ocrSRTTracks.isEmpty {
                let files = ocrSRTTracks.map { $0.fileURL.path }.joined(separator: ",")
                let codesets = ocrSRTTracks.map { _ in "UTF-8" }.joined(separator: ",")
                let langs = ocrSRTTracks.map { $0.iso639_2Language }.joined(separator: ",")
                args.append(contentsOf: [
                    "--srt-file", files,
                    "--srt-codeset", codesets,
                    "--srt-lang", langs
                ])
            }
        case .passthroughAll:
            if job.settings.subtitleLanguage == .all {
                args.append("--all-subtitles")
            } else {
                let matched = job.settings.subtitleLanguage.filterTracks(job.subtitleTracks)
                if !matched.isEmpty {
                    let trackList = matched.map { "\($0.trackNumber)" }.joined(separator: ",")
                    args.append(contentsOf: ["-s", trackList])
                }
            }
        }

        // Chapter markers
        if job.settings.preserveChapters {
            args.append("-m")
        } else {
            args.append("--no-markers")
        }

        return args
    }

    private func runHandBrakeProcess(
        hbPath: String,
        arguments: [String],
        jobID: UUID,
        outputFilePath: String,
        tempCleanupDir: URL? = nil
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: hbPath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        self.activeProcess = process

        let parser = HandBrakeJSONStreamParser()
        let logBuffer = ThreadSafeLogBuffer()

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let updates = parser.feed(data)
            if let last = updates.last {
                Task { @MainActor [weak self] in
                    guard let self, let idx = self.jobs.firstIndex(where: { $0.id == jobID }) else { return }
                    self.jobs[idx].progress = min(max(last.progress, 0.0), 1.0)
                    self.jobs[idx].currentFPS = last.rate
                    self.jobs[idx].etaSeconds = last.etaSeconds
                }
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            let snapshot = logBuffer.append(chunk)

            Task { @MainActor [weak self] in
                guard let self, let idx = self.jobs.firstIndex(where: { $0.id == jobID }) else { return }
                self.jobs[idx].logTail = snapshot
            }
        }

        process.terminationHandler = { [weak self] proc in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil

            let exitCode = proc.terminationStatus
            let reason = proc.terminationReason
            if let tempCleanupDir {
                try? FileManager.default.removeItem(at: tempCleanupDir)
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeProcess = nil
                self.activeJobID = nil

                if let idx = self.jobs.firstIndex(where: { $0.id == jobID }) {
                    if self.jobs[idx].status == .cancelled {
                        // Clean up partial file on user cancellation
                        try? FileManager.default.removeItem(atPath: outputFilePath)
                    } else if exitCode == 0 && reason == .exit {
                        self.jobs[idx].status = .completed
                        self.jobs[idx].progress = 1.0
                        self.jobs[idx].etaSeconds = 0
                        self.jobs[idx].completedAt = Date()
                    } else {
                        self.jobs[idx].status = .failed
                        self.jobs[idx].completedAt = Date()
                        let lastLine = self.jobs[idx].logTail
                            .split(separator: "\n")
                            .last
                            .map(String.init) ?? "Exit code \(exitCode)"
                        self.jobs[idx].errorMessage = lastLine
                    }
                }

                self.saveQueue()
                self.startNextIfNeeded()
            }
        }

        do {
            try process.run()
        } catch {
            activeProcess = nil
            activeJobID = nil
            if let idx = jobs.firstIndex(where: { $0.id == jobID }) {
                jobs[idx].status = .failed
                jobs[idx].errorMessage = error.localizedDescription
                jobs[idx].completedAt = Date()
            }
            saveQueue()
            startNextIfNeeded()
        }
    }

    // MARK: - Sleep Prevention

    private func beginSleepPrevention() {
        guard sleepActivity == nil else { return }
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: "VOBSmith is encoding DVD titles"
        )
    }

    private func endSleepPrevention() {
        if let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    // MARK: - Persistence

    private func saveQueue() {
        do {
            let data = try JSONEncoder().encode(jobs)
            try data.write(to: queueFileURL, options: .atomic)
        } catch {
            // Non-fatal persistence error
        }
    }

    private func loadPersistedQueue() {
        guard let data = try? Data(contentsOf: queueFileURL),
              var loaded = try? JSONDecoder().decode([QueueJob].self, from: data) else {
            return
        }
        // Reset any interrupted "encoding" jobs back to queued on relaunch
        for i in loaded.indices where loaded[i].status == .encoding {
            loaded[i].status = .queued
            loaded[i].progress = 0
            loaded[i].currentFPS = 0
            loaded[i].etaSeconds = 0
        }
        self.jobs = loaded
    }
}

// MARK: - HandBrakeCLI `--json` Progress Stream Parser

private struct HBProgressUpdate: Sendable {
    let progress: Double
    let rate: Double
    let etaSeconds: Int
}

private final class HandBrakeJSONStreamParser: @unchecked Sendable {
    private var buffer = ""
    private let lock = NSLock()

    func feed(_ data: Data) -> [HBProgressUpdate] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        lock.lock()
        defer { lock.unlock() }

        buffer.append(text)
        var updates: [HBProgressUpdate] = []

        while let markerRange = buffer.range(of: "Progress:") {
            let afterMarker = buffer[markerRange.upperBound...]
            guard let openBrace = afterMarker.firstIndex(of: "{") else {
                break
            }

            var depth = 0
            var inString = false
            var escaped = false
            var closeBrace: String.Index?

            var idx = openBrace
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
                            closeBrace = idx
                            break
                        }
                    }
                }
                idx = afterMarker.index(after: idx)
            }

            guard let endIdx = closeBrace else {
                // Incomplete JSON object; wait for more bytes
                break
            }

            let jsonString = String(afterMarker[openBrace...endIdx])
            buffer.removeSubrange(buffer.startIndex...endIdx)

            if let jsonData = jsonString.data(using: .utf8),
               let obj = try? JSONDecoder().decode(HBProgressPacket.self, from: jsonData),
               let working = obj.Working {
                updates.append(HBProgressUpdate(
                    progress: working.Progress ?? 0,
                    rate: working.Rate ?? 0,
                    etaSeconds: working.ETASeconds ?? 0
                ))
            }
        }

        // Prevent unbounded buffer growth for non-progress output
        if buffer.count > 65536 {
            buffer = String(buffer.suffix(16384))
        }

        return updates
    }
}

private struct HBProgressPacket: Decodable {
    let State: String?
    let Working: HBWorkingInfo?
}

private struct HBWorkingInfo: Decodable {
    let Progress: Double?
    let Rate: Double?
    let ETASeconds: Int?
}

private final class ThreadSafeLogBuffer: @unchecked Sendable {
    private var text = ""
    private let lock = NSLock()

    func append(_ chunk: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        text.append(chunk)
        if text.count > 8000 {
            text = String(text.suffix(6000))
        }
        return text
    }
}
