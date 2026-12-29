import SwiftUI

@MainActor
private final class MergeSheetState: ObservableObject {
    @Published var outputName: String
    @Published var segments: [MergeSegment]
    @Published var chapterMode: MergeChapterMode = .perTitle
    @Published var normalizeFrameRate: Bool

    init(dvd: DVDSource, titles: [DVDTitle]) {
        self.outputName = dvd.displayName
        let built: [MergeSegment] = titles.map { t in
            let trimmed = t.customOutputName.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = trimmed.isEmpty ? "Title \(t.index)" : trimmed
            return MergeSegment(
                titleIndex: t.index,
                sourceFilePath: t.sourceFilePath,
                chapterName: label,
                durationSeconds: t.durationSeconds,
                effectiveDeinterlace: t.deinterlaceOverride ?? dvd.settings.deinterlaceMode,
                audioTrackNumber: t.effectiveAudioTrackNumber,
                subtitleTracks: t.subtitleTracks,
                internalChapters: t.displayChapters,
                aspectRatioLabel: t.aspectRatioLabel,
                frameRate: t.frameRate
            )
        }
        self.segments = built
        let hasMixedDeint = built.contains { $0.effectiveDeinterlace != .off }
            && built.contains { $0.effectiveDeinterlace == .off }
        // Default CFR normalization ON for MP4 when mixed frame rates are detected.
        self.normalizeFrameRate = hasMixedDeint && (dvd.settings.container == .mp4)
    }

    var totalDurationSeconds: Double {
        segments.reduce(0) { $0 + $1.durationSeconds }
    }

    var hasMixedInterlaceModes: Bool {
        let hasBob = segments.contains { $0.effectiveDeinterlace != .off }
        let hasProg = segments.contains { $0.effectiveDeinterlace == .off }
        return hasBob && hasProg
    }

    var hasMixedAspectRatios: Bool {
        Set(segments.map(\.aspectRatioLabel)).count > 1
    }

    var hasMixedSilentAndAudio: Bool {
        let hasAudio = segments.contains { $0.audioTrackNumber != nil }
        let hasSilent = segments.contains { $0.audioTrackNumber == nil }
        return hasAudio && hasSilent
    }

    var normalizedRateLabel: String {
        let hasPAL = segments.contains { abs($0.frameRate - 25.0) < 0.5 }
        return hasPAL ? "50 fps" : "59.94 fps"
    }
}

struct MergeTitlesWindowHost: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let dvdID = appState.mergeSessionDVDID,
           let dvd = appState.sources.first(where: { $0.id == dvdID }),
           appState.mergeSessionTitles.count >= 2 {
            MergeTitlesSheet(
                dvd: dvd,
                titles: appState.mergeSessionTitles,
                onDismiss: { dismiss() }
            )
            .id(appState.mergeSessionID)
        } else {
            ContentUnavailableView(
                "No Titles Selected to Merge",
                systemImage: "film.stack",
                description: Text("Select 2 or more titles in the main window and click \"Merge Selected into One File…\".")
            )
            .frame(minWidth: 480, minHeight: 320)
        }
    }
}

struct MergeTitlesSheet: View {
    @EnvironmentObject var appState: AppState
    let dvd: DVDSource
    let onDismiss: () -> Void

    @StateObject private var state: MergeSheetState

    init(dvd: DVDSource, titles: [DVDTitle], onDismiss: @escaping () -> Void) {
        self.dvd = dvd
        self.onDismiss = onDismiss
        _state = StateObject(wrappedValue: MergeSheetState(dvd: dvd, titles: titles))
    }

    private var ffmpegAvailable: Bool {
        BinaryLocator.findFFmpeg() != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Merge Titles into Single File")
                        .font(.headline)
                    Text("\(state.segments.count) titles • Total duration \(DVDChapter.formatTime(state.totalDurationSeconds))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(dvd.settings.encoderSummaryBadge)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            Form {
                Section("Output") {
                    TextField(
                        "Filename",
                        text: $state.outputName,
                        prompt: Text(dvd.displayName)
                    )

                    Picker("Chapters", selection: $state.chapterMode) {
                        ForEach(MergeChapterMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    if state.hasMixedInterlaceModes {
                        Toggle(
                            "Match Frame Rate (\(state.normalizedRateLabel) CFR)",
                            isOn: $state.normalizeFrameRate
                        )
                    }
                }
            }
            .formStyle(.grouped)
            .frame(height: state.hasMixedInterlaceModes ? 175 : 140)

            // Compatibility warnings
            if !ffmpegAvailable || state.hasMixedInterlaceModes || state.hasMixedAspectRatios {
                VStack(alignment: .leading, spacing: 6) {
                    if !ffmpegAvailable {
                        Label(
                            "ffmpeg is required to stitch merged titles (`brew install ffmpeg`).",
                            systemImage: "xmark.octagon.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.red)
                    }
                    if state.hasMixedInterlaceModes {
                        Label(
                            state.normalizeFrameRate
                                ? "Mixed interlaced & progressive titles detected — all segments will be encoded at \(state.normalizedRateLabel) CFR for smooth playback."
                                : "Mixed interlaced (2× bob) & progressive titles detected. MKV handles variable frame rates cleanly; enable Match Frame Rate for maximum MP4/player compatibility.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                    if state.hasMixedAspectRatios {
                        Label(
                            "Selected titles have mixed aspect ratios (\(Set(state.segments.map(\.aspectRatioLabel)).sorted().joined(separator: ", "))). Some players may not switch aspect ratio mid-file.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.45))
            }

            Divider()

            // Reorderable title list
            HStack {
                Text("Order & Chapter Names")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("Drag rows to reorder")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 6)

            List {
                ForEach(Array(state.segments.enumerated()), id: \.element.id) { idx, seg in
                    HStack(spacing: 10) {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption)
                            .foregroundStyle(.tertiary)

                        Text("\(idx + 1).")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 22, alignment: .trailing)

                        Text("T\(seg.titleIndex)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))

                        TextField(
                            "Chapter name",
                            text: Binding(
                                get: {
                                    state.segments.first(where: { $0.id == seg.id })?.chapterName ?? seg.chapterName
                                },
                                set: { newName in
                                    if let i = state.segments.firstIndex(where: { $0.id == seg.id }) {
                                        state.segments[i].chapterName = newName
                                    }
                                }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.callout)

                        Text(DVDChapter.formatTime(seg.durationSeconds))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)

                        Text(seg.effectiveDeinterlace.shortLabel)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                (seg.effectiveDeinterlace == .off ? Color.green : Color.orange).opacity(0.16),
                                in: Capsule()
                            )
                            .foregroundStyle(seg.effectiveDeinterlace == .off ? .green : .orange)
                            .frame(width: 60)

                        Button {
                            state.segments.removeAll { $0.id == seg.id }
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .disabled(state.segments.count <= 2)
                        .help("Remove from merge")
                    }
                    .padding(.vertical, 2)
                }
                .onMove { source, destination in
                    state.segments.move(fromOffsets: source, toOffset: destination)
                }
            }
            .listStyle(.inset)

            Divider()

            // Footer actions
            HStack {
                Text("Output: \(DVDTitle.sanitizeFilename(state.outputName.isEmpty ? dvd.displayName : state.outputName)).\(dvd.settings.container.fileExtension)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Cancel") {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    let config = MergeConfig(
                        segments: state.segments,
                        chapterMode: state.chapterMode,
                        normalizeFrameRate: state.normalizeFrameRate
                    )
                    let finalName = state.outputName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let queued = appState.enqueueMergedTitles(
                        config: config,
                        outputBaseName: finalName.isEmpty ? dvd.displayName : finalName,
                        for: dvd.id
                    )
                    if queued {
                        onDismiss()
                    }
                } label: {
                    Label("Queue Merged File", systemImage: "film.stack.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(state.segments.count < 2 || !ffmpegAvailable)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 560, idealWidth: 700, maxWidth: .infinity, minHeight: 460, idealHeight: 660, maxHeight: .infinity)
    }
}
