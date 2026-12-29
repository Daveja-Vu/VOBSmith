import SwiftUI

enum ClipColorPalette {
    /// High-contrast colors for saved clips (orange is reserved for the active/editing draft).
    static let colors: [Color] = [
        .cyan,
        .mint,
        .purple,
        .pink,
        .blue,
        .green,
        .indigo,
        .yellow
    ]

    static func color(at index: Int) -> Color {
        colors[abs(index) % colors.count]
    }
}

@MainActor
private final class PreviewScrubState: ObservableObject {
    @Published var isScrubbing = false
    @Published var scrubValue: Double = 0
}

struct TitlePreviewPanel: View {
    @ObservedObject var player: MPVPlayerController
    let dvd: DVDSource
    let selectedTitle: DVDTitle?
    var isFullScreen: Bool = false
    var videoHeight: CGFloat = 320
    var editingClipID: UUID? = nil
    var onToggleFullScreen: (() -> Void)? = nil
    var onSetClipIn: ((Double) -> Void)? = nil
    var onSetClipOut: ((Double) -> Void)? = nil
    var onAddClip: (() -> Void)? = nil
    var onClearClip: (() -> Void)? = nil

    @StateObject private var scrubState = PreviewScrubState()

    var body: some View {
        VStack(spacing: isFullScreen ? 10 : 12) {
            if !isFullScreen {
                // Top title & live bob toggle bar
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(player.currentTitleLabel.isEmpty ? dvd.displayName : player.currentTitleLabel)
                            .font(.headline)
                            .lineLimit(1)
                        if let title = selectedTitle {
                            HStack(spacing: 6) {
                                Text("\(title.formattedDuration) • \(title.resolutionSummary)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if !title.savedClips.isEmpty {
                                    Text("• \(title.savedClips.count) clip\(title.savedClips.count == 1 ? "" : "s")")
                                        .font(.caption.monospacedDigit().weight(.medium))
                                        .foregroundStyle(.cyan)
                                }
                                if title.hasCustomClipRange {
                                    Text("• Draft \(DVDChapter.formatTime(title.effectiveClipStart))–\(DVDChapter.formatTime(title.effectiveClipEnd))")
                                        .font(.caption.monospacedDigit().weight(.medium))
                                        .foregroundStyle(.orange)
                                }
                            }
                            .lineLimit(1)
                        }
                    }

                    Spacer()

                    Toggle(isOn: Binding(
                        get: { player.isDeinterlaceEnabled },
                        set: { player.setDeinterlacePreview($0) }
                    )) {
                        Label("Deinterlace", systemImage: "lines.measurement.horizontal")
                            .font(.caption.weight(.medium))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .help("Toggle live deinterlacing in the preview player to inspect interlacing.")
                }
            }

            // Video canvas (double-click to toggle full-screen; Esc to exit)
            ZStack {
                RoundedRectangle(cornerRadius: isFullScreen ? 0 : 14, style: .continuous)
                    .fill(.black)

                MPVVideoView(
                    controller: player,
                    onDoubleClick: onToggleFullScreen,
                    onFrameStep: { forward in
                        guard player.isLoaded else { return }
                        player.stepFrame(forward: forward)
                    }
                )
                    .clipShape(RoundedRectangle(cornerRadius: isFullScreen ? 0 : 14, style: .continuous))

                if let err = player.errorMessage {
                    VStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                    }
                    .padding(14)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding()
                } else if !player.isLoaded && selectedTitle == nil {
                    ContentUnavailableView(
                        "No Title Selected",
                        systemImage: "film",
                        description: Text("Select a title on the left to preview it live.")
                    )
                    .foregroundStyle(.white.opacity(0.85))
                }
            }
            .frame(
                minHeight: isFullScreen ? 0 : videoHeight,
                idealHeight: isFullScreen ? nil : videoHeight,
                maxHeight: isFullScreen ? .infinity : videoHeight
            )
            .frame(maxWidth: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: isFullScreen ? 0 : 14, style: .continuous)
                    .strokeBorder(.white.opacity(isFullScreen ? 0 : 0.1), lineWidth: 1)
                    .allowsHitTesting(false)
            )

            // Liquid Glass / translucent transport deck
            transportDeck
                .padding(.horizontal, isFullScreen ? 16 : 0)
                .padding(.bottom, isFullScreen ? 12 : 0)
        }
        .padding(.horizontal, isFullScreen ? 0 : 16)
        .padding(.vertical, isFullScreen ? 0 : 12)
        .background(isFullScreen ? Color.black : Color.clear)
    }

    private var transportDeck: some View {
        let totalDur = max(player.duration, selectedTitle?.durationSeconds ?? 1)
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(DVDChapter.formatTime(scrubState.isScrubbing ? scrubState.scrubValue : player.currentTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .trailing)

                Slider(
                    value: Binding(
                        get: { scrubState.isScrubbing ? scrubState.scrubValue : player.currentTime },
                        set: { scrubState.scrubValue = $0 }
                    ),
                    in: 0...max(totalDur, 1),
                    onEditingChanged: { editing in
                        scrubState.isScrubbing = editing
                        if !editing {
                            player.seek(to: scrubState.scrubValue)
                        }
                    }
                )
                .disabled(!player.isLoaded)
                .overlay {
                    if let title = selectedTitle, title.hasAnyClips, totalDur > 0 {
                        GeometryReader { geo in
                            let inset: CGFloat = 8
                            let usableWidth = max(1, geo.size.width - inset * 2)

                            ZStack(alignment: .leading) {
                                // Saved clips in stable per-clip colors (skip the clip currently being edited in orange)
                                let playhead = scrubState.isScrubbing ? scrubState.scrubValue : player.currentTime
                                ForEach(title.savedClips.filter { $0.id != editingClipID }) { clip in
                                    let clipColor = ClipColorPalette.color(at: clip.colorIndex)
                                    let isActiveAtPlayhead = playhead >= clip.startSeconds && playhead <= clip.endSeconds
                                    let sFrac = max(0, min(1, clip.startSeconds / totalDur))
                                    let eFrac = max(sFrac, min(1, clip.endSeconds / totalDur))
                                    let sX = inset + usableWidth * sFrac
                                    let eX = inset + usableWidth * eFrac
                                    let w = max(4, eX - sX)

                                    Capsule()
                                        .fill(clipColor.opacity(isActiveAtPlayhead ? 1.0 : 0.65))
                                        .overlay(
                                            Capsule()
                                                .strokeBorder(Color.white.opacity(isActiveAtPlayhead ? 0.9 : 0), lineWidth: 1.2)
                                        )
                                        .frame(width: w, height: isActiveAtPlayhead ? 8 : 5)
                                        .offset(x: sX)

                                    RoundedRectangle(cornerRadius: 1)
                                        .fill(clipColor)
                                        .frame(width: isActiveAtPlayhead ? 2.5 : 2, height: isActiveAtPlayhead ? 15 : 11)
                                        .offset(x: sX - (isActiveAtPlayhead ? 1.25 : 1))

                                    RoundedRectangle(cornerRadius: 1)
                                        .fill(clipColor)
                                        .frame(width: isActiveAtPlayhead ? 2.5 : 2, height: isActiveAtPlayhead ? 15 : 11)
                                        .offset(x: eX - (isActiveAtPlayhead ? 1.25 : 1))
                                }

                                // Active In/Out draft range on top in orange
                                if title.hasCustomClipRange {
                                    let startFrac = max(0, min(1, title.effectiveClipStart / totalDur))
                                    let endFrac = max(startFrac, min(1, title.effectiveClipEnd / totalDur))
                                    let startX = inset + usableWidth * startFrac
                                    let endX = inset + usableWidth * endFrac
                                    let barWidth = max(4, endX - startX)

                                    Capsule()
                                        .fill(Color.orange.opacity(0.9))
                                        .frame(width: barWidth, height: 5)
                                        .offset(x: startX)

                                    RoundedRectangle(cornerRadius: 1)
                                        .fill(Color.orange)
                                        .frame(width: 2.5, height: 13)
                                        .offset(x: startX - 1.25)

                                    RoundedRectangle(cornerRadius: 1)
                                        .fill(Color.orange)
                                        .frame(width: 2.5, height: 13)
                                        .offset(x: endX - 1.25)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        }
                        .allowsHitTesting(false)
                    }
                }

                Text(DVDChapter.formatTime(totalDur))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)
            }

            HStack(spacing: 8) {
                Button {
                    player.seekRelative(-10)
                } label: {
                    Image(systemName: "gobackward.10")
                }
                .disabled(!player.isLoaded)
                .keyboardShortcut(.leftArrow, modifiers: [])
                .help("Back 10 seconds (←)")

                Button {
                    player.stepFrame(forward: false)
                } label: {
                    Image(systemName: "backward.frame")
                }
                .disabled(!player.isLoaded)
                .keyboardShortcut(",", modifiers: [])
                .help("Step back 1 frame (,)")

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 22)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!player.isLoaded)
                .keyboardShortcut(.space, modifiers: [])
                .help("Play / Pause (Space)")

                Button {
                    player.stepFrame(forward: true)
                } label: {
                    Image(systemName: "forward.frame")
                }
                .disabled(!player.isLoaded)
                .keyboardShortcut(".", modifiers: [])
                .help("Step forward 1 frame (.)")

                Button {
                    player.seekRelative(10)
                } label: {
                    Image(systemName: "goforward.10")
                }
                .disabled(!player.isLoaded)
                .keyboardShortcut(.rightArrow, modifiers: [])
                .help("Forward 10 seconds (→)")

                Button {
                    player.setMuted(!player.isMuted)
                } label: {
                    Image(systemName: player.isMuted || player.volume <= 0.1 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .disabled(!player.isLoaded)
                .help(player.isMuted ? "Unmute" : "Mute")

                Slider(
                    value: Binding(
                        get: { player.isMuted ? 0 : player.volume },
                        set: { player.setVolume($0) }
                    ),
                    in: 0...100
                )
                .frame(width: 68)
                .disabled(!player.isLoaded)
                .help("Preview volume (\(Int(player.volume.rounded()))%)")

                if selectedTitle != nil, onSetClipIn != nil, onSetClipOut != nil {
                    Divider()
                        .frame(height: 16)

                    Button {
                        onSetClipIn?(player.currentTime)
                    } label: {
                        Image(systemName: "arrow.right.to.line")
                    }
                    .disabled(!player.isLoaded)
                    .keyboardShortcut("[", modifiers: .command)
                    .help("Set Clip Start (In) at current time (⌘[)")

                    Button {
                        onSetClipOut?(player.currentTime)
                    } label: {
                        Image(systemName: "arrow.left.to.line")
                    }
                    .disabled(!player.isLoaded)
                    .keyboardShortcut("]", modifiers: .command)
                    .help("Set Clip End (Out) at current time (⌘])")

                    Button {
                        onAddClip?()
                    } label: {
                        Image(systemName: editingClipID != nil ? "checkmark" : "plus")
                    }
                    .disabled(!(selectedTitle?.hasCustomClipRange ?? false))
                    .keyboardShortcut("k", modifiers: .command)
                    .help(editingClipID != nil ? "Update edited clip (⌘K)" : "Save current In/Out range as a clip and mark another (⌘K)")

                    Button {
                        onClearClip?()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .disabled(!(selectedTitle?.hasCustomClipRange ?? false))
                    .help("Clear current In/Out markers")
                }

                Spacer()

                if let title = selectedTitle {
                    let chList = title.displayChapters
                    if !chList.isEmpty {
                        let curIdx = title.currentDisplayChapterIndex(at: player.currentTime) ?? 0

                        if chList.count > 1 {
                            Button {
                                let target = max(0, curIdx - 1)
                                player.seek(to: chList[target].startTimeSeconds)
                            } label: {
                                Image(systemName: "backward.end")
                            }
                            .disabled(!player.isLoaded || curIdx <= 0)
                            .help("Previous chapter")
                        }

                        Menu {
                            ForEach(Array(chList.enumerated()), id: \.element.id) { idx, ch in
                                Button {
                                    player.seek(to: ch.startTimeSeconds)
                                } label: {
                                    HStack {
                                        Text("Chapter \(idx + 1) (\(ch.formattedStart))")
                                        if idx == curIdx {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Label("Ch \(curIdx + 1) / \(chList.count)", systemImage: "list.number")
                                .font(.caption.monospacedDigit())
                        }
                        .fixedSize()
                        .disabled(!player.isLoaded)
                        .help("Jump to chapter")

                        if chList.count > 1 {
                            Button {
                                let target = min(chList.count - 1, curIdx + 1)
                                player.seek(to: chList[target].startTimeSeconds)
                            } label: {
                                Image(systemName: "forward.end")
                            }
                            .disabled(!player.isLoaded || curIdx >= chList.count - 1)
                            .help("Next chapter")
                        }
                    }
                }

                if let title = selectedTitle, title.audioTracks.count > 1 {
                    Menu {
                        ForEach(title.audioTracks) { track in
                            Button(track.displayLabel) {
                                player.setAudioTrack(track.trackNumber)
                            }
                        }
                    } label: {
                        Label("Audio", systemImage: "waveform")
                            .font(.caption)
                    }
                    .fixedSize()
                    .disabled(!player.isLoaded)
                }

                if let title = selectedTitle, !title.subtitleTracks.isEmpty {
                    Menu {
                        Button {
                            player.setSubtitleTrack(0)
                        } label: {
                            HStack {
                                Text("Off")
                                if player.selectedSubtitleTrack == 0 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        Divider()
                        ForEach(title.subtitleTracks) { track in
                            Button {
                                player.setSubtitleTrack(track.trackNumber)
                            } label: {
                                HStack {
                                    Text(track.displayLabel)
                                    if player.selectedSubtitleTrack == track.trackNumber {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label(
                            player.selectedSubtitleTrack > 0 ? "CC On" : "CC",
                            systemImage: player.selectedSubtitleTrack > 0 ? "captions.bubble.fill" : "captions.bubble"
                        )
                        .font(.caption)
                    }
                    .fixedSize()
                    .disabled(!player.isLoaded)
                    .help("Toggle DVD subtitles in the preview player")
                }
                if let onToggleFullScreen {
                    Button {
                        onToggleFullScreen()
                    } label: {
                        Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .help(isFullScreen ? "Exit full screen (Esc or double-click)" : "Full screen (double-click video)")
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .modifier(GlassSurfaceModifier(cornerRadius: 14))
    }
}

struct GlassSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            fallbackGlass(content)
        }
        #else
        fallbackGlass(content)
        #endif
    }

    private func fallbackGlass(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.quaternary, lineWidth: 1)
            )
    }
}
