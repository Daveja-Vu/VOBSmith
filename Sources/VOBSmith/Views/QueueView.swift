import SwiftUI
import AppKit

@MainActor
private final class QueueViewState: ObservableObject {
    @Published var inspectedLogJob: QueueJob?
}

struct QueueView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var queueManager: EncodeQueueManager
    @StateObject private var viewState = QueueViewState()

    var body: some View {
        VStack(spacing: 0) {
            // Queue Toolbar Header
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Encode Queue")
                        .font(.headline)
                    Text("\(queueManager.queuedCount) queued • \(queueManager.completedCount) completed • \(queueManager.jobs.count) total")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle("Auto-Start", isOn: Binding(
                    get: { appState.defaultSettings.autoStartQueue },
                    set: { newVal in
                        appState.defaultSettings.autoStartQueue = newVal
                        appState.saveDefaultSettings()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("Automatically start encoding as soon as titles are added to the queue")

                if queueManager.isProcessing {
                    if queueManager.isPaused {
                        Button {
                            queueManager.startQueue()
                        } label: {
                            Label("Resume", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button {
                            queueManager.pauseQueue()
                        } label: {
                            Label("Pause", systemImage: "pause.fill")
                        }
                        .buttonStyle(.bordered)
                    }

                    Button("Cancel Active", role: .destructive) {
                        queueManager.cancelActiveJob()
                    }
                    .buttonStyle(.bordered)
                } else if queueManager.queuedCount > 0 {
                    Button {
                        queueManager.startQueue()
                    } label: {
                        Label("Start Queue", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button("Clear Finished") {
                    queueManager.clearFinishedJobs()
                }
                .disabled(queueManager.jobs.allSatisfy { $0.status != .completed && $0.status != .cancelled })

                Button("Clear All") {
                    queueManager.clearAllJobs()
                }
                .disabled(queueManager.jobs.allSatisfy { $0.status == .encoding })
                .help("Remove all queued, completed, failed, and cancelled jobs")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            if queueManager.isProcessing && queueManager.batchTotalCount > 1 {
                HStack(spacing: 10) {
                    Text("Batch Progress")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ProgressView(value: queueManager.overallBatchProgress)
                        .progressViewStyle(.linear)
                    Text("\(queueManager.batchCompletedCount)/\(queueManager.batchTotalCount) • \(Int((queueManager.overallBatchProgress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.35))
            }

            Divider()

            if queueManager.jobs.isEmpty {
                ContentUnavailableView(
                    "Queue is Empty",
                    systemImage: "tray",
                    description: Text("Select titles from a loaded DVD and click \"Queue Selected Titles\" below the title list.")
                )
            } else {
                List {
                    ForEach(queueManager.jobs) { job in
                        QueueJobRow(
                            job: job,
                            isQueuePaused: queueManager.isPaused,
                            onShowLog: { viewState.inspectedLogJob = job },
                            onRetry: { queueManager.retryJob(job.id, autoStart: appState.defaultSettings.autoStartQueue) },
                            onRemove: { queueManager.removeJob(job.id) },
                            onMoveUp: { queueManager.moveJobUp(job.id) },
                            onMoveDown: { queueManager.moveJobDown(job.id) },
                            onMoveToTop: { queueManager.moveJobToTop(job.id) }
                        )
                    }
                    .onMove { source, destination in
                        queueManager.moveJobs(from: source, to: destination)
                    }
                }
                .listStyle(.inset)
            }
        }
        .sheet(item: $viewState.inspectedLogJob) { job in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("HandBrakeCLI Log — \(job.outputFilename)")
                        .font(.headline)
                    Spacer()
                    Button("Done") {
                        viewState.inspectedLogJob = nil
                    }
                }
                ScrollView {
                    Text(job.logTail.isEmpty ? "(No log output captured yet)" : job.logTail)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            }
            .padding(16)
            .frame(minWidth: 620, minHeight: 380)
        }
    }
}

private struct QueueJobRow: View {
    let job: QueueJob
    let isQueuePaused: Bool
    let onShowLog: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onMoveToTop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "line.3.horizontal")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .help("Drag to reorder queue")

                statusIcon

                VStack(alignment: .leading, spacing: 2) {
                    Text(job.outputFilename)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if let merge = job.mergeConfig {
                        Text("\(job.dvdName) • \(merge.segments.count) titles merged • \(job.settings.encoderSummaryBadge) • \(job.settings.qualityShortLabel) • \(job.settings.audioCodec.displayName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if job.isRemuxJob {
                        let rangeLabel: String = {
                            if let clips = job.combinedClips, clips.count > 1 {
                                return " • \(clips.count) clips combined"
                            }
                            if job.hasCustomClipRange {
                                let s = DVDChapter.formatTime(job.clipStartSeconds ?? 0)
                                let e = DVDChapter.formatTime(job.clipEndSeconds ?? job.titleDurationSeconds)
                                return " • \(s)–\(e)"
                            }
                            if let s = job.startChapter, let e = job.endChapter {
                                return s == e ? " • Ch \(s)" : " • Ch \(s)–\(e)"
                            }
                            return ""
                        }()
                        let subLabel = job.settings.remuxIncludeSubtitles ? " • +Subtitles" : " • No Subtitles"
                        Text("\(job.dvdName) • Title \(job.titleIndex)\(rangeLabel) • Lossless Remux (MKV)\(subLabel)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        let rangeLabel: String = {
                            if let clips = job.combinedClips, clips.count > 1 {
                                return " • \(clips.count) clips combined"
                            }
                            if job.hasCustomClipRange {
                                let s = DVDChapter.formatTime(job.clipStartSeconds ?? 0)
                                let e = DVDChapter.formatTime(job.clipEndSeconds ?? job.titleDurationSeconds)
                                return " • \(s)–\(e)"
                            }
                            if let s = job.startChapter, let e = job.endChapter {
                                return s == e ? " • Ch \(s)" : " • Ch \(s)–\(e)"
                            }
                            return ""
                        }()
                        Text("\(job.dvdName) • Title \(job.titleIndex)\(rangeLabel) • \(job.settings.encoderSummaryBadge) • \(job.settings.qualityShortLabel) • \(job.effectiveDeinterlace.shortLabel) • \(job.settings.audioCodec.displayName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if job.status == .completed {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: job.outputFilePath)])
                    } label: {
                        Label("Reveal", systemImage: "folder")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if job.status.isTerminal {
                    Button(job.status == .completed ? "Re-queue" : "Retry") {
                        onRetry()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    onShowLog()
                } label: {
                    Image(systemName: "doc.text")
                }
                .buttonStyle(.borderless)
                .help("View HandBrakeCLI log")

                Button(role: .destructive) {
                    onRemove()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove from queue")
            }

            if job.status == .encoding {
                if isQueuePaused {
                    HStack(spacing: 8) {
                        Image(systemName: "pause.circle.fill")
                            .foregroundStyle(.orange)
                        Text("Paused at \(Int((job.progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else if let detail = job.statusDetail {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if job.isMergedJob || job.isRemuxJob || job.isCombinedClipsJob {
                            HStack(spacing: 10) {
                                ProgressView(value: job.progress)
                                    .progressViewStyle(.linear)
                                Text("\(Int((job.progress * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 38, alignment: .trailing)
                                if job.currentFPS > 0 {
                                    Text("\(String(format: "%.1f", job.currentFPS)) fps")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 64, alignment: .trailing)
                                }
                            }
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        ProgressView(value: job.progress)
                            .progressViewStyle(.linear)
                        Text("\(Int((job.progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .frame(width: 38, alignment: .trailing)
                        Text("\(String(format: "%.1f", job.currentFPS)) fps")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 64, alignment: .trailing)
                        Text("ETA \(job.formattedETA)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 82, alignment: .trailing)
                    }
                }
            } else if let err = job.errorMessage, job.status == .failed {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            if job.status == .queued {
                Button("Move to Top of Queue") { onMoveToTop() }
                Button("Move Up") { onMoveUp() }
                Button("Move Down") { onMoveDown() }
                Divider()
            }
            if job.status.isTerminal {
                Button(job.status == .completed ? "Re-queue Job" : "Retry Job") { onRetry() }
            }
            Button("View HandBrakeCLI Log") { onShowLog() }
            Divider()
            Button("Remove from Queue", role: .destructive) { onRemove() }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch job.status {
        case .queued:
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
        case .encoding:
            ProgressView()
                .controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "slash.circle")
                .foregroundStyle(.orange)
        }
    }
}
