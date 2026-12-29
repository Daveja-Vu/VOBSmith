import Foundation
import AppKit
import UserNotifications
import CVOBSmithBridge

private final class RemuxStreamContext: @unchecked Sendable {
    let writeFD: Int32
    let lock = NSLock()
    private var cancelled = false
    private var lastReportTime: CFAbsoluteTime = 0
    let onProgress: (Double) -> Void

    init(writeFD: Int32, onProgress: @escaping (Double) -> Void) {
        self.writeFD = writeFD
        self.onProgress = onProgress
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func writeAll(data: UnsafePointer<UInt8>, len: Int) -> Bool {
        var offset = 0
        while offset < len {
            if isCancelled { return false }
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
            let frac = min(1.0, Double(sectorsDone) / Double(totalSectors))
            onProgress(frac)
        }
    }
}

@MainActor
final class EncodeQueueManager: ObservableObject {
    @Published var jobs: [QueueJob] = []
    @Published var isProcessing: Bool = false
    @Published var isPaused: Bool = false
    @Published var batchCompletedCount: Int = 0
    @Published var batchTotalCount: Int = 0

    var notifyOnComplete: Bool = true
    var playSoundOnComplete: Bool = true
    var clearQueueOnExit: Bool = false

    private var activeProcess: Process?
    private var activeJobID: UUID?
    private var activeRemuxContext: RemuxStreamContext?
    private var sleepActivity: NSObjectProtocol?
    private var batchFailedCount: Int = 0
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

    var remainingCount: Int {
        jobs.filter { $0.status == .queued || $0.status == .encoding }.count
    }

    var overallBatchProgress: Double {
        guard batchTotalCount > 0 else { return 0 }
        let activeProg = activeJob?.progress ?? 0
        return min(max((Double(batchCompletedCount) + activeProg) / Double(batchTotalCount), 0.0), 1.0)
    }

    func enqueue(_ newJobs: [QueueJob], autoStart: Bool = true) {
        jobs.append(contentsOf: newJobs)
        if isProcessing {
            batchTotalCount += newJobs.count
        }
        saveQueue()
        updateDockBadge()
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
        activeRemuxContext?.cancel()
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
        updateDockBadge()
    }

    func clearAllJobs() {
        jobs.removeAll { $0.status != .encoding }
        saveQueue()
        updateDockBadge()
    }

    func moveJobs(from source: IndexSet, to destination: Int) {
        jobs.move(fromOffsets: source, toOffset: destination)
        saveQueue()
    }

    func shutdown() {
        activeRemuxContext?.cancel()
        if let process = activeProcess, process.isRunning {
            if isPaused {
                kill(process.processIdentifier, SIGCONT)
            }
            process.terminate()
        }
        endSleepPrevention()
        if clearQueueOnExit {
            jobs.removeAll()
        }
        saveQueue()
    }

    // MARK: - Execution Engine

    private func startNextIfNeeded() {
        guard !isPaused else {
            endSleepPrevention()
            return
        }
        guard let nextIdx = jobs.firstIndex(where: { $0.status == .queued }) else {
            let wasProcessing = isProcessing
            isProcessing = false
            activeJobID = nil
            endSleepPrevention()
            updateDockBadge()
            saveQueue()
            if wasProcessing && (batchCompletedCount > 0 || batchFailedCount > 0) {
                deliverCompletionAlert(completed: batchCompletedCount, failed: batchFailedCount)
            }
            batchCompletedCount = 0
            batchFailedCount = 0
            batchTotalCount = 0
            return
        }

        if !isProcessing {
            batchCompletedCount = 0
            batchFailedCount = 0
            batchTotalCount = jobs.filter { $0.status == .queued }.count
            requestNotificationAuthorizationIfNeeded()
        }

        let isRemux = jobs[nextIdx].isRemuxJob
        var hbPath: String? = nil
        if !isRemux {
            guard let foundHB = BinaryLocator.findHandBrakeCLI() else {
                jobs[nextIdx].status = .failed
                jobs[nextIdx].errorMessage = "HandBrakeCLI not found."
                saveQueue()
                isProcessing = false
                endSleepPrevention()
                updateDockBadge()
                return
            }
            hbPath = foundHB
        }

        isProcessing = true
        beginSleepPrevention()
        updateDockBadge()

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

        // Handle combined multi-clip jobs (both Encode and Remux modes) via per-clip extraction + lossless ffmpeg concat.
        if let clips = job.combinedClips, clips.count >= 2 {
            runCombinedClipsJob(job: job, clips: clips, hbPath: hbPath)
            return
        }

        // Handle lossless remux-only jobs via native libdvdread streaming -> ffmpeg -c copy.
        if job.isRemuxJob {
            runRemuxJob(job: job)
            return
        }

        guard let hbPath else { return }

        // Handle merged multi-title jobs via 2-stage encode + lossless ffmpeg concat/chapter mux.
        if let mergeConfig = job.mergeConfig {
            runMergedJob(hbPath: hbPath, job: job, mergeConfig: mergeConfig)
            return
        }

        let filteredSubtitleTracks = job.settings.subtitleLanguage.filterTracks(job.subtitleTracks)
        if job.sourceFilePath == nil && job.settings.subtitleMode == .ocrSRT && !filteredSubtitleTracks.isEmpty {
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
                if job.settings.saveSRTSidecar && !srtTracks.isEmpty {
                    Self.exportSRTSidecars(srtTracks: srtTracks, nextToOutputPath: job.outputFilePath)
                }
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
        ocrSRTTracks: [GeneratedSRTTrack] = [],
        forcedCFRRate: String? = nil
    ) -> [String] {
        let inputPath = job.sourceFilePath ?? job.dvdDevicePath
        let titleArg = job.sourceFilePath != nil ? 1 : job.titleIndex
        var args: [String] = [
            "--no-dvdnav",
            "-i", inputPath,
            "-t", "\(titleArg)",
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

        // Crop
        if job.settings.cropMode == .none {
            args.append(contentsOf: ["--crop", "0:0:0:0"])
        }

        // Custom time-based clip range (frame-accurate in HandBrake) or chapter range (1-based)
        if job.hasCustomClipRange {
            let startSec = max(0, Int((job.clipStartSeconds ?? 0).rounded(.down)))
            let endSec = job.clipEndSeconds ?? job.titleDurationSeconds
            let durSec = max(1, Int((endSec - Double(startSec)).rounded(.up)))
            args.append(contentsOf: ["--start-at", "seconds:\(startSec)", "--stop-at", "seconds:\(durSec)"])
        } else if let sCh = job.startChapter, let eCh = job.endChapter, sCh <= eCh {
            args.append(contentsOf: ["-c", "\(sCh)-\(eCh)"])
        } else if let sCh = job.startChapter {
            args.append(contentsOf: ["-c", "\(sCh)-999"])
        } else if let eCh = job.endChapter {
            args.append(contentsOf: ["-c", "1-\(eCh)"])
        }

        // Deinterlacing & frame rate
        if let cfrRate = forcedCFRRate {
            switch job.effectiveDeinterlace {
            case .bwdifBob:
                args.append(contentsOf: ["--bwdif=bob", "--no-comb-detect", "--cfr", "-r", cfrRate])
            case .decombBob:
                args.append(contentsOf: ["--comb-detect", "--decomb=bob", "--cfr", "-r", cfrRate])
            case .off:
                args.append(contentsOf: ["--no-deinterlace", "--no-decomb", "--cfr", "-r", cfrRate])
            }
        } else {
            switch job.effectiveDeinterlace {
            case .bwdifBob:
                args.append(contentsOf: ["--bwdif=bob", "--no-comb-detect", "--pfr", "-r", "60"])
            case .decombBob:
                args.append(contentsOf: ["--comb-detect", "--decomb=bob", "--pfr", "-r", "60"])
            case .off:
                args.append(contentsOf: ["--no-deinterlace", "--no-decomb", "--vfr"])
            }
        }

        // Audio
        let tracksToEncode: [Int]
        if job.settings.includeAllAudioTracks && job.allAudioTrackNumbers.count > 1 {
            tracksToEncode = job.allAudioTrackNumbers
        } else if let track = job.audioTrackNumber {
            tracksToEncode = [track]
        } else {
            tracksToEncode = []
        }

        if !tracksToEncode.isEmpty {
            let trackList = tracksToEncode.map(String.init).joined(separator: ",")
            args.append(contentsOf: ["-a", trackList])
            switch job.settings.audioCodec {
            case .aac:
                let encoders = Array(repeating: "ca_aac", count: tracksToEncode.count).joined(separator: ",")
                let bitrates = Array(repeating: "\(job.settings.audioBitrateKbps)", count: tracksToEncode.count).joined(separator: ",")
                args.append(contentsOf: ["-E", encoders, "-B", bitrates])
            case .passthrough:
                let encoders = Array(repeating: "copy", count: tracksToEncode.count).joined(separator: ",")
                args.append(contentsOf: ["-E", encoders])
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
                        self.batchCompletedCount += 1
                    } else {
                        self.jobs[idx].status = .failed
                        self.jobs[idx].completedAt = Date()
                        self.batchFailedCount += 1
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

    // MARK: - Multi-Title Merge Pipeline

    private func runMergedJob(hbPath: String, job: QueueJob, mergeConfig: MergeConfig) {
        guard let ffmpegPath = BinaryLocator.findFFmpeg() else {
            if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[idx].status = .failed
                jobs[idx].errorMessage = "ffmpeg is required for merging titles (`brew install ffmpeg`)."
                jobs[idx].completedAt = Date()
            }
            activeJobID = nil
            saveQueue()
            startNextIfNeeded()
            return
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VOBSmith-Merge-\(job.id.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }

            let segments = mergeConfig.segments
            let totalCount = segments.count
            let mergeHasAudio = segments.contains { $0.audioTrackNumber != nil }
            let ext = job.settings.container.fileExtension
            let forcedCFR = mergeConfig.normalizeFrameRate ? mergeConfig.normalizedFrameRateString : nil
            let logBuffer = ThreadSafeLogBuffer()

            var segmentURLs: [URL] = []
            var segmentDurationsMs: [Int64] = []

            for (segIdx, seg) in segments.enumerated() {
                if self.isJobCancelled(job.id) {
                    self.finishMergedJob(jobID: job.id, success: false, cancelled: true, errorMessage: nil)
                    return
                }

                let segLabel = "Encoding \(segIdx + 1)/\(totalCount) (Title \(seg.titleIndex))"
                self.updateJob(job.id) { j in
                    j.statusDetail = segLabel
                }

                let rawSegURL = tempDir.appendingPathComponent(String(format: "seg_%03d_raw.%@", segIdx, ext))
                let segJob = QueueJob(
                    id: UUID(),
                    dvdName: job.dvdName,
                    dvdDevicePath: job.dvdDevicePath,
                    sourceFilePath: seg.sourceFilePath,
                    titleIndex: seg.titleIndex,
                    titleDurationSeconds: seg.durationSeconds,
                    outputFilePath: rawSegURL.path,
                    settings: job.settings,
                    effectiveDeinterlace: seg.effectiveDeinterlace,
                    audioTrackNumber: seg.audioTrackNumber,
                    subtitleTracks: seg.subtitleTracks,
                    allowOverwrite: true
                )

                var ocrTracks: [GeneratedSRTTrack] = []
                if seg.sourceFilePath == nil && job.settings.subtitleMode == .ocrSRT {
                    let filtered = job.settings.subtitleLanguage.filterTracks(seg.subtitleTracks)
                    if !filtered.isEmpty {
                        let ocrDir = tempDir.appendingPathComponent("ocr_\(segIdx)", isDirectory: true)
                        ocrTracks = await SubtitleOCRService.generateSRTFiles(
                            dvdDevicePath: job.dvdDevicePath,
                            titleIndex: seg.titleIndex,
                            tracks: filtered,
                            tempDirectory: ocrDir,
                            onProgress: { [weak self] msg in
                                Task { @MainActor [weak self] in
                                    self?.updateJob(job.id) { j in
                                        j.statusDetail = "Title \(seg.titleIndex) (\(segIdx + 1)/\(totalCount)): \(msg)"
                                    }
                                }
                            }
                        )
                    }
                }

                if self.isJobCancelled(job.id) {
                    self.finishMergedJob(jobID: job.id, success: false, cancelled: true, errorMessage: nil)
                    return
                }

                self.updateJob(job.id) { j in
                    j.statusDetail = segLabel
                }

                let args = Self.buildHandBrakeArguments(
                    for: segJob,
                    ocrSRTTracks: ocrTracks,
                    forcedCFRRate: forcedCFR
                )

                let (exitCode, reason) = await self.runSubprocessAsync(
                    executablePath: hbPath,
                    arguments: args,
                    jobID: job.id,
                    segmentIndex: segIdx,
                    segmentCount: totalCount,
                    logBuffer: logBuffer
                )

                if self.isJobCancelled(job.id) {
                    self.finishMergedJob(jobID: job.id, success: false, cancelled: true, errorMessage: nil)
                    return
                }

                guard exitCode == 0 && reason == .exit else {
                    let lastLine = self.jobs.first(where: { $0.id == job.id })?.logTail
                        .split(separator: "\n").last.map(String.init)
                        ?? "HandBrakeCLI failed on Title \(seg.titleIndex) (exit \(exitCode))"
                    self.finishMergedJob(jobID: job.id, success: false, cancelled: false, errorMessage: lastLine)
                    return
                }

                var finalSegURL = rawSegURL
                // If this segment has no audio track while other merged segments do, pad with silent stereo AAC
                // so ffmpeg concat maintains clean audio/video sync across the join.
                if mergeHasAudio && seg.audioTrackNumber == nil {
                    let paddedURL = tempDir.appendingPathComponent(String(format: "seg_%03d_padded.%@", segIdx, ext))
                    let padOK = await Self.padSilentSegment(
                        ffmpegPath: ffmpegPath,
                        inputURL: rawSegURL,
                        outputURL: paddedURL,
                        bitrateKbps: job.settings.audioBitrateKbps
                    )
                    if padOK {
                        finalSegURL = paddedURL
                    }
                }

                let durMs = await Self.probeDurationMs(fileURL: finalSegURL, fallbackSeconds: seg.durationSeconds)
                segmentURLs.append(finalSegURL)
                segmentDurationsMs.append(durMs)
            }

            // Stage 2: Lossless concat + chapter metadata mux via ffmpeg
            self.updateJob(job.id) { j in
                j.statusDetail = "Muxing \(totalCount) titles & chapter markers…"
                j.progress = 0.99
            }

            let concatListURL = tempDir.appendingPathComponent("concat.txt")
            let concatText = segmentURLs.map { url -> String in
                let escaped = url.path.replacingOccurrences(of: "'", with: "'\\''")
                return "file '\(escaped)'"
            }.joined(separator: "\n") + "\n"

            let ffmetaURL = tempDir.appendingPathComponent("chapters.ffmeta")
            let ffmetaText = Self.buildFFMetadataChapters(
                segments: segments,
                durationsMs: segmentDurationsMs,
                mode: mergeConfig.chapterMode
            )

            do {
                try concatText.write(to: concatListURL, atomically: true, encoding: .utf8)
                try ffmetaText.write(to: ffmetaURL, atomically: true, encoding: .utf8)
            } catch {
                self.finishMergedJob(jobID: job.id, success: false, cancelled: false, errorMessage: error.localizedDescription)
                return
            }

            let muxArgs = [
                "-y",
                "-f", "concat",
                "-safe", "0",
                "-i", concatListURL.path,
                "-i", ffmetaURL.path,
                "-map", "0",
                "-map_metadata", "1",
                "-map_chapters", "1",
                "-c", "copy",
                job.outputFilePath
            ]

            let (muxExit, muxReason) = await self.runSubprocessAsync(
                executablePath: ffmpegPath,
                arguments: muxArgs,
                jobID: job.id,
                segmentIndex: totalCount - 1,
                segmentCount: totalCount,
                logBuffer: logBuffer,
                parseHandBrakeProgress: false
            )

            if self.isJobCancelled(job.id) {
                try? FileManager.default.removeItem(atPath: job.outputFilePath)
                self.finishMergedJob(jobID: job.id, success: false, cancelled: true, errorMessage: nil)
                return
            }

            if muxExit == 0 && muxReason == .exit {
                self.finishMergedJob(jobID: job.id, success: true, cancelled: false, errorMessage: nil)
            } else {
                let lastLine = self.jobs.first(where: { $0.id == job.id })?.logTail
                    .split(separator: "\n").last.map(String.init)
                    ?? "ffmpeg mux failed (exit \(muxExit))"
                self.finishMergedJob(jobID: job.id, success: false, cancelled: false, errorMessage: lastLine)
            }
        }
    }

    private func isJobCancelled(_ jobID: UUID) -> Bool {
        jobs.first(where: { $0.id == jobID })?.status == .cancelled
    }

    private func updateJob(_ jobID: UUID, _ mutate: (inout QueueJob) -> Void) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        mutate(&jobs[idx])
    }

    private func finishMergedJob(jobID: UUID, success: Bool, cancelled: Bool, errorMessage: String?) {
        activeProcess = nil
        activeJobID = nil
        if let idx = jobs.firstIndex(where: { $0.id == jobID }) {
            jobs[idx].statusDetail = nil
            if cancelled {
                jobs[idx].status = .cancelled
                jobs[idx].completedAt = Date()
            } else if success {
                jobs[idx].status = .completed
                jobs[idx].progress = 1.0
                jobs[idx].etaSeconds = 0
                jobs[idx].completedAt = Date()
                batchCompletedCount += 1
            } else {
                jobs[idx].status = .failed
                jobs[idx].errorMessage = errorMessage
                jobs[idx].completedAt = Date()
                batchFailedCount += 1
            }
        }
        saveQueue()
        startNextIfNeeded()
    }

    private func runSubprocessAsync(
        executablePath: String,
        arguments: [String],
        jobID: UUID,
        segmentIndex: Int,
        segmentCount: Int,
        logBuffer: ThreadSafeLogBuffer,
        parseHandBrakeProgress: Bool = true
    ) async -> (Int32, Process.TerminationReason) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            self.activeProcess = process

            let parser = HandBrakeJSONStreamParser()

            if parseHandBrakeProgress {
                stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    let updates = parser.feed(data)
                    if let last = updates.last {
                        let clamped = min(max(last.progress, 0.0), 1.0)
                        let overall = (Double(segmentIndex) + clamped) / Double(max(1, segmentCount))
                        Task { @MainActor [weak self] in
                            guard let self, let idx = self.jobs.firstIndex(where: { $0.id == jobID }) else { return }
                            self.jobs[idx].progress = min(max(overall, 0.0), 0.99)
                            self.jobs[idx].currentFPS = last.rate
                            self.jobs[idx].etaSeconds = last.etaSeconds
                        }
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

            process.terminationHandler = { proc in
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(returning: (proc.terminationStatus, proc.terminationReason))
            }

            do {
                try process.run()
                if self.isPaused {
                    kill(process.processIdentifier, SIGSTOP)
                }
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(returning: (-1, .exit))
            }
        }
    }

    private nonisolated static func padSilentSegment(
        ffmpegPath: String,
        inputURL: URL,
        outputURL: URL,
        bitrateKbps: Int
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: ffmpegPath)
                proc.arguments = [
                    "-y",
                    "-i", inputURL.path,
                    "-f", "lavfi",
                    "-i", "anullsrc=channel_layout=stereo:sample_rate=48000",
                    "-map", "0:v:0",
                    "-map", "1:a:0",
                    "-c:v", "copy",
                    "-c:a", "aac",
                    "-b:a", "\(bitrateKbps)k",
                    "-shortest",
                    outputURL.path
                ]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: proc.terminationStatus == 0)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    private nonisolated static func probeDurationMs(fileURL: URL, fallbackSeconds: Double) async -> Int64 {
        guard let ffprobePath = BinaryLocator.findFFprobe() else {
            return Int64((fallbackSeconds * 1000.0).rounded())
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: ffprobePath)
                proc.arguments = [
                    "-v", "error",
                    "-show_entries", "format=duration",
                    "-of", "default=noprint_wrappers=1:nokey=1",
                    fileURL.path
                ]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    if let text = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       let secs = Double(text), secs > 0 {
                        continuation.resume(returning: Int64((secs * 1000.0).rounded()))
                        return
                    }
                } catch {}
                continuation.resume(returning: Int64((fallbackSeconds * 1000.0).rounded()))
            }
        }
    }

    private nonisolated static func buildFFMetadataChapters(
        segments: [MergeSegment],
        durationsMs: [Int64],
        mode: MergeChapterMode
    ) -> String {
        var out = ";FFMETADATA1\n"
        var cursorMs: Int64 = 0

        for (idx, seg) in segments.enumerated() {
            let segDur = idx < durationsMs.count ? max(1, durationsMs[idx]) : Int64(max(1.0, seg.durationSeconds * 1000.0))
            let segEnd = cursorMs + segDur
            let baseLabel = seg.chapterName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Title \(seg.titleIndex)"
                : seg.chapterName.trimmingCharacters(in: .whitespacesAndNewlines)

            if mode == .includeInternal && seg.internalChapters.count > 1 {
                for (cIdx, ch) in seg.internalChapters.enumerated() {
                    let relStart = Int64((ch.startTimeSeconds * 1000.0).rounded())
                    let chStart = min(segEnd - 1, cursorMs + max(0, relStart))
                    let chEnd: Int64
                    if cIdx + 1 < seg.internalChapters.count {
                        let nextRel = Int64((seg.internalChapters[cIdx + 1].startTimeSeconds * 1000.0).rounded())
                        chEnd = min(segEnd, max(chStart + 1, cursorMs + nextRel))
                    } else {
                        chEnd = segEnd
                    }
                    let chTitle = cIdx == 0 ? baseLabel : "\(baseLabel) — \(ch.name)"
                    out += "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(chStart)\nEND=\(chEnd)\ntitle=\(escapeFFMeta(chTitle))\n"
                }
            } else {
                out += "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(cursorMs)\nEND=\(segEnd)\ntitle=\(escapeFFMeta(baseLabel))\n"
            }

            cursorMs = segEnd
        }

        return out
    }

    private nonisolated static func escapeFFMeta(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: "\\", with: "\\\\")
        s = s.replacingOccurrences(of: "=", with: "\\=")
        s = s.replacingOccurrences(of: ";", with: "\\;")
        s = s.replacingOccurrences(of: "#", with: "\\#")
        s = s.replacingOccurrences(of: "\n", with: " ")
        return s
    }

    private nonisolated static func exportSRTSidecars(srtTracks: [GeneratedSRTTrack], nextToOutputPath outputPath: String) {
        let outURL = URL(fileURLWithPath: outputPath)
        let dir = outURL.deletingLastPathComponent()
        let stem = outURL.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        for track in srtTracks {
            let suffix = srtTracks.count == 1 ? ".srt" : ".\(track.iso639_2Language).srt"
            let dest = dir.appendingPathComponent("\(stem)\(suffix)")
            try? fm.removeItem(at: dest)
            try? fm.copyItem(at: track.fileURL, to: dest)
        }
    }

    // MARK: - Dock Badge & Completion Notifications

    private func updateDockBadge() {
        let count = remainingCount
        NSApp.dockTile.badgeLabel = (isProcessing && count > 0) ? "\(count)" : nil
    }

    private func requestNotificationAuthorizationIfNeeded() {
        guard notifyOnComplete, Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func deliverCompletionAlert(completed: Int, failed: Int) {
        if playSoundOnComplete {
            NSSound(named: NSSound.Name("Glass"))?.play()
        }
        guard notifyOnComplete, Bundle.main.bundleIdentifier != nil else { return }

        let content = UNMutableNotificationContent()
        content.title = "VOBSmith Queue Complete"
        if failed == 0 {
            content.body = "Finished encoding \(completed) file\(completed == 1 ? "" : "s")."
        } else {
            content.body = "Finished with \(completed) completed and \(failed) failed."
        }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    // MARK: - Combined Multi-Clip Execution (Encode & Remux)

    private func runCombinedClipsJob(job: QueueJob, clips: [ClipRange], hbPath: String?) {
        guard let ffmpegPath = BinaryLocator.findFFmpeg() else {
            finishMergedJob(
                jobID: job.id,
                success: false,
                cancelled: false,
                errorMessage: "ffmpeg is required to combine clips into one file. Install it via Homebrew (brew install ffmpeg)."
            )
            return
        }

        let isRemux = job.isRemuxJob
        if !isRemux && hbPath == nil {
            finishMergedJob(jobID: job.id, success: false, cancelled: false, errorMessage: "HandBrakeCLI not found.")
            return
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VOBSmith-Clips-\(job.id.uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            finishMergedJob(jobID: job.id, success: false, cancelled: false, errorMessage: error.localizedDescription)
            return
        }

        let logBuffer = ThreadSafeLogBuffer()
        let ext = job.settings.effectiveContainer.fileExtension
        let totalCount = clips.count

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }

            var segmentURLs: [URL] = []
            var segmentDurationsMs: [Int64] = []

            for (clipIdx, clip) in clips.enumerated() {
                if self.isJobCancelled(job.id) {
                    self.finishMergedJob(jobID: job.id, success: false, cancelled: true, errorMessage: nil)
                    return
                }

                let segURL = tempDir.appendingPathComponent(String(format: "clip_%03d.%@", clipIdx, ext))
                let verb = isRemux ? "Remuxing" : "Encoding"
                self.updateJob(job.id) { j in
                    j.statusDetail = "\(verb) clip \(clipIdx + 1) of \(totalCount) (\(DVDChapter.formatTime(clip.startSeconds))–\(DVDChapter.formatTime(clip.endSeconds)))…"
                }

                if isRemux {
                    let ok = await self.runRemuxClipToFileAsync(
                        ffmpegPath: ffmpegPath,
                        job: job,
                        clip: clip,
                        outputPath: segURL.path,
                        clipIndex: clipIdx,
                        clipCount: totalCount,
                        logBuffer: logBuffer
                    )
                    if self.isJobCancelled(job.id) {
                        self.finishMergedJob(jobID: job.id, success: false, cancelled: true, errorMessage: nil)
                        return
                    }
                    guard ok else {
                        self.finishMergedJob(
                            jobID: job.id,
                            success: false,
                            cancelled: false,
                            errorMessage: "ffmpeg remux failed on clip \(clipIdx + 1) of \(totalCount)."
                        )
                        return
                    }
                } else if let hbPath {
                    let segJob = QueueJob(
                        id: UUID(),
                        dvdName: job.dvdName,
                        dvdDevicePath: job.dvdDevicePath,
                        sourceFilePath: job.sourceFilePath,
                        titleIndex: job.titleIndex,
                        titleDurationSeconds: clip.durationSeconds,
                        outputFilePath: segURL.path,
                        settings: job.settings,
                        effectiveDeinterlace: job.effectiveDeinterlace,
                        audioTrackNumber: job.audioTrackNumber,
                        allAudioTrackNumbers: job.allAudioTrackNumbers,
                        subtitleTracks: job.subtitleTracks,
                        clipStartSeconds: clip.startSeconds,
                        clipEndSeconds: clip.endSeconds,
                        allowOverwrite: true
                    )
                    let args = Self.buildHandBrakeArguments(for: segJob)
                    let (exitCode, reason) = await self.runSubprocessAsync(
                        executablePath: hbPath,
                        arguments: args,
                        jobID: job.id,
                        segmentIndex: clipIdx,
                        segmentCount: totalCount,
                        logBuffer: logBuffer
                    )
                    if self.isJobCancelled(job.id) {
                        self.finishMergedJob(jobID: job.id, success: false, cancelled: true, errorMessage: nil)
                        return
                    }
                    guard exitCode == 0 && reason == .exit else {
                        let lastLine = self.jobs.first(where: { $0.id == job.id })?.logTail
                            .split(separator: "\n").last.map(String.init)
                            ?? "HandBrakeCLI failed on clip \(clipIdx + 1) (exit \(exitCode))"
                        self.finishMergedJob(jobID: job.id, success: false, cancelled: false, errorMessage: lastLine)
                        return
                    }
                }

                let durMs = await Self.probeDurationMs(fileURL: segURL, fallbackSeconds: clip.durationSeconds)
                segmentURLs.append(segURL)
                segmentDurationsMs.append(durMs)
            }

            // Stage 2: Lossless concat + chapter markers via ffmpeg
            self.updateJob(job.id) { j in
                j.statusDetail = "Combining \(totalCount) clips & chapter markers…"
                j.progress = 0.98
            }

            let concatListURL = tempDir.appendingPathComponent("concat.txt")
            let concatText = segmentURLs.map { url -> String in
                let escaped = url.path.replacingOccurrences(of: "'", with: "'\\''")
                return "file '\(escaped)'"
            }.joined(separator: "\n") + "\n"

            var metaLines: [String] = [";FFMETADATA1"]
            var cursorMs: Int64 = 0
            for (idx, clip) in clips.enumerated() {
                let durMs = max(Int64(1), segmentDurationsMs[idx])
                let trimmed = clip.customName.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = trimmed.isEmpty ? "Clip \(idx + 1)" : trimmed
                metaLines.append("[CHAPTER]")
                metaLines.append("TIMEBASE=1/1000")
                metaLines.append("START=\(cursorMs)")
                metaLines.append("END=\(cursorMs + durMs)")
                metaLines.append("title=\(title)")
                cursorMs += durMs
            }
            let ffmetaURL = tempDir.appendingPathComponent("chapters.ffmeta")

            do {
                try concatText.write(to: concatListURL, atomically: true, encoding: .utf8)
                try (metaLines.joined(separator: "\n") + "\n").write(to: ffmetaURL, atomically: true, encoding: .utf8)
            } catch {
                self.finishMergedJob(jobID: job.id, success: false, cancelled: false, errorMessage: error.localizedDescription)
                return
            }

            let muxArgs = [
                "-y",
                "-f", "concat",
                "-safe", "0",
                "-i", concatListURL.path,
                "-i", ffmetaURL.path,
                "-map", "0",
                "-map_metadata", "1",
                "-map_chapters", "1",
                "-c", "copy",
                job.outputFilePath
            ]

            let (muxExit, muxReason) = await self.runSubprocessAsync(
                executablePath: ffmpegPath,
                arguments: muxArgs,
                jobID: job.id,
                segmentIndex: totalCount - 1,
                segmentCount: totalCount,
                logBuffer: logBuffer,
                parseHandBrakeProgress: false
            )

            if self.isJobCancelled(job.id) {
                try? FileManager.default.removeItem(atPath: job.outputFilePath)
                self.finishMergedJob(jobID: job.id, success: false, cancelled: true, errorMessage: nil)
                return
            }

            if muxExit == 0 && muxReason == .exit {
                self.finishMergedJob(jobID: job.id, success: true, cancelled: false, errorMessage: nil)
            } else {
                let lastLine = self.jobs.first(where: { $0.id == job.id })?.logTail
                    .split(separator: "\n").last.map(String.init)
                    ?? "ffmpeg concat failed (exit \(muxExit))"
                self.finishMergedJob(jobID: job.id, success: false, cancelled: false, errorMessage: lastLine)
            }
        }
    }

    private func runRemuxClipToFileAsync(
        ffmpegPath: String,
        job: QueueJob,
        clip: ClipRange,
        outputPath: String,
        clipIndex: Int,
        clipCount: Int,
        logBuffer: ThreadSafeLogBuffer
    ) async -> Bool {
        let clipStart = max(0, clip.startSeconds)
        let clipEnd = max(clipStart + 1, clip.endSeconds)
        let clipDur = max(1, clipEnd - clipStart)

        // Direct seekable MKV source path (MakeMKV remuxes)
        if let mkvPath = job.sourceFilePath {
            var args: [String] = [
                "-hide_banner",
                "-y",
                "-ss", String(format: "%.3f", clipStart),
                "-i", mkvPath,
                "-t", String(format: "%.3f", clipDur),
                "-avoid_negative_ts", "make_zero",
                "-map", "0:v",
                "-map", "0:a?"
            ]
            if job.settings.remuxIncludeSubtitles {
                args += ["-map", "0:s?"]
            }
            args += ["-c", "copy", "-f", "matroska", outputPath]
            let (exitCode, reason) = await self.runSubprocessAsync(
                executablePath: ffmpegPath,
                arguments: args,
                jobID: job.id,
                segmentIndex: clipIndex,
                segmentCount: clipCount,
                logBuffer: logBuffer,
                parseHandBrakeProgress: false
            )
            return exitCode == 0 && reason == .exit && !self.isJobCancelled(job.id)
        }

        var startCh: Int32 = 0
        var endCh: Int32 = 0
        var coarseBaseStart: Double = 0

        if !job.chapters.isEmpty {
            let leadStart = max(0, clipStart - 2.0)
            let trailEnd = clipEnd + 2.0
            var sIdx = 0
            for (idx, ch) in job.chapters.enumerated() {
                if ch.startTimeSeconds <= leadStart {
                    sIdx = idx
                } else {
                    break
                }
            }
            var eIdx = job.chapters.count - 1
            for (idx, ch) in job.chapters.enumerated() where idx >= sIdx {
                if ch.startTimeSeconds + ch.durationSeconds >= trailEnd {
                    eIdx = idx
                    break
                }
            }
            startCh = Int32(sIdx + 1)
            endCh = Int32(eIdx + 1)
            coarseBaseStart = job.chapters[sIdx].startTimeSeconds
        }

        var remuxInfo = vobsmith_remux_info_t()
        let infoStatus = job.dvdDevicePath.withCString { cPath in
            vobsmith_get_remux_info(cPath, Int32(job.titleIndex), startCh, endCh, &remuxInfo)
        }
        guard infoStatus == 0 else { return false }

        let relStart = max(0, clipStart - coarseBaseStart)

        var args: [String] = [
            "-hide_banner",
            "-y",
            "-fflags", "+genpts",
            "-analyzeduration", "100M",
            "-probesize", "100M",
            "-f", "mpeg",
            "-i", "pipe:0",
            "-ss", String(format: "%.3f", relStart),
            "-t", String(format: "%.3f", clipDur),
            "-avoid_negative_ts", "make_zero",
            "-map", "0:v",
            "-map", "0:a?"
        ]
        if job.settings.remuxIncludeSubtitles {
            args += ["-map", "0:s?"]
        }
        args += Self.remuxCodecArguments(from: remuxInfo, includeSubtitles: job.settings.remuxIncludeSubtitles)

        let audioLangs = Self.extractLangCodes(fromAudio: remuxInfo)
        for (i, iso3) in audioLangs.enumerated() where !iso3.isEmpty {
            args += ["-metadata:s:a:\(i)", "language=\(iso3)"]
        }
        if job.settings.remuxIncludeSubtitles {
            let subLangs = Self.extractLangCodes(fromSubtitles: remuxInfo)
            for (i, iso3) in subLangs.enumerated() where !iso3.isEmpty {
                args += ["-metadata:s:s:\(i)", "language=\(iso3)"]
            }
        }
        args += ["-f", "matroska", outputPath]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = args

        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            if let text = String(data: data, encoding: .utf8) {
                let tail = logBuffer.append(text)
                Task { @MainActor [weak self] in
                    self?.updateJob(job.id) { j in j.logTail = tail }
                }
            }
        }

        let streamCtx = RemuxStreamContext(writeFD: stdinPipe.fileHandleForWriting.fileDescriptor) { [weak self] frac in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let overall = (Double(clipIndex) + frac) / Double(max(1, clipCount)) * 0.95
                self.updateJob(job.id) { j in j.progress = overall }
            }
        }

        self.activeProcess = process
        self.activeRemuxContext = streamCtx

        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            self.activeProcess = nil
            self.activeRemuxContext = nil
            return false
        }

        let dvdPath = job.dvdDevicePath
        let titleIndex = Int32(job.titleIndex)

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let unmanaged = Unmanaged.passUnretained(streamCtx).toOpaque()
                let streamResult = dvdPath.withCString { cPath in
                    vobsmith_stream_title_chapters(
                        cPath,
                        titleIndex,
                        startCh,
                        endCh,
                        { userData, data, len, sectorsDone, totalSectors -> Int32 in
                            guard let userData, let data else { return 1 }
                            let ctx = Unmanaged<RemuxStreamContext>.fromOpaque(userData).takeUnretainedValue()
                            if ctx.isCancelled { return 1 }
                            if !ctx.writeAll(data: data, len: len) { return 1 }
                            ctx.reportProgress(sectorsDone: sectorsDone, totalSectors: totalSectors)
                            return 0
                        },
                        unmanaged
                    )
                }

                try? stdinPipe.fileHandleForWriting.close()
                process.waitUntilExit()
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                let exitCode = process.terminationStatus

                Task { @MainActor [weak self] in
                    self?.activeProcess = nil
                    self?.activeRemuxContext = nil
                    let ok = !streamCtx.isCancelled && (streamResult == 0 || streamResult == 1) && exitCode == 0
                    continuation.resume(returning: ok)
                }
            }
        }
    }

    private func runDirectMKVRemuxJob(ffmpegPath: String, mkvPath: String, job: QueueJob, tempDir: URL) {
        var seekStart: Double? = nil
        var durationLimit: Double? = nil
        var targetDuration = max(1.0, job.titleDurationSeconds)

        if job.hasCustomClipRange {
            let s = max(0, job.clipStartSeconds ?? 0)
            let e = max(s + 1, job.clipEndSeconds ?? job.titleDurationSeconds)
            seekStart = s
            durationLimit = e - s
            targetDuration = max(1.0, e - s)
        } else if (job.startChapter != nil || job.endChapter != nil), !job.chapters.isEmpty {
            let maxCh = job.chapters.count
            let sCh = max(1, min(job.startChapter ?? 1, maxCh))
            let eCh = max(sCh, min(job.endChapter ?? maxCh, maxCh))
            let startSec = job.chapters[sCh - 1].startTimeSeconds
            let endChapter = job.chapters[eCh - 1]
            let endSec = endChapter.startTimeSeconds + endChapter.durationSeconds
            if sCh > 1 || eCh < maxCh {
                seekStart = max(0, startSec)
                let dur = max(1.0, endSec - startSec)
                durationLimit = dur
                targetDuration = dur
            }
        }

        var ffmetaPath: String? = nil
        if job.settings.preserveChapters && !job.hasCustomClipRange {
            let metaText = Self.buildRemuxChaptersMetadata(
                chapters: job.chapters,
                startChapter: job.startChapter,
                endChapter: job.endChapter
            )
            if let metaText {
                let metaURL = tempDir.appendingPathComponent("chapters.ffmeta")
                if (try? metaText.write(to: metaURL, atomically: true, encoding: .utf8)) != nil {
                    ffmetaPath = metaURL.path
                }
            }
        }

        var args: [String] = ["-hide_banner", "-y"]
        if let seekStart, seekStart > 0.01 {
            args += ["-ss", String(format: "%.3f", seekStart)]
        }
        args += ["-i", mkvPath]
        if let ffmetaPath {
            args += ["-i", ffmetaPath, "-map_metadata", "1", "-map_chapters", "1"]
        }
        if let durationLimit {
            args += ["-t", String(format: "%.3f", durationLimit)]
        }
        args += ["-avoid_negative_ts", "make_zero", "-map", "0:v", "-map", "0:a?"]
        if job.settings.remuxIncludeSubtitles {
            args += ["-map", "0:s?"]
        }
        args += ["-c", "copy", "-f", "matroska", job.outputFilePath]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        let logBuffer = ThreadSafeLogBuffer()
        let timeRegex = try? NSRegularExpression(pattern: #"time=(\d+):(\d+):(\d+(?:\.\d+)?)"#)
        let expectedDuration = targetDuration

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            let tail = logBuffer.append(text)
            var parsedProgress: Double? = nil
            if let timeRegex {
                let ns = text as NSString
                let matches = timeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
                if let last = matches.last, last.numberOfRanges >= 4,
                   let h = Double(ns.substring(with: last.range(at: 1))),
                   let m = Double(ns.substring(with: last.range(at: 2))),
                   let s = Double(ns.substring(with: last.range(at: 3))) {
                    parsedProgress = min(0.99, (h * 3600 + m * 60 + s) / expectedDuration)
                }
            }
            Task { @MainActor [weak self] in
                guard let self, let idx = self.jobs.firstIndex(where: { $0.id == job.id }) else { return }
                self.jobs[idx].logTail = tail
                if let p = parsedProgress {
                    self.jobs[idx].progress = p
                    self.jobs[idx].statusDetail = "Remuxing MKV (\(Int((p * 100).rounded()))%)…"
                }
            }
        }

        self.activeProcess = process

        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? FileManager.default.removeItem(at: tempDir)
            self.activeProcess = nil
            self.activeJobID = nil
            if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[idx].status = .failed
                jobs[idx].statusDetail = nil
                jobs[idx].errorMessage = "Failed to launch ffmpeg: \(error.localizedDescription)"
                jobs[idx].completedAt = Date()
            }
            batchFailedCount += 1
            saveQueue()
            updateDockBadge()
            startNextIfNeeded()
            return
        }

        let jobID = job.id
        let outputPath = job.outputFilePath

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            process.waitUntilExit()
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let exitCode = process.terminationStatus
            try? FileManager.default.removeItem(at: tempDir)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeProcess = nil
                self.activeJobID = nil

                if let idx = self.jobs.firstIndex(where: { $0.id == jobID }) {
                    self.jobs[idx].statusDetail = nil
                    if self.jobs[idx].status == .cancelled {
                        try? FileManager.default.removeItem(atPath: outputPath)
                    } else if exitCode == 0 {
                        self.jobs[idx].status = .completed
                        self.jobs[idx].progress = 1.0
                        self.batchCompletedCount += 1
                    } else {
                        self.jobs[idx].status = .failed
                        self.jobs[idx].errorMessage = "ffmpeg remux failed (exit code \(exitCode))."
                        self.batchFailedCount += 1
                        try? FileManager.default.removeItem(atPath: outputPath)
                    }
                    self.jobs[idx].completedAt = Date()
                    self.jobs[idx].currentFPS = 0
                    self.jobs[idx].etaSeconds = 0
                }

                self.saveQueue()
                self.updateDockBadge()
                self.startNextIfNeeded()
            }
        }
    }

    // MARK: - Lossless Remux Execution

    private func runRemuxJob(job: QueueJob) {
        guard let ffmpegPath = BinaryLocator.findFFmpeg() else {
            if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[idx].status = .failed
                jobs[idx].statusDetail = nil
                jobs[idx].errorMessage = "ffmpeg is required for lossless remuxing. Install it via Homebrew (brew install ffmpeg)."
                jobs[idx].completedAt = Date()
            }
            batchFailedCount += 1
            activeJobID = nil
            saveQueue()
            updateDockBadge()
            startNextIfNeeded()
            return
        }

        if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[idx].statusDetail = "Preparing lossless remux…"
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VOBSmith-Remux-\(job.id.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Direct MKV remux path (MakeMKV MPEG-2 remuxes — fast seekable -c copy)
        if let mkvPath = job.sourceFilePath {
            runDirectMKVRemuxJob(ffmpegPath: ffmpegPath, mkvPath: mkvPath, job: job, tempDir: tempDir)
            return
        }

        var startCh = Int32(job.startChapter ?? 0)
        var endCh = Int32(job.endChapter ?? 0)
        var remuxTrimStart: Double? = nil
        var remuxTrimDuration: Double? = nil

        if job.hasCustomClipRange {
            let clipStart = max(0, job.clipStartSeconds ?? 0)
            let clipEnd = max(clipStart + 1, job.clipEndSeconds ?? job.titleDurationSeconds)
            var coarseBaseStart: Double = 0

            if !job.chapters.isEmpty {
                // Choose the tightest chapter span covering [clipStart - 2s, clipEnd + 2s]
                // so libdvdread skips unnecessary earlier/later chapters while preserving a lead-in GOP.
                let leadStart = max(0, clipStart - 2.0)
                let trailEnd = clipEnd + 2.0
                var sIdx = 0
                for (idx, ch) in job.chapters.enumerated() {
                    if ch.startTimeSeconds <= leadStart {
                        sIdx = idx
                    } else {
                        break
                    }
                }
                var eIdx = job.chapters.count - 1
                for (idx, ch) in job.chapters.enumerated() where idx >= sIdx {
                    if ch.startTimeSeconds + ch.durationSeconds >= trailEnd {
                        eIdx = idx
                        break
                    }
                }
                startCh = Int32(sIdx + 1)
                endCh = Int32(eIdx + 1)
                coarseBaseStart = job.chapters[sIdx].startTimeSeconds
            } else {
                startCh = 0
                endCh = 0
            }

            remuxTrimStart = max(0, clipStart - coarseBaseStart)
            remuxTrimDuration = max(1, clipEnd - clipStart)
        }

        var remuxInfo = vobsmith_remux_info_t()
        let infoStatus = job.dvdDevicePath.withCString { cPath in
            vobsmith_get_remux_info(cPath, Int32(job.titleIndex), startCh, endCh, &remuxInfo)
        }
        guard infoStatus == 0 else {
            try? FileManager.default.removeItem(at: tempDir)
            if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[idx].status = .failed
                jobs[idx].statusDetail = nil
                jobs[idx].errorMessage = "Could not open DVD title \(job.titleIndex) for remuxing."
                jobs[idx].completedAt = Date()
            }
            batchFailedCount += 1
            activeJobID = nil
            saveQueue()
            updateDockBadge()
            startNextIfNeeded()
            return
        }

        // Write optional chapter metadata (omitted for custom time clips).
        var ffmetaPath: String? = nil
        if job.settings.preserveChapters && !job.hasCustomClipRange {
            let metaText = Self.buildRemuxChaptersMetadata(
                chapters: job.chapters,
                startChapter: job.startChapter,
                endChapter: job.endChapter
            )
            if let metaText {
                let metaURL = tempDir.appendingPathComponent("chapters.ffmeta")
                if (try? metaText.write(to: metaURL, atomically: true, encoding: .utf8)) != nil {
                    ffmetaPath = metaURL.path
                }
            }
        }

        var args: [String] = [
            "-hide_banner",
            "-y",
            "-fflags", "+genpts",
            "-analyzeduration", "100M",
            "-probesize", "100M",
            "-f", "mpeg",
            "-i", "pipe:0"
        ]

        if let ffmetaPath {
            args += ["-i", ffmetaPath, "-map_metadata", "1"]
        }

        if let trimStart = remuxTrimStart, let trimDur = remuxTrimDuration {
            args += [
                "-ss", String(format: "%.3f", trimStart),
                "-t", String(format: "%.3f", trimDur),
                "-avoid_negative_ts", "make_zero"
            ]
        }

        args += ["-map", "0:v", "-map", "0:a?"]
        if job.settings.remuxIncludeSubtitles {
            args += ["-map", "0:s?"]
        }

        args += Self.remuxCodecArguments(from: remuxInfo, includeSubtitles: job.settings.remuxIncludeSubtitles)

        // Attach audio language tags from IFO.
        let audioLangs = Self.extractLangCodes(fromAudio: remuxInfo)
        for (i, iso3) in audioLangs.enumerated() where !iso3.isEmpty {
            args += ["-metadata:s:a:\(i)", "language=\(iso3)"]
        }

        // Attach subtitle language tags from IFO when keeping subtitles.
        if job.settings.remuxIncludeSubtitles {
            let subLangs = Self.extractLangCodes(fromSubtitles: remuxInfo)
            for (i, iso3) in subLangs.enumerated() where !iso3.isEmpty {
                args += ["-metadata:s:s:\(i)", "language=\(iso3)"]
            }
        }

        args += ["-f", "matroska", job.outputFilePath]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = args

        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        let logBuffer = ThreadSafeLogBuffer()
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            if let text = String(data: data, encoding: .utf8) {
                let tail = logBuffer.append(text)
                Task { @MainActor [weak self] in
                    guard let self, let idx = self.jobs.firstIndex(where: { $0.id == job.id }) else { return }
                    self.jobs[idx].logTail = tail
                }
            }
        }

        let streamCtx = RemuxStreamContext(writeFD: stdinPipe.fileHandleForWriting.fileDescriptor) { [weak self] frac in
            Task { @MainActor [weak self] in
                guard let self, let idx = self.jobs.firstIndex(where: { $0.id == job.id }) else { return }
                self.jobs[idx].progress = frac
                self.jobs[idx].statusDetail = "Remuxing streams (\(Int((frac * 100).rounded()))%)…"
            }
        }

        self.activeProcess = process
        self.activeRemuxContext = streamCtx

        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? FileManager.default.removeItem(at: tempDir)
            self.activeProcess = nil
            self.activeRemuxContext = nil
            self.activeJobID = nil
            if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
                jobs[idx].status = .failed
                jobs[idx].statusDetail = nil
                jobs[idx].errorMessage = "Failed to launch ffmpeg: \(error.localizedDescription)"
                jobs[idx].completedAt = Date()
            }
            batchFailedCount += 1
            saveQueue()
            updateDockBadge()
            startNextIfNeeded()
            return
        }

        let dvdPath = job.dvdDevicePath
        let titleIndex = Int32(job.titleIndex)
        let outputPath = job.outputFilePath
        let jobID = job.id

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let unmanaged = Unmanaged.passUnretained(streamCtx).toOpaque()
            let streamResult = dvdPath.withCString { cPath in
                vobsmith_stream_title_chapters(
                    cPath,
                    titleIndex,
                    startCh,
                    endCh,
                    { userData, data, len, sectorsDone, totalSectors -> Int32 in
                        guard let userData, let data else { return 1 }
                        let ctx = Unmanaged<RemuxStreamContext>.fromOpaque(userData).takeUnretainedValue()
                        if ctx.isCancelled { return 1 }
                        if !ctx.writeAll(data: data, len: len) { return 1 }
                        ctx.reportProgress(sectorsDone: sectorsDone, totalSectors: totalSectors)
                        return 0
                    },
                    unmanaged
                )
            }

            try? stdinPipe.fileHandleForWriting.close()
            process.waitUntilExit()
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let exitCode = process.terminationStatus
            try? FileManager.default.removeItem(at: tempDir)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeProcess = nil
                self.activeRemuxContext = nil
                self.activeJobID = nil

                if let idx = self.jobs.firstIndex(where: { $0.id == jobID }) {
                    self.jobs[idx].statusDetail = nil
                    let remuxSucceeded = (streamResult == 0 || (job.hasCustomClipRange && streamResult == 1)) && exitCode == 0
                    if self.jobs[idx].status == .cancelled || streamCtx.isCancelled {
                        self.jobs[idx].status = .cancelled
                        try? FileManager.default.removeItem(atPath: outputPath)
                    } else if remuxSucceeded {
                        self.jobs[idx].status = .completed
                        self.jobs[idx].progress = 1.0
                        self.batchCompletedCount += 1
                    } else {
                        self.jobs[idx].status = .failed
                        if streamResult < 0 {
                            self.jobs[idx].errorMessage = "Error reading DVD sectors from title \(titleIndex)."
                        } else {
                            self.jobs[idx].errorMessage = "ffmpeg remux failed (exit code \(exitCode))."
                        }
                        self.batchFailedCount += 1
                        try? FileManager.default.removeItem(atPath: outputPath)
                    }
                    self.jobs[idx].completedAt = Date()
                    self.jobs[idx].currentFPS = 0
                    self.jobs[idx].etaSeconds = 0
                }

                self.saveQueue()
                self.updateDockBadge()
                self.startNextIfNeeded()
            }
        }
    }

    nonisolated private static func buildRemuxChaptersMetadata(
        chapters: [DVDChapter],
        startChapter: Int?,
        endChapter: Int?
    ) -> String? {
        guard chapters.count > 1 else { return nil }
        let s = max(1, min(startChapter ?? 1, chapters.count))
        let e = max(s, min(endChapter ?? chapters.count, chapters.count))
        guard e > s else { return nil } // Single chapter doesn't need chapter markers

        let slice = Array(chapters[(s - 1)...(e - 1)])
        let baseStart = slice.first?.startTimeSeconds ?? 0

        var lines: [String] = [";FFMETADATA1"]
        for (offset, ch) in slice.enumerated() {
            let relStartMs = max(0, Int(((ch.startTimeSeconds - baseStart) * 1000.0).rounded()))
            let relEndMs = max(relStartMs + 1, Int(((ch.startTimeSeconds + ch.durationSeconds - baseStart) * 1000.0).rounded()))
            let title = ch.name.isEmpty ? "Chapter \(offset + 1)" : ch.name
            lines.append("[CHAPTER]")
            lines.append("TIMEBASE=1/1000")
            lines.append("START=\(relStartMs)")
            lines.append("END=\(relEndMs)")
            lines.append("title=\(title)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    nonisolated private static func iso639_1To2(_ code: String) -> String {
        switch code.lowercased() {
        case "en": return "eng"
        case "fr": return "fra"
        case "de": return "deu"
        case "es": return "spa"
        case "pt": return "por"
        case "it": return "ita"
        case "ja": return "jpn"
        case "zh": return "zho"
        case "ko": return "kor"
        case "ru": return "rus"
        case "nl": return "nld"
        case "sv": return "swe"
        case "da": return "dan"
        case "no": return "nor"
        case "fi": return "fin"
        case "pl": return "pol"
        case "cs": return "ces"
        case "hu": return "hun"
        case "tr": return "tur"
        case "el": return "ell"
        case "he": return "heb"
        case "ar": return "ara"
        case "th": return "tha"
        default: return ""
        }
    }

    nonisolated private static func remuxCodecArguments(from info: vobsmith_remux_info_t, includeSubtitles: Bool) -> [String] {
        var args: [String] = ["-c:v", "copy", "-c:a", "copy"]
        if includeSubtitles {
            args += ["-c:s", "copy"]
        }
        let count = Int(min(max(0, info.audio_count), 8))
        let isLPCM: [Int32] = withUnsafeBytes(of: info.audio_is_lpcm) { raw in
            let ptr = raw.bindMemory(to: Int32.self)
            return (0..<count).map { ptr[$0] }
        }
        let bitDepths: [Int32] = withUnsafeBytes(of: info.audio_bit_depth) { raw in
            let ptr = raw.bindMemory(to: Int32.self)
            return (0..<count).map { ptr[$0] }
        }
        for i in 0..<count where isLPCM[i] != 0 {
            let pcmCodec = bitDepths[i] >= 20 ? "pcm_s24le" : "pcm_s16le"
            args += ["-c:a:\(i)", pcmCodec]
        }
        return args
    }

    nonisolated private static func extractLangCodes(fromAudio info: vobsmith_remux_info_t) -> [String] {
        let count = Int(min(max(0, info.audio_count), 8))
        return withUnsafeBytes(of: info.audio_langs) { raw in
            (0..<count).map { i in
                let b0 = raw[i * 4]
                let b1 = raw[i * 4 + 1]
                guard b0 != 0, b1 != 0 else { return "" }
                let str = String(bytes: [b0, b1], encoding: .ascii) ?? ""
                return iso639_1To2(str)
            }
        }
    }

    nonisolated private static func extractLangCodes(fromSubtitles info: vobsmith_remux_info_t) -> [String] {
        let count = Int(min(max(0, info.subtitle_count), 32))
        return withUnsafeBytes(of: info.subtitle_langs) { raw in
            (0..<count).map { i in
                let b0 = raw[i * 4]
                let b1 = raw[i * 4 + 1]
                guard b0 != 0, b1 != 0 else { return "" }
                let str = String(bytes: [b0, b1], encoding: .ascii) ?? ""
                return iso639_1To2(str)
            }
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
