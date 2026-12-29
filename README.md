# VOBSmith

A native macOS SwiftUI application for browsing unencrypted `VIDEO_TS` DVD folders, previewing individual titles live with `libmpv`, and batch-encoding titles with `HandBrakeCLI` (Apple VideoToolbox hardware or x265/x264 software).

## Features

- **Per-Title DVD Browsing & Organization:**
  - Drag and drop one or more `VIDEO_TS` folders, `.iso`/`.img` DVD disc images, or **MPEG-2 `.mkv` DVD remuxes** (single files or folders of MakeMKV files; validated via `ffprobe` so re-encoded H.264/HEVC/AV1 MKVs are rejected) to inspect titles, durations, chapters, aspect ratios, and audio/subtitle tracks.
  - **Automatic Duplicate & Subset Detection (`libdvdread`):** Flags exact sector duplicates (`Dup of T#`) and clips contained inside larger titles (`Clip of T#`), with toggles to hide duplicates, hide clips, and configure the short-title threshold.
  - **Flexible Sorting & Resizable Title List:** Sort by Title Number, physical Disc Order (`VTS` / sector), or Duration (Longest First), with live interlace analysis progress.
- **Live Zero-Transcode Preview (`libmpv` + `libdvdread`):**
  - Watch any DVD title instantly without waiting for temporary transcodes.
  - Double-click the video to expand to full-screen (`Esc` to exit), drag the horizontal divider to resize the preview height, scrub the timeline, jump ±10s (`←`/`→`), step frame-by-frame (`,`/`.` or **mouse scroll wheel** over the video), adjust volume, jump between chapters with a live current-chapter indicator, switch audio tracks, toggle live VobSub subtitles (`CC`), and toggle **Deinterlace** live.
  - **Auto Scene Detection & Multi-Clip Extraction:** Automatically detect fades to black / black frame gaps (`≥ 0.25s / 0.5s / 1.0s / 2.0s`, optionally paired with audio silence) via `ffmpeg`, or mark custom `[In … Out]` ranges (`⌘[` / `⌘]` / `⌘K`). Each clip gets a stable distinct color with live playhead highlighting, one-click **Edit In/Out**, and **Merge with Next** to fix false positives — export as individual files or combine them into one file with chapter markers.
  - **Automatic Interlace Detection:** Samples 3 points per title via `ffmpeg -vf idet` in the background and automatically sets progressive titles to **Off (Progressive)**.
- **Lossless Remux-Only Mode & Flexible Encoding:**
  - **Remux-Only (Lossless MKV):** Extract untouched MPEG-2 video (preserving interlacing, field order, and RFF/telecine flags for tools like VapourBox / QTGMC) and original audio tracks (AC-3, DTS, MP2, and lossless 16/20/24-bit DVD LPCM → `pcm_s16le`/`pcm_s24le`) into `.mkv` via native `libdvdread` → `ffmpeg`, with optional VobSub subtitles, IFO language tags, and chapter markers.
  - **Video & Presets:** **HEVC (H.265)**, **AVC (H.264)**, or **AV1 (SVT-AV1)**, **Hardware (Apple VideoToolbox)** or **Software (x265/x264/SVT-AV1)**, 10-bit or 8-bit, built-in & custom **Named Encode Presets**, plus **Auto-Crop** vs **Full Frame** control.
  - **Deinterlacing, Chapter Ranges & Chapter Splitting:** `BWDIF Bob (2× FPS)`, `Decomb Bob (Selective 2×)`, or `Off (Progressive)` with per-title overrides, **Start–End Chapter Range** selection, and **Split into Individual File per Chapter** in both Encode and Remux modes.
  - **Multi-Title Merge:** Combine multiple titles from a DVD in a movable, resizable Merge window with drag-to-reorder sequencing, custom chapter names, frame-rate normalization for mixed interlaced/progressive discs, and lossless `ffmpeg` chapter muxing.
  - **Subtitles:** `None`, **Convert to Text (OCR)** via native macOS Apple Vision (`VNRecognizeTextRequest` → UTF-8 `.srt`, with optional `.srt` sidecar export), or **Pass Through (VobSub)**, filtered by your preferred subtitle language.
  - **Container, Audio & Output:** MKV or MP4, CoreAudio AAC or Passthrough, optional **Keep All Audio Tracks**, preserved chapter markers, and editable per-DVD output subfolder names.
- **Managed Encode Queue & Preferences (`⌘,`):**
  - Choose manual **Start Queue** or **Auto-Start**, instantly **Pause / Resume** active encodes, **Re-queue / Retry** finished jobs, **Clear Finished** or **Clear All** (with optional **Clear Queue on Exit**), drag-and-drop to reorder queue priority, **Overwrite Protection** (`Ask` / `Keep Both` / `Overwrite`), overall batch progress bar, Dock count badge, and macOS completion notifications & sound.

## Requirements (Building from Source)

- macOS 14+ (Apple Silicon recommended)
- Swift 6 / Xcode Command Line Tools
- Homebrew dependencies:
  ```bash
  brew install handbrake mpv ffmpeg
  ```

## Building & Packaging

```bash
# Build and run from source
swift run

# Build VOBSmith.app in dist/VOBSmith.app
chmod +x scripts/build_app.sh scripts/package_dmg.sh
./scripts/build_app.sh

# Build a distributable DMG (set BUNDLE_DEPS=1 to bundle dylibs + HandBrakeCLI)
BUNDLE_DEPS=1 ./scripts/package_dmg.sh
```

## Installing Unsigned / Ad-Hoc Signed Builds

Because `VOBSmith.app` is ad-hoc signed rather than notarized with an Apple Developer ID, macOS Gatekeeper may warn that the app is damaged or cannot be verified when downloaded from GitHub or copied from a DMG.

After dragging `VOBSmith.app` into `/Applications`, remove the quarantine attribute in Terminal:

```bash
xattr -cr /Applications/VOBSmith.app
```

Then open VOBSmith normally.

## License

GPL-3.0-or-later (compatible with `libmpv`, `libdvdread`, and `HandBrakeCLI`).
