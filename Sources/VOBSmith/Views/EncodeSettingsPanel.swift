import SwiftUI

@MainActor
private final class OutputNameDraftState: ObservableObject {
    @Published var text: String = ""
    var activeTitleID: UUID?
    var commitTask: Task<Void, Never>?
    var commitAction: ((String) -> Void)?

    func syncIfNeeded(titleID: UUID, committed: String, onCommit: @escaping (String) -> Void) {
        if activeTitleID != titleID {
            // Flush previous title's pending edit before switching.
            flush()
            activeTitleID = titleID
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

private struct OutputNameField: View {
    @EnvironmentObject var appState: AppState
    let titleID: UUID
    let prompt: String
    @Binding var committedText: String
    @StateObject private var draft = OutputNameDraftState()

    var body: some View {
        TextField(
            "Output Name",
            text: $draft.text,
            prompt: Text(prompt)
        )
        .onAppear {
            syncAndRegister()
        }
        .onChange(of: titleID) { _, _ in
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
            appState.pendingOutputNameCommit = nil
        }
    }

    private func syncAndRegister() {
        let binding = $committedText
        draft.syncIfNeeded(titleID: titleID, committed: committedText) { newText in
            if binding.wrappedValue != newText {
                binding.wrappedValue = newText
            }
        }
        appState.pendingOutputNameCommit = { [weak draft] in
            draft?.flush()
        }
    }
}

struct EncodeSettingsPanel: View {
    @EnvironmentObject var appState: AppState
    @Binding var dvd: DVDSource
    var selectedTitle: Binding<DVDTitle>?

    private let bitrateOptions = [128, 160, 192, 256, 320]

    var body: some View {
        Form {
            if let titleBinding = selectedTitle {
                selectedTitleSection(title: titleBinding)
            }

            videoSection
            formatAndTracksSection
            outputSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func selectedTitleSection(title: Binding<DVDTitle>) -> some View {
        let t = title.wrappedValue
        Section {
            OutputNameField(
                titleID: t.id,
                prompt: String(format: "%@ - Title %02d", dvd.displayName, t.index),
                committedText: title.customOutputName
            )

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

            if t.chapters.count > 1 {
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
            }

            Button {
                appState.enqueueSingleTitle(t, for: dvd.id)
            } label: {
                Label("Queue Title \(t.index) Only", systemImage: "plus.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(dvd.isScanning)
        } header: {
            HStack {
                Text("Title \(t.index)")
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
        } header: {
            HStack(spacing: 8) {
                Text("Video")
                Spacer()
                Text(dvd.settings.encoderSummaryBadge)
                    .font(.caption2.weight(.medium))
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
        } footer: {
            if !dvd.settings.supportsHardwareEncoding {
                Text("AV1 uses SVT-AV1 software encoding (Apple VideoToolbox does not support hardware AV1 encoding).")
            } else if !dvd.settings.supports10Bit {
                Text("VideoToolbox H.264 supports 8-bit encoding only.")
            }
        }
    }

    private var formatAndTracksSection: some View {
        Section("Format & Tracks") {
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
    }

    private var outputSection: some View {
        Section("Output") {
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

            Toggle("Subfolder \"\(dvd.displayName)\"", isOn: $dvd.settings.createDVDSubfolder)
        }
    }
}
