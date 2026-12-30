import SwiftUI

@MainActor
private final class DebouncedTextDraftState: ObservableObject {
    @Published var text: String = ""
    var activeItemID: UUID?
    var commitTask: Task<Void, Never>?
    var commitAction: ((String) -> Void)?

    func syncIfNeeded(itemID: UUID, committed: String, onCommit: @escaping (String) -> Void) {
        if activeItemID != itemID {
            // Flush previous item's pending edit before switching.
            flush()
            activeItemID = itemID
            text = committed
        } else if commitTask == nil && text != committed {
            text = committed
        }
        commitAction = onCommit
    }

    func scheduleCommit() {
        commitTask?.cancel()
        let pendingText = text
        commitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            self.commitTask = nil
            self.commitAction?(pendingText)
        }
    }

    func flush() {
        commitTask?.cancel()
        commitTask = nil
        commitAction?(text)
    }
}

private struct DebouncedTextField: View {
    @EnvironmentObject var appState: AppState
    let commitKey: String
    let label: String
    let itemID: UUID
    let prompt: String
    @Binding var committedText: String
    @StateObject private var draft = DebouncedTextDraftState()

    var body: some View {
        TextField(
            label,
            text: $draft.text,
            prompt: Text(prompt)
        )
        .onAppear {
            syncAndRegister()
        }
        .onChange(of: itemID) { _, _ in
            syncAndRegister()
        }
        .onChange(of: committedText) { _, newValue in
            if draft.commitTask == nil && draft.text != newValue {
                draft.text = newValue
            }
        }
        .onChange(of: draft.text) { _, newValue in
            guard newValue != committedText else { return }
            draft.scheduleCommit()
        }
        .onSubmit {
            draft.flush()
        }
        .onDisappear {
            draft.flush()
            appState.pendingTextFieldCommits.removeValue(forKey: commitKey)
        }
    }

    private func syncAndRegister() {
        let binding = $committedText
        draft.syncIfNeeded(itemID: itemID, committed: committedText) { newText in
            if binding.wrappedValue != newText {
                binding.wrappedValue = newText
            }
        }
        appState.pendingTextFieldCommits[commitKey] = { [weak draft] in
            draft?.flush()
        }
    }
}

@MainActor
private final class EncodePanelDisclosureState: ObservableObject {
    @Published var isVideoExpanded: Bool = false
    @Published var isFormatAndTracksExpanded: Bool = false
}

struct EncodeSettingsPanel: View {
    @EnvironmentObject var appState: AppState
    @Binding var dvd: DVDSource
    var selectedTitle: Binding<DVDTitle>?
    @StateObject private var disclosure = EncodePanelDisclosureState()

    private let bitrateOptions = [128, 160, 192, 256, 320]

    var body: some View {
        Form {
            if let titleBinding = selectedTitle {
                selectedTitleSection(title: titleBinding)
            }

            if dvd.settings.processingMode == .remux {
                remuxSection
            } else {
                videoSection
                formatAndTracksSection
            }
            outputSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func selectedTitleSection(title: Binding<DVDTitle>) -> some View {
        let t = title.wrappedValue
        let isRemux = dvd.settings.processingMode == .remux
        Section {
            DebouncedTextField(
                commitKey: "outputName",
                label: "Output Name",
                itemID: t.id,
                prompt: String(format: "%@ - Title %02d", dvd.displayName, t.index),
                committedText: title.customOutputName
            )

            if !isRemux {
                Picker("Deinterlace", selection: Binding<DeinterlaceMode?>(
                    get: { title.wrappedValue.deinterlaceOverride },
                    set: { newMode in
                        title.wrappedValue.deinterlaceOverride = newMode
                        let effective = newMode ?? dvd.settings.deinterlaceMode
                        appState.player.setDeinterlacePreview(effective != .off)
                    }
                )) {
                    Text("DVD Default (\(dvd.settings.deinterlaceMode.shortLabel))")
                        .tag(Optional<DeinterlaceMode>.none)
                    Divider()
                    ForEach(DeinterlaceMode.allCases) { mode in
                        Text(mode.displayName).tag(Optional(mode))
                    }
                }

                if t.audioTracks.isEmpty {
                    LabeledContent("Audio Track", value: "None")
                } else if t.audioTracks.count == 1, let only = t.audioTracks.first {
                    LabeledContent("Audio Track") {
                        Text(only.displayLabel)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Picker("Audio Track", selection: Binding<Int>(
                        get: { t.effectiveAudioTrackNumber ?? t.audioTracks.first?.trackNumber ?? 1 },
                        set: { newTrack in
                            title.wrappedValue.selectedAudioTrackNumber = newTrack
                            appState.player.setAudioTrack(newTrack)
                        }
                    )) {
                        ForEach(t.audioTracks) { track in
                            Text(track.displayLabel).tag(track.trackNumber)
                        }
                    }
                }
            }

            if appState.sceneDetectionTitleID == t.id {
                LabeledContent("Scene Detection") {
                    HStack(spacing: 8) {
                        ProgressView(value: appState.sceneDetectionProgress)
                            .progressViewStyle(.linear)
                            .frame(width: 110)
                        Text("\(Int((appState.sceneDetectionProgress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button("Cancel") {
                            appState.cancelSceneDetection()
                        }
                        .controlSize(.small)
                    }
                }
            } else {
                LabeledContent("Scene Detection") {
                    Menu {
                        Section("Split at fades to black / black frame gaps") {
                            Button("Black Frames (≥ 0.25s)") {
                                appState.startSceneDetection(for: t, in: dvd, mode: .blackFrames(minDuration: 0.25))
                            }
                            Button("Black Frames (≥ 0.5s)") {
                                appState.startSceneDetection(for: t, in: dvd, mode: .blackFrames(minDuration: 0.5))
                            }
                            Button("Black Frames (≥ 1.0s)") {
                                appState.startSceneDetection(for: t, in: dvd, mode: .blackFrames(minDuration: 1.0))
                            }
                            Button("Black Frames (≥ 2.0s)") {
                                appState.startSceneDetection(for: t, in: dvd, mode: .blackFrames(minDuration: 2.0))
                            }
                        }
                        Section("Require overlapping audio silence") {
                            Button("Black Frames + Audio Silence (≥ 0.25s)") {
                                appState.startSceneDetection(for: t, in: dvd, mode: .blackFramesAndSilence(minDuration: 0.25))
                            }
                            Button("Black Frames + Audio Silence (≥ 0.5s)") {
                                appState.startSceneDetection(for: t, in: dvd, mode: .blackFramesAndSilence(minDuration: 0.5))
                            }
                        }
                    } label: {
                        Label("Detect Scenes…", systemImage: "wand.and.stars")
                            .font(.callout)
                            .padding(.vertical, 2)
                            .padding(.horizontal, 4)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(dvd.isScanning || appState.sceneDetectionTitleID != nil)
                    .help("Scan for fades to black / black frame gaps via ffmpeg and create editable clips")
                }
            }

            if t.hasAnyClips {
                if t.hasCustomClipRange {
                    let isEditingExisting = appState.editingClipID != nil
                    LabeledContent(isEditingExisting ? "Editing Clip" : "Active Clip") {
                        HStack(spacing: 8) {
                            Text("\(DVDChapter.formatTime(t.effectiveClipStart)) – \(DVDChapter.formatTime(t.effectiveClipEnd)) (\(DVDChapter.formatTime(t.effectiveClipDuration)))")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.orange)
                            Button(isEditingExisting ? "Update Clip" : "Add Clip") {
                                if isEditingExisting {
                                    appState.commitEditingClip(in: t.id, dvdID: dvd.id)
                                } else {
                                    let start = t.effectiveClipStart
                                    let end = t.effectiveClipEnd
                                    guard end > start + 0.25 else { return }
                                    let nextColor = (title.wrappedValue.savedClips.map(\.colorIndex).max() ?? -1) + 1
                                    title.wrappedValue.savedClips.append(ClipRange(startSeconds: start, endSeconds: end, colorIndex: nextColor))
                                    title.wrappedValue.savedClips.sort { $0.startSeconds < $1.startSeconds }
                                    title.wrappedValue.clipStartSeconds = nil
                                    title.wrappedValue.clipEndSeconds = nil
                                }
                            }
                            .controlSize(.small)
                            Button(isEditingExisting ? "Cancel" : "Clear") {
                                appState.cancelEditingClip(in: t.id, dvdID: dvd.id)
                            }
                            .controlSize(.small)
                        }
                    }
                }

                if !t.savedClips.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Saved Clips (\(t.savedClips.count))")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear All Clips") {
                                title.wrappedValue.savedClips.removeAll()
                                if appState.editingClipID != nil {
                                    appState.cancelEditingClip(in: t.id, dvdID: dvd.id)
                                }
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }

                        Text("Click time to preview clip • Pencil: edit In/Out • Scissors: split at playhead • Link: merge with next")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)

                        ForEach(Array(t.savedClips.enumerated()), id: \.element.id) { idx, clip in
                            SavedClipRow(
                                clip: clip,
                                index: idx,
                                isLast: idx + 1 >= t.savedClips.count,
                                isBeingEdited: appState.editingClipID == clip.id,
                                player: appState.player,
                                prompt: String(format: "%@ - Clip %02d", t.effectiveOutputBaseName(dvdName: dvd.displayName), idx + 1),
                                nameBinding: Binding<String>(
                                    get: {
                                        title.wrappedValue.savedClips.first(where: { $0.id == clip.id })?.customName ?? ""
                                    },
                                    set: { newVal in
                                        if let cIdx = title.wrappedValue.savedClips.firstIndex(where: { $0.id == clip.id }) {
                                            title.wrappedValue.savedClips[cIdx].customName = newVal
                                        }
                                    }
                                ),
                                onToggleEdit: {
                                    if appState.editingClipID == clip.id {
                                        appState.cancelEditingClip(in: t.id, dvdID: dvd.id)
                                    } else {
                                        appState.beginEditingClip(clip, in: t.id, dvdID: dvd.id)
                                    }
                                },
                                onSplitAtPlayhead: {
                                    appState.splitClipAtPlayhead(clipID: clip.id, in: t.id, dvdID: dvd.id)
                                },
                                onMergeWithNext: {
                                    appState.mergeClipWithNext(clipID: clip.id, in: t.id, dvdID: dvd.id)
                                },
                                onDelete: {
                                    if appState.editingClipID == clip.id {
                                        appState.cancelEditingClip(in: t.id, dvdID: dvd.id)
                                    }
                                    title.wrappedValue.savedClips.removeAll { $0.id == clip.id }
                                }
                            )
                        }
                    }
                }

                if t.allClipsForQueue.count > 1 {
                    Toggle("Combine Clips into One File (with Chapters)", isOn: title.combineClipsIntoSingleFile)
                }
            } else if t.chapters.count > 1 {
                let maxCh = t.chapters.count
                let curStart = t.startChapter ?? 1
                let curEnd = t.endChapter ?? maxCh
                LabeledContent("Chapter Range") {
                    HStack(spacing: 6) {
                        Picker("Start", selection: Binding<Int>(
                            get: { curStart },
                            set: { newStart in
                                title.wrappedValue.startChapter = (newStart == 1 && curEnd == maxCh) ? nil : newStart
                                if let e = title.wrappedValue.endChapter, e < newStart {
                                    title.wrappedValue.endChapter = newStart
                                }
                            }
                        )) {
                            ForEach(1...maxCh, id: \.self) { n in
                                Text("Ch \(n)").tag(n)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 82)

                        Text("to")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Picker("End", selection: Binding<Int>(
                            get: { curEnd },
                            set: { newEnd in
                                let clampedEnd = max(newEnd, curStart)
                                title.wrappedValue.endChapter = (curStart == 1 && clampedEnd == maxCh) ? nil : clampedEnd
                            }
                        )) {
                            ForEach(curStart...maxCh, id: \.self) { n in
                                Text("Ch \(n)").tag(n)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 82)
                    }
                }

                Toggle("Split into Individual File per Chapter", isOn: title.splitByChapter)
            }

            let clipCount = t.allClipsForQueue.count
            let chapterCount = (!t.hasAnyClips && t.splitByChapter && t.chapters.count > 1)
                ? max(1, (t.endChapter ?? t.chapters.count) - (t.startChapter ?? 1) + 1)
                : 0
            let actionPrefix = isRemux ? "Remux" : "Queue"
            let actionLabel: String = {
                if clipCount > 1 && t.combineClipsIntoSingleFile {
                    return "\(actionPrefix) Title \(t.index) (\(clipCount) Clips → 1 File)"
                } else if clipCount > 1 {
                    return "\(actionPrefix) Title \(t.index) (\(clipCount) Clips)"
                } else if clipCount == 1 {
                    return "\(actionPrefix) Title \(t.index) Clip"
                } else if chapterCount > 0 {
                    return "\(actionPrefix) Title \(t.index) (\(chapterCount) Chapter Files)"
                } else {
                    return "\(actionPrefix) Title \(t.index) Only"
                }
            }()

            Button {
                appState.enqueueSingleTitle(t, for: dvd.id)
            } label: {
                Label(actionLabel, systemImage: "plus.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(dvd.isScanning)
        } header: {
            HStack {
                Text("Title \(t.index)")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                if t.interlaceStatus == .analyzing {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("Detecting…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if t.interlaceStatus != .unknown {
                    Text(t.interlaceStatus.rawValue)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(t.interlaceStatus == .progressive ? .green : .orange)
                }
            }
        } footer: {
            let relNote: String = {
                if let dup = t.duplicateOfTitleIndex { return " • Exact duplicate of Title \(dup)" }
                if let clip = t.subsetOfTitleIndex { return " • Clip inside Title \(clip)" }
                return ""
            }()
            Text("\(t.formattedDuration) • \(t.resolutionSummary) • \(t.chapters.count) chapter\(t.chapters.count == 1 ? "" : "s")\(relNote)")
        }
    }

    private var videoSection: some View {
        Section {
            if disclosure.isVideoExpanded {
                Picker("Codec", selection: $dvd.settings.videoCodec) {
                    ForEach(VideoCodec.allCases) { codec in
                        Text(codec.shortLabel).tag(codec)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Encoder", selection: Binding(
                    get: { dvd.settings.effectiveEncoderBackend },
                    set: { dvd.settings.encoderBackend = $0 }
                )) {
                    Text("Hardware").tag(VideoEncoderBackend.hardware)
                    Text("Software").tag(VideoEncoderBackend.software)
                }
                .pickerStyle(.segmented)
                .disabled(!dvd.settings.supportsHardwareEncoding)

                Toggle("10-bit Color", isOn: Binding(
                    get: { dvd.settings.effective10Bit },
                    set: { dvd.settings.use10Bit = $0 }
                ))
                .disabled(!dvd.settings.supports10Bit)

                if dvd.settings.effectiveEncoderBackend == .software {
                    Picker("Preset", selection: $dvd.settings.softwarePreset) {
                        ForEach(SoftwareEncoderPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                }

                if dvd.settings.effectiveEncoderBackend == .hardware {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Quality")
                            Spacer()
                            Text("Q \(dvd.settings.videoQuality)")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(dvd.settings.videoQuality) },
                                set: { dvd.settings.videoQuality = Int($0.rounded()) }
                            ),
                            in: 35...85,
                            step: 1
                        )
                        HStack {
                            Text("Smaller")
                            Spacer()
                            Text("Higher Quality")
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Constant Quality")
                            Spacer()
                            Text("RF \(dvd.settings.softwareQualityRF)")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(dvd.settings.softwareQualityRF) },
                                set: { dvd.settings.softwareQualityRF = Int($0.rounded()) }
                            ),
                            in: dvd.settings.videoCodec == .av1 ? 14...36 : 14...28,
                            step: 1
                        )
                        HStack {
                            Text("Higher Quality")
                            Spacer()
                            Text("Smaller")
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        disclosure.isVideoExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: disclosure.isVideoExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .frame(width: 12)
                        Text("Video")
                            .font(.headline)
                    }
                    .foregroundStyle(.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                Text(dvd.settings.encoderSummaryBadge)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Menu {
                    Section("Built-In Presets") {
                        ForEach(EncodePreset.builtInPresets) { preset in
                            Button(preset.name) {
                                dvd.settings = preset.applied(preserving: dvd.settings)
                            }
                        }
                    }

                    if !appState.customPresets.isEmpty {
                        Section("Custom Presets") {
                            ForEach(appState.customPresets) { preset in
                                Button(preset.name) {
                                    dvd.settings = preset.applied(preserving: dvd.settings)
                                }
                            }
                        }
                    }

                    Divider()

                    Button("Save Current as Preset…") {
                        appState.promptAndSaveCustomPreset(from: dvd.settings)
                    }

                    if !appState.customPresets.isEmpty {
                        Menu("Delete Custom Preset") {
                            ForEach(appState.customPresets) { preset in
                                Button(preset.name, role: .destructive) {
                                    appState.deleteCustomPreset(preset.id)
                                }
                            }
                        }
                    }
                } label: {
                    Label("Presets", systemImage: "sparkles.rectangle.stack")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Apply or save a named encode preset")
            }
            .padding(.bottom, disclosure.isVideoExpanded ? 0 : 8)
        } footer: {
            if disclosure.isVideoExpanded {
                if !dvd.settings.supportsHardwareEncoding {
                    Text("AV1 uses SVT-AV1 software encoding (Apple VideoToolbox does not support hardware AV1 encoding).")
                } else if !dvd.settings.supports10Bit {
                    Text("VideoToolbox H.264 supports 8-bit encoding only.")
                }
            }
        }
    }

    private var formatAndTracksSummary: String {
        let fmt = dvd.settings.container.fileExtension.uppercased()
        let audio = dvd.settings.audioCodec == .aac ? "AAC \(dvd.settings.audioBitrateKbps)k" : "Passthrough"
        let subs: String = {
            switch dvd.settings.subtitleMode {
            case .none: return "No Subs"
            case .ocrSRT: return "OCR SRT"
            case .passthroughAll: return "VobSub"
            }
        }()
        return "\(fmt) • \(dvd.settings.deinterlaceMode.shortLabel) • \(audio) • \(subs)"
    }

    private var formatAndTracksSection: some View {
        Section {
            if disclosure.isFormatAndTracksExpanded {
                Picker("Container", selection: $dvd.settings.container) {
                    ForEach(ContainerFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Default Deinterlace", selection: $dvd.settings.deinterlaceMode) {
                    ForEach(DeinterlaceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("Crop", selection: $dvd.settings.cropMode) {
                    ForEach(CropMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("Audio Codec", selection: $dvd.settings.audioCodec) {
                    ForEach(AudioCodecMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                if dvd.settings.audioCodec == .aac {
                    Picker("Audio Bitrate", selection: $dvd.settings.audioBitrateKbps) {
                        ForEach(bitrateOptions, id: \.self) { kbps in
                            Text("\(kbps) kbps").tag(kbps)
                        }
                    }
                }

                Toggle("Keep All Audio Tracks", isOn: $dvd.settings.includeAllAudioTracks)

                Picker("Subtitles", selection: $dvd.settings.subtitleMode) {
                    ForEach(SubtitleMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                if dvd.settings.subtitleMode != .none {
                    Picker("Subtitle Language", selection: $dvd.settings.subtitleLanguage) {
                        ForEach(SubtitleLanguageFilter.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                }

                if dvd.settings.subtitleMode == .ocrSRT {
                    Toggle("Also Save .srt Sidecar File", isOn: $dvd.settings.saveSRTSidecar)
                }

                Toggle("Preserve Chapters", isOn: $dvd.settings.preserveChapters)
            }
        } header: {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    disclosure.isFormatAndTracksExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: disclosure.isFormatAndTracksExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 12)
                    Text("Format & Tracks")
                        .font(.headline)
                    Spacer()
                    Text(formatAndTracksSummary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, disclosure.isFormatAndTracksExpanded ? 0 : 12)
        }
    }

    private var remuxSection: some View {
        Section {
            Toggle("Include Subtitles (VobSub)", isOn: $dvd.settings.remuxIncludeSubtitles)
            Toggle("Preserve Chapters", isOn: $dvd.settings.preserveChapters)
        } header: {
            HStack(spacing: 8) {
                Text("Remux (Lossless MKV)")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Text("Original MPEG-2 + Audio")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text("Copies original MPEG-2 video (including interlacing & field flags) and all audio tracks untouched into .mkv — ideal for VapourBox / QTGMC.")
        }
    }

    private var outputSection: some View {
        Section {
            Picker("Mode", selection: $dvd.settings.processingMode) {
                ForEach(ProcessingMode.allCases) { mode in
                    Text(mode.shortLabel).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            LabeledContent("Folder") {
                HStack(spacing: 6) {
                    Text(URL(fileURLWithPath: dvd.settings.outputDirectoryPath).lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .help(dvd.settings.outputDirectoryPath)
                    Button("Choose…") {
                        appState.chooseOutputDirectory(for: dvd.id)
                    }
                    .controlSize(.small)
                }
            }

            Toggle("Create Subfolder", isOn: $dvd.settings.createDVDSubfolder)

            if dvd.settings.createDVDSubfolder {
                DebouncedTextField(
                    commitKey: "subfolderName",
                    label: "Subfolder Name",
                    itemID: dvd.id,
                    prompt: dvd.displayName,
                    committedText: $dvd.customSubfolderName
                )
            }
        } header: {
            Text("Output")
                .font(.headline)
                .foregroundStyle(.primary)
        }
    }
}

private struct SavedClipRow: View {
    let clip: ClipRange
    let index: Int
    let isLast: Bool
    let isBeingEdited: Bool
    @ObservedObject var player: MPVPlayerController
    let prompt: String
    let nameBinding: Binding<String>
    let onToggleEdit: () -> Void
    let onSplitAtPlayhead: () -> Void
    let onMergeWithNext: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let clipColor: Color = isBeingEdited ? .orange : ClipColorPalette.color(at: clip.colorIndex)
        let isPlayingHere = player.isLoaded && player.currentTime >= clip.startSeconds && player.currentTime <= clip.endSeconds
        let canSplitHere = player.isLoaded && player.currentTime > clip.startSeconds + 1.0 && player.currentTime < clip.endSeconds - 1.0

        HStack(spacing: 6) {
            if isPlayingHere {
                Image(systemName: "play.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(clipColor)
                    .frame(width: 9)
            } else {
                Circle()
                    .fill(clipColor)
                    .frame(width: 7, height: 7)
                    .frame(width: 9)
            }

            Button {
                player.previewClip(start: clip.startSeconds, end: clip.endSeconds)
            } label: {
                Text("\(DVDChapter.formatTime(clip.startSeconds))–\(DVDChapter.formatTime(clip.endSeconds))")
                    .font(.caption.monospacedDigit().weight(isPlayingHere ? .bold : .medium))
                    .foregroundStyle(clipColor)
            }
            .buttonStyle(.plain)
            .help("Preview this clip (auto-pauses at end)")

            DebouncedTextField(
                commitKey: "clipName-\(clip.id.uuidString)",
                label: "Clip Name",
                itemID: clip.id,
                prompt: prompt,
                committedText: nameBinding
            )
            .labelsHidden()

            Button(action: onToggleEdit) {
                Image(systemName: isBeingEdited ? "pencil.circle.fill" : "pencil")
                    .font(.caption)
                    .foregroundStyle(isBeingEdited ? .orange : .secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(isBeingEdited ? "Cancel editing this clip" : "Adjust this clip's In/Out points on the timeline")

            Button(action: onSplitAtPlayhead) {
                Image(systemName: "scissors")
                    .font(.caption)
                    .foregroundStyle(canSplitHere ? Color.accentColor : Color.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!canSplitHere)
            .help("Split this clip into two at the current playhead position")

            if !isLast {
                Button(action: onMergeWithNext) {
                    Image(systemName: "link")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Merge with next clip (fixes a false-positive split)")
            }

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .font(.caption)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Remove clip")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isPlayingHere ? clipColor.opacity(0.14) : Color.clear)
        )
    }
}
