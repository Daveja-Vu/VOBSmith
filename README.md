# VOBSmith

A native macOS SwiftUI application for browsing unencrypted `VIDEO_TS` DVD folders, previewing individual titles live with `libmpv`, and batch-encoding titles with `HandBrakeCLI` (Apple VideoToolbox hardware or x265/x264 software).

## Features

- **Per-Title DVD Browsing & Organization:**
  - Drag and drop one or more `VIDEO_TS` folders or `.iso`/`.img` DVD disc images to inspect titles, durations, chapters, aspect ratios, and audio/subtitle tracks.
  - **Automatic Duplicate & Subset Detection (`libdvdread`):** Flags exact sector duplicates (`Dup of T#`) and clips contained inside larger titles (`Clip of T#`), hiding exact duplicates and unchecking clips by default.
  - **Flexible Sorting & Filtering:** Sort by Title Number, physical Disc Order (`VTS` / sector), or Duration (Longest First), with configurable short-title filtering.
- **Live Zero-Transcode Preview (`libmpv` + `libdvdread`):**
  - Watch any DVD title instantly without waiting for temporary transcodes.
  - Double-click the video to expand to full-screen (`Esc` to exit), scrub the timeline, step frame-by-frame, jump between chapters with a live current-chapter indicator, switch audio tracks, toggle live VobSub subtitles (`CC`), and toggle **Deinterlace** live.
  - **Automatic Interlace Detection:** Samples 3 points per title via `ffmpeg -vf idet` in the background and automatically sets progressive titles to **Off (Progressive)**.
- **Flexible Video, Audio & Subtitle Encoding:**
  - **Video:** **HEVC (H.265)**, **AVC (H.264)**, or **AV1 (SVT-AV1)**, **Hardware (Apple VideoToolbox)** or **Software (x265/x264/SVT-AV1)**, 10-bit or 8-bit, with backend-appropriate Constant Quality (`Q` / `RF`) and software presets.
  - **Deinterlacing:** `BWDIF Bob (2× FPS)`, `Decomb Bob (Selective 2×)`, or `Off (Progressive)` — configurable per DVD with per-title overrides.
  - **Subtitles:** `None`, **Convert to Text (OCR)** via native macOS Apple Vision (`VNRecognizeTextRequest` → UTF-8 `.srt`), or **Pass Through (VobSub)**, filtered by your preferred subtitle language.
  - **Container & Audio:** MKV or MP4, CoreAudio AAC or Passthrough, with internal chapter markers preserved.
- **Managed Encode Queue & Preferences (`⌘,`):**
  - Choose manual **Start Queue** or **Auto-Start**, instantly **Pause / Resume** active encodes, **Re-queue / Retry** finished jobs, drag-and-drop to reorder queue priority, inspect live `HandBrakeCLI` logs, and persist queues across restarts.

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
