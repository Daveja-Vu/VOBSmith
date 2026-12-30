import Foundation
import Combine
import CVOBSmithBridge

@MainActor
final class MPVPlayerController: ObservableObject {
    @Published var isPlaying: Bool = false
    @Published var isLoaded: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isDeinterlaceEnabled: Bool = true
    @Published var isMuted: Bool = false
    @Published var volume: Double = 100.0
    @Published var selectedSubtitleTrack: Int = 0
    @Published var currentTitleLabel: String = ""
    @Published var errorMessage: String?

    nonisolated(unsafe) private(set) var mpv: OpaquePointer?
    private let eventQueue = DispatchQueue(label: "com.vobsmith.mpv.events", qos: .userInteractive)
    private var isShutDown = false
    private var lastLoadedURI: String?
    private var pendingResumeTime: Double?
    private var needsReloadOnRenderAttach = false
    private var previewStopAtSeconds: Double?

    /// Called by `MPVOpenGLLayer` so `shutdown()` frees `mpv_render_context` BEFORE `mpv_terminate_destroy`.
    var onBeforeShutdown: (() -> Void)?

    private enum PropertyReply: UInt64 {
        case timePos = 1
        case duration = 2
        case pause = 3
        case eofReached = 4
    }

    init() {
        setupMPV()
    }

    private func setupMPV() {
        // libmpv requires LC_NUMERIC="C"
        setlocale(LC_NUMERIC, "C")

        guard let handle = mpv_create() else {
            errorMessage = "Failed to create libmpv instance."
            return
        }
        self.mpv = handle

        mpv_set_option_string(handle, "vo", "libmpv")
        mpv_set_option_string(handle, "hwdec", "no") // Software MPEG-2 decode ensures clean live bwdif filter
        mpv_set_option_string(handle, "keep-open", "yes")
        mpv_set_option_string(handle, "ytdl", "no")
        mpv_set_option_string(handle, "osd-level", "0")
        mpv_set_option_string(handle, "sid", "no")
        mpv_set_option_string(handle, "audio-client-name", "VOBSmith")
        mpv_set_option_string(handle, "demuxer-max-bytes", "64MiB")
        mpv_set_option_string(handle, "demuxer-max-back-bytes", "32MiB")

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            errorMessage = "Failed to initialize libmpv (error \(initStatus))."
            mpv_destroy(handle)
            self.mpv = nil
            return
        }

        let cbStatus = vobsmith_register_dvd_stream(handle)
        if cbStatus < 0 {
            errorMessage = "Failed to register DVD stream handler (error \(cbStatus))."
        }

        // Default live preview deinterlace filter
        applyDeinterlaceFilter(enabled: isDeinterlaceEnabled)

        mpv_observe_property(handle, PropertyReply.timePos.rawValue, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropertyReply.duration.rawValue, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropertyReply.pause.rawValue, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropertyReply.eofReached.rawValue, "eof-reached", MPV_FORMAT_FLAG)

        let unmanaged = Unmanaged.passUnretained(self).toOpaque()
        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let controller = Unmanaged<MPVPlayerController>.fromOpaque(ctx).takeUnretainedValue()
            controller.scheduleEventDrain()
        }, unmanaged)
    }

    func loadTitle(
        dvdDevicePath: String,
        titleIndex: Int,
        titleLabel: String,
        sourceFilePath: String? = nil,
        autoPlay: Bool = true
    ) {
        guard let mpv else { return }
        errorMessage = nil
        currentTitleLabel = titleLabel
        currentTime = 0
        duration = 0
        isLoaded = false
        setSubtitleTrack(0)

        let uri = sourceFilePath ?? "vobsmith://\(titleIndex)?path=\(dvdDevicePath)"
        lastLoadedURI = uri
        pendingResumeTime = nil
        previewStopAtSeconds = nil
        needsReloadOnRenderAttach = false

        var pauseFlag: Int32 = autoPlay ? 0 : 1
        mpv_set_property_async(mpv, 0, "pause", MPV_FORMAT_FLAG, &pauseFlag)

        commandAsync(["loadfile", uri, "replace"])
    }

    /// Called when `MPVVideoView` is dismantled (e.g., switching to the Encode Queue view).
    /// Pauses playback and remembers the timestamp so returning to the DVD view seamlessly restores video.
    func handleRenderContextDetached() {
        guard !isShutDown, lastLoadedURI != nil else { return }
        pendingResumeTime = currentTime
        needsReloadOnRenderAttach = true
        pause()
    }

    /// Called when a newly mounted `MPVVideoView` attaches its OpenGL `mpv_render_context`.
    /// Reloads the previously active title at the saved position so libmpv re-initializes video output cleanly.
    func handleRenderContextAttached() {
        guard !isShutDown, needsReloadOnRenderAttach, let uri = lastLoadedURI, let mpv else { return }
        needsReloadOnRenderAttach = false
        var pauseFlag: Int32 = 1
        mpv_set_property_async(mpv, 0, "pause", MPV_FORMAT_FLAG, &pauseFlag)
        commandAsync(["loadfile", uri, "replace"])
    }

    func togglePlayPause() {
        guard let mpv else { return }
        var pauseFlag: Int32 = isPlaying ? 1 : 0
        mpv_set_property_async(mpv, 0, "pause", MPV_FORMAT_FLAG, &pauseFlag)
    }

    func pause() {
        guard let mpv else { return }
        var pauseFlag: Int32 = 1
        mpv_set_property_async(mpv, 0, "pause", MPV_FORMAT_FLAG, &pauseFlag)
    }

    func seek(to seconds: Double) {
        guard mpv != nil else { return }
        previewStopAtSeconds = nil
        let clamped = max(0, seconds)
        commandAsync(["seek", String(format: "%.3f", clamped), "absolute"])
    }

    /// Seeks to `start`, begins playback, and automatically pauses when `currentTime` reaches `end`.
    func previewClip(start: Double, end: Double) {
        guard let mpv else { return }
        let clampedStart = max(0, start)
        previewStopAtSeconds = max(clampedStart + 0.2, end)
        commandAsync(["seek", String(format: "%.3f", clampedStart), "absolute"])
        var pauseFlag: Int32 = 0
        mpv_set_property_async(mpv, 0, "pause", MPV_FORMAT_FLAG, &pauseFlag)
    }

    func seekRelative(_ delta: Double) {
        guard mpv != nil else { return }
        previewStopAtSeconds = nil
        commandAsync(["seek", String(format: "%.3f", delta), "relative"])
    }

    func stepFrame(forward: Bool) {
        guard mpv != nil else { return }
        previewStopAtSeconds = nil
        commandAsync([forward ? "frame-step" : "frame-back-step"])
    }

    func setDeinterlacePreview(_ enabled: Bool) {
        isDeinterlaceEnabled = enabled
        applyDeinterlaceFilter(enabled: enabled)
    }

    private func applyDeinterlaceFilter(enabled: Bool) {
        guard let mpv else { return }
        let filterValue = enabled ? "bwdif=mode=send_field" : ""
        filterValue.withCString { cStr in
            var mutablePtr: UnsafePointer<CChar>? = cStr
            mpv_set_property_async(mpv, 0, "vf", MPV_FORMAT_STRING, &mutablePtr)
        }
    }

    func setMuted(_ muted: Bool) {
        guard let mpv else { return }
        isMuted = muted
        var flag: Int32 = muted ? 1 : 0
        mpv_set_property_async(mpv, 0, "mute", MPV_FORMAT_FLAG, &flag)
    }

    func setVolume(_ newVolume: Double) {
        let clamped = min(max(newVolume, 0.0), 100.0)
        volume = clamped
        guard let mpv else { return }
        var val = clamped
        mpv_set_property_async(mpv, 0, "volume", MPV_FORMAT_DOUBLE, &val)
        if clamped > 0 && isMuted {
            setMuted(false)
        }
    }

    func setAudioTrack(_ trackIndex: Int) {
        guard let mpv else { return }
        let val = "\(trackIndex)"
        val.withCString { cStr in
            var mutablePtr: UnsafePointer<CChar>? = cStr
            mpv_set_property_async(mpv, 0, "aid", MPV_FORMAT_STRING, &mutablePtr)
        }
    }

    /// Sets the active subtitle track (`0` disables subtitles; `1...` selects a 1-based DVD subtitle stream).
    func setSubtitleTrack(_ trackIndex: Int) {
        selectedSubtitleTrack = trackIndex
        guard let mpv else { return }
        let val = trackIndex > 0 ? "\(trackIndex)" : "no"
        val.withCString { cStr in
            var mutablePtr: UnsafePointer<CChar>? = cStr
            mpv_set_property_async(mpv, 0, "sid", MPV_FORMAT_STRING, &mutablePtr)
        }
    }

    func stop() {
        guard mpv != nil else { return }
        lastLoadedURI = nil
        pendingResumeTime = nil
        needsReloadOnRenderAttach = false
        commandAsync(["stop"])
        isLoaded = false
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    func shutdown() {
        guard !isShutDown, let handle = mpv else { return }
        isShutDown = true

        // 1. Tear down the OpenGL render context FIRST (required by libmpv before mpv_terminate_destroy).
        let tearDownRender = onBeforeShutdown
        onBeforeShutdown = nil
        tearDownRender?()

        // 2. Stop wakeup callbacks and drain/barrier the event queue so no background
        //    thread touches `mpv` concurrently during teardown.
        mpv_set_wakeup_callback(handle, nil, nil)
        eventQueue.sync {
            self.mpv = nil
        }

        // 3. Now safe to destroy the mpv handle.
        mpv_terminate_destroy(handle)
    }

    private func commandAsync(_ args: [String]) {
        guard let mpv else { return }
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil {
                free(ptr)
            }
        }
        cArgs.withUnsafeMutableBufferPointer { buf in
            let constPtr = UnsafeMutableRawPointer(buf.baseAddress)?
                .assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            _ = mpv_command_async(mpv, 0, constPtr)
        }
    }

    private nonisolated func scheduleEventDrain() {
        eventQueue.async { [weak self] in
            self?.drainEvents()
        }
    }

    private nonisolated func drainEvents() {
        while true {
            guard let handle = self.mpv else { return }
            guard let eventPtr = mpv_wait_event(handle, 0) else { return }
            let event = eventPtr.pointee
            if event.event_id == MPV_EVENT_NONE {
                break
            }

            switch event.event_id {
            case MPV_EVENT_FILE_LOADED:
                Task { @MainActor in
                    self.isLoaded = true
                    self.errorMessage = nil
                    if let resumeAt = self.pendingResumeTime {
                        self.pendingResumeTime = nil
                        if resumeAt > 0.5 {
                            self.seek(to: resumeAt)
                        }
                    }
                }
            case MPV_EVENT_END_FILE:
                if let data = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee {
                    if data.reason == MPV_END_FILE_REASON_ERROR {
                        let errStr = String(cString: mpv_error_string(data.error))
                        Task { @MainActor in
                            self.errorMessage = "Playback error: \(errStr)"
                            self.isPlaying = false
                        }
                    }
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let prop = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee else { continue }
                guard let reply = PropertyReply(rawValue: event.reply_userdata) else { continue }
                switch reply {
                case .timePos:
                    if prop.format == MPV_FORMAT_DOUBLE, let val = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                        Task { @MainActor in
                            self.currentTime = val
                            if let stopAt = self.previewStopAtSeconds, val >= stopAt - 0.05 {
                                self.previewStopAtSeconds = nil
                                self.pause()
                            }
                        }
                    }
                case .duration:
                    if prop.format == MPV_FORMAT_DOUBLE, let val = prop.data?.assumingMemoryBound(to: Double.self).pointee {
                        Task { @MainActor in
                            self.duration = val
                        }
                    }
                case .pause:
                    if prop.format == MPV_FORMAT_FLAG, let val = prop.data?.assumingMemoryBound(to: Int32.self).pointee {
                        Task { @MainActor in
                            self.isPlaying = (val == 0)
                        }
                    }
                case .eofReached:
                    if prop.format == MPV_FORMAT_FLAG, let val = prop.data?.assumingMemoryBound(to: Int32.self).pointee, val != 0 {
                        Task { @MainActor in
                            self.isPlaying = false
                        }
                    }
                }
            default:
                break
            }
        }
    }
}
