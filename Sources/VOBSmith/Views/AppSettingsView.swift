import SwiftUI
import AppKit

@MainActor
private final class AppSettingsState: ObservableObject {
    @Published var handBrakePath: String = BinaryLocator.handBrakeOverridePath
    @Published var ffmpegPath: String = BinaryLocator.ffmpegOverridePath
}

struct AppSettingsView: View {
    @EnvironmentObject var appState: AppState
    @StateObject private var state = AppSettingsState()

    private let bitrateOptions = [128, 160, 192, 256, 320]

    var body: some View {
        Form {
            Section("Title List Defaults") {
                Picker("Default Sort Order", selection: $appState.titleSortOrder) {
                    ForEach(TitleSortOrder.allCases) { order in
                        Text(order.displayName).tag(order)
                    }
                }

                Toggle("Hide Short Titles", isOn: $appState.hideShortTitles)

                Stepper(
                    "Hide Titles Under: \(Int(appState.minDurationFilterSeconds))s",
                    value: $appState.minDurationFilterSeconds,
                    in: 0...300,
                    step: 5
                )
                .disabled(!appState.hideShortTitles)

                Toggle("Hide Exact Duplicates", isOn: $appState.hideExactDuplicates)
                Toggle("Hide Clips of Larger Titles", isOn: $appState.hideClips)

                Stepper(
                    "Min Auto-Detected Clip Length: \(Int(appState.minDetectedClipSeconds))s",
                    value: $appState.minDetectedClipSeconds,
                    in: 5...300,
                    step: 5
                )
            }

            Section("Video Defaults") {
                Picker("Video Codec", selection: $appState.defaultSettings.videoCodec) {
                    ForEach(VideoCodec.allCases) { codec in
                        Text(codec.shortLabel).tag(codec)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Encoder", selection: Binding(
                    get: { appState.defaultSettings.effectiveEncoderBackend },
                    set: { appState.defaultSettings.encoderBackend = $0 }
                )) {
                    Text("Hardware").tag(VideoEncoderBackend.hardware)
                    Text("Software").tag(VideoEncoderBackend.software)
                }
                .pickerStyle(.segmented)
                .disabled(!appState.defaultSettings.supportsHardwareEncoding)

                Toggle("10-bit Color", isOn: Binding(
                    get: { appState.defaultSettings.effective10Bit },
                    set: { appState.defaultSettings.use10Bit = $0 }
                ))
                .disabled(!appState.defaultSettings.supports10Bit)

                if appState.defaultSettings.effectiveEncoderBackend == .hardware {
                    Stepper(
                        "Default Quality: Q \(appState.defaultSettings.videoQuality)",
                        value: $appState.defaultSettings.videoQuality,
                        in: 35...85
                    )
                } else {
                    Picker("Software Preset", selection: $appState.defaultSettings.softwarePreset) {
                        ForEach(SoftwareEncoderPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                    Stepper(
                        "Default Quality: RF \(appState.defaultSettings.softwareQualityRF)",
                        value: $appState.defaultSettings.softwareQualityRF,
                        in: appState.defaultSettings.videoCodec == .av1 ? 14...36 : 14...28
                    )
                }

                Picker("Container", selection: $appState.defaultSettings.container) {
                    ForEach(ContainerFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Default Deinterlace", selection: $appState.defaultSettings.deinterlaceMode) {
                    ForEach(DeinterlaceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("Crop", selection: $appState.defaultSettings.cropMode) {
                    ForEach(CropMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            Section {
                Picker("Audio Codec", selection: $appState.defaultSettings.audioCodec) {
                    ForEach(AudioCodecMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                if appState.defaultSettings.audioCodec == .aac {
                    Picker("Audio Bitrate", selection: $appState.defaultSettings.audioBitrateKbps) {
                        ForEach(bitrateOptions, id: \.self) { kbps in
                            Text("\(kbps) kbps").tag(kbps)
                        }
                    }
                }

                Toggle("Keep All Audio Tracks", isOn: $appState.defaultSettings.includeAllAudioTracks)

                Picker("Subtitles", selection: $appState.defaultSettings.subtitleMode) {
                    ForEach(SubtitleMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("Preferred Subtitle Language", selection: $appState.defaultSettings.subtitleLanguage) {
                    ForEach(SubtitleLanguageFilter.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }

                Toggle("Also Save .srt Sidecar File (OCR)", isOn: $appState.defaultSettings.saveSRTSidecar)

                Toggle("Preserve Chapter Markers", isOn: $appState.defaultSettings.preserveChapters)
            } header: {
                Text("Audio & Subtitles Defaults")
            } footer: {
                Text("Preferred Subtitle Language limits OCR and subtitle passthrough to matching tracks (falling back to Track 1 on discs without language tags).")
            }

            Section("Output Defaults") {
                Picker("Default Mode", selection: $appState.defaultSettings.processingMode) {
                    ForEach(ProcessingMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                if appState.defaultSettings.processingMode == .remux {
                    Toggle("Include Subtitles (VobSub) in Remux", isOn: $appState.defaultSettings.remuxIncludeSubtitles)
                }

                LabeledContent("Output Folder") {
                    HStack(spacing: 8) {
                        Text(appState.defaultSettings.outputDirectoryPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.canCreateDirectories = true
                            if panel.runModal() == .OK, let url = panel.url {
                                appState.defaultSettings.outputDirectoryPath = url.path
                                appState.saveDefaultSettings()
                            }
                        }
                        .controlSize(.small)
                    }
                }

                Toggle("Create Subfolder per DVD", isOn: $appState.defaultSettings.createDVDSubfolder)

                Toggle("Start Queue Automatically When Adding Titles", isOn: $appState.defaultSettings.autoStartQueue)

                Toggle("Clear Queue on Exit", isOn: $appState.defaultSettings.clearQueueOnExit)

                Picker("Existing Files", selection: $appState.defaultSettings.overwritePolicy) {
                    ForEach(OverwritePolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
            }

            Section("Notifications") {
                Toggle("Notify When Encode Queue Finishes", isOn: $appState.defaultSettings.notifyOnQueueComplete)
                Toggle("Play Sound When Queue Finishes", isOn: $appState.defaultSettings.playSoundOnComplete)
            }

            Section("External Tools") {
                LabeledContent("HandBrakeCLI") {
                    HStack(spacing: 6) {
                        Image(systemName: BinaryLocator.findHandBrakeCLI() != nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(BinaryLocator.findHandBrakeCLI() != nil ? .green : .orange)
                        Text(BinaryLocator.findHandBrakeCLI() ?? "Not found")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                TextField("Custom HandBrakeCLI Path", text: $state.handBrakePath, prompt: Text("/opt/homebrew/bin/HandBrakeCLI"))
                    .onChange(of: state.handBrakePath) { _, newValue in
                        BinaryLocator.handBrakeOverridePath = newValue
                    }

                LabeledContent("ffmpeg (Interlace Detection)") {
                    HStack(spacing: 6) {
                        Image(systemName: BinaryLocator.findFFmpeg() != nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(BinaryLocator.findFFmpeg() != nil ? .green : .orange)
                        Text(BinaryLocator.findFFmpeg() ?? "Not found")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                TextField("Custom ffmpeg Path", text: $state.ffmpegPath, prompt: Text("/opt/homebrew/bin/ffmpeg"))
                    .onChange(of: state.ffmpegPath) { _, newValue in
                        BinaryLocator.ffmpegOverridePath = newValue
                    }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 680)
        .onChange(of: appState.defaultSettings) { _, _ in
            appState.saveDefaultSettings()
        }
        .onChange(of: appState.titleSortOrder) { _, _ in
            appState.saveTitleListPreferences()
        }
        .onChange(of: appState.minDurationFilterSeconds) { _, _ in
            appState.saveTitleListPreferences()
        }
        .onChange(of: appState.hideShortTitles) { _, _ in
            appState.saveTitleListPreferences()
        }
        .onChange(of: appState.hideExactDuplicates) { _, _ in
            appState.saveTitleListPreferences()
        }
        .onChange(of: appState.hideClips) { _, _ in
            appState.saveTitleListPreferences()
        }
        .onChange(of: appState.minDetectedClipSeconds) { _, _ in
            appState.saveTitleListPreferences()
        }
    }
}
