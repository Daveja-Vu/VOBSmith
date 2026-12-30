import Foundation
import AppKit
import UniformTypeIdentifiers

enum SidebarSelection: Hashable {
    case dvd(UUID)
    case queue
}

@MainActor
final class AppState: ObservableObject {
    @Published var sources: [DVDSource] = []
    @Published var sidebarSelection: SidebarSelection?
    @Published var selectedTitleID: UUID?
    @Published var minDurationFilterSeconds: Double = 15.0
    @Published var minDetectedClipSeconds: Double = 30.0
    @Published var hideShortTitles: Bool = true
    @Published var hideExactDuplicates: Bool = true
    @Published var hideClips: Bool = false
    @Published var titleSortOrder: TitleSortOrder = .titleNumber
    @Published var defaultSettings: EncodeSettings = EncodeSettings()
    @Published var customPresets: [EncodePreset] = []
    @Published var statusBanner: String?
    @Published var isPlayerFullScreen: Bool = false
    @Published var mergeSessionID: UUID = UUID()
    @Published var mergeSessionDVDID: UUID?
    @Published var mergeSessionTitles: [DVDTitle] = []
    @Published var sceneDetectionTitleID: UUID?
    @Published var sceneDetectionProgress: Double = 0
    @Published var editingClipID: UUID?

    let player = MPVPlayerController()
    let queueManager = EncodeQueueManager()

    private let settingsKey = "VOBSmith.DefaultEncodeSettings"
    private let customPresetsKey = "VOBSmith.CustomEncodePresets"
    private let titleSortOrderKey = "VOBSmith.DefaultTitleSortOrder"
    private let minDurationKey = "VOBSmith.MinDurationFilterSeconds"
    private let minDetectedClipKey = "VOBSmith.MinDetectedClipSeconds"
    private let hideShortTitlesKey = "VOBSmith.HideShortTitles"
    private let hideDuplicatesKey = "VOBSmith.HideExactDuplicates"
    private let hideClipsKey = "VOBSmith.HideClips"
    private var lastPreviewKey: String?
    private var didEnterNativeFullScreen = false
    private var escapeKeyMonitor: Any?
    private var bannerDismissTask: Task<Void, Never>?
    private var sceneDetectionCancelToken: SceneDetectionCancelToken?
    /// Flushes any debounced text field edits (Output Name, Subfolder Name) into `sources` before queueing/merging.
    var pendingTextFieldCommits: [String: () -> Void] = [:]

    func flushPendingTextFieldEdits() {
        for commit in pendingTextFieldCommits.values {
            commit()
        }
    }

    init() {
        signal(SIGPIPE, SIG_IGN)
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: settingsKey),
           let saved = try? JSONDecoder().decode(EncodeSettings.self, from: data) {
            self.defaultSettings = saved
        }
        if let presetData = defaults.data(forKey: customPresetsKey),
           let savedPresets = try? JSONDecoder().decode([EncodePreset].self, from: presetData) {
            self.customPresets = savedPresets
        }
        self.queueManager.notifyOnComplete = self.defaultSettings.notifyOnQueueComplete
        self.queueManager.playSoundOnComplete = self.defaultSettings.playSoundOnComplete
        self.queueManager.clearQueueOnExit = self.defaultSettings.clearQueueOnExit
        if let rawSort = defaults.string(forKey: titleSortOrderKey),
           let sort = TitleSortOrder(rawValue: rawSort) {
            self.titleSortOrder = sort
        }
        if defaults.object(forKey: minDurationKey) != nil {
            self.minDurationFilterSeconds = max(0, defaults.double(forKey: minDurationKey))
        }
        if defaults.object(forKey: minDetectedClipKey) != nil {
            self.minDetectedClipSeconds = max(1, defaults.double(forKey: minDetectedClipKey))
        }
        if defaults.object(forKey: hideShortTitlesKey) != nil {
            self.hideShortTitles = defaults.bool(forKey: hideShortTitlesKey)
        }
        if defaults.object(forKey: hideDuplicatesKey) != nil {
            self.hideExactDuplicates = defaults.bool(forKey: hideDuplicatesKey)
        }
        if defaults.object(forKey: hideClipsKey) != nil {
            self.hideClips = defaults.bool(forKey: hideClipsKey)
        }
    }

    func saveTitleListPreferences() {
        let defaults = UserDefaults.standard
        defaults.set(titleSortOrder.rawValue, forKey: titleSortOrderKey)
        defaults.set(minDurationFilterSeconds, forKey: minDurationKey)
        defaults.set(minDetectedClipSeconds, forKey: minDetectedClipKey)
        defaults.set(hideShortTitles, forKey: hideShortTitlesKey)
        defaults.set(hideExactDuplicates, forKey: hideDuplicatesKey)
        defaults.set(hideClips, forKey: hideClipsKey)
    }

    func togglePlayerFullScreen() {
        setPlayerFullScreen(!isPlayerFullScreen)
    }

    func setPlayerFullScreen(_ fullScreen: Bool) {
        if fullScreen {
            guard !isPlayerFullScreen else { return }
            isPlayerFullScreen = true

            if escapeKeyMonitor == nil {
                escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    if event.keyCode == 53 { // Escape
                        Task { @MainActor [weak self] in
                            self?.setPlayerFullScreen(false)
                        }
                        return nil
                    }
                    return event
                }
            }

            if let window = NSApp.keyWindow ?? NSApp.mainWindow,
               !window.styleMask.contains(.fullScreen) {
                didEnterNativeFullScreen = true
                // Let SwiftUI apply the full-window player layout before starting the Space transition.
                DispatchQueue.main.async {
                    window.toggleFullScreen(nil)
                }
            } else {
                didEnterNativeFullScreen = false
            }
        } else {
            if let monitor = escapeKeyMonitor {
                NSEvent.removeMonitor(monitor)
                escapeKeyMonitor = nil
            }

            if didEnterNativeFullScreen,
               let window = NSApp.keyWindow ?? NSApp.mainWindow,
               window.styleMask.contains(.fullScreen) {
                // Keep the player expanded during the native full-screen exit animation so the
                // video shrinks proportionally with the window; restore chrome in didExitFullScreen.
                window.toggleFullScreen(nil)
            } else {
                didEnterNativeFullScreen = false
                isPlayerFullScreen = false
            }
        }
    }

    func handleWindowDidExitNativeFullScreen() {
        didEnterNativeFullScreen = false
        if let monitor = escapeKeyMonitor {
            NSEvent.removeMonitor(monitor)
            escapeKeyMonitor = nil
        }
        if isPlayerFullScreen {
            isPlayerFullScreen = false
        }
    }

    func saveDefaultSettings() {
        queueManager.notifyOnComplete = defaultSettings.notifyOnQueueComplete
        queueManager.playSoundOnComplete = defaultSettings.playSoundOnComplete
        queueManager.clearQueueOnExit = defaultSettings.clearQueueOnExit
        if let data = try? JSONEncoder().encode(defaultSettings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    var allPresets: [EncodePreset] {
        EncodePreset.builtInPresets + customPresets
    }

    func showStatusBanner(_ message: String, autoDismissAfter seconds: Double = 4.5) {
        bannerDismissTask?.cancel()
        statusBanner = message
        bannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    func dismissStatusBanner() {
        bannerDismissTask?.cancel()
        bannerDismissTask = nil
        statusBanner = nil
    }

    func saveCustomPreset(name: String, from settings: EncodeSettings) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = customPresets.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            customPresets[idx].settings = settings
        } else {
            customPresets.append(EncodePreset(name: trimmed, isBuiltIn: false, settings: settings))
        }
        persistCustomPresets()
        showStatusBanner("Saved preset \"\(trimmed)\".")
    }

    func deleteCustomPreset(_ id: UUID) {
        customPresets.removeAll { $0.id == id }
        persistCustomPresets()
    }

    func promptAndSaveCustomPreset(from settings: EncodeSettings) {
        let alert = NSAlert()
        alert.messageText = "Save Encode Preset"
        alert.informativeText = "Enter a name for this encode preset:"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "e.g. My Archival Profile"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        if alert.runModal() == .alertFirstButtonReturn {
            saveCustomPreset(name: field.stringValue, from: settings)
        }
    }

    private func persistCustomPresets() {
        if let data = try? JSONEncoder().encode(customPresets) {
            UserDefaults.standard.set(data, forKey: customPresetsKey)
        }
    }

    var selectedDVDIndex: Int? {
        guard case .dvd(let id) = sidebarSelection else { return nil }
        return sources.firstIndex(where: { $0.id == id })
    }

    var selectedDVD: DVDSource? {
        guard let idx = selectedDVDIndex else { return nil }
        return sources[idx]
    }

    var selectedTitle: DVDTitle? {
        guard let dvd = selectedDVD, let titleID = selectedTitleID else { return nil }
        return dvd.titles.first(where: { $0.id == titleID })
    }

    func openFolderPicker() {
        let panel = NSOpenPanel()
        panel.title = "Select DVD Folder(s), ISO/IMG Disc Images, or MPEG-2 MKV Remuxes"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        var types: [UTType] = []
        if let iso = UTType(filenameExtension: "iso") { types.append(iso) }
        if let img = UTType(filenameExtension: "img") { types.append(img) }
        if let mkv = UTType(filenameExtension: "mkv") { types.append(mkv) }
        if !types.isEmpty {
            panel.allowedContentTypes = types
        }
        if panel.runModal() == .OK {
            addFolders(panel.urls)
        }
    }

    func chooseOutputDirectory(for dvdID: UUID) {
        let panel = NSOpenPanel()
        panel.title = "Choose Output Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            if let idx = sources.firstIndex(where: { $0.id == dvdID }) {
                sources[idx].settings.outputDirectoryPath = url.path
            }
            defaultSettings.outputDirectoryPath = url.path
            saveDefaultSettings()
        }
    }

    func addFolders(_ urls: [URL]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var invalidItems: [(name: String, reason: String)] = []
            var totalSkippedMKVs = 0

            for url in urls {
                let discovery = await DVDScanner.discoverSource(at: url)
                switch discovery {
                case .dvd:
                    let candidate = DVDSource(folderURL: url, settings: self.defaultSettings, isScanning: true)
                    if let existing = self.sources.first(where: { $0.dvdDevicePath == candidate.dvdDevicePath }) {
                        self.sidebarSelection = .dvd(existing.id)
                        continue
                    }
                    self.sources.append(candidate)
                    self.sidebarSelection = .dvd(candidate.id)
                    self.scanSource(id: candidate.id)

                case .mkvFiles(let files, let skipped):
                    totalSkippedMKVs += skipped
                    let candidate = DVDSource(
                        folderURL: url,
                        mkvFileURLs: files,
                        settings: self.defaultSettings,
                        isScanning: true
                    )
                    if let existing = self.sources.first(where: { $0.dvdDevicePath == candidate.dvdDevicePath }) {
                        self.sidebarSelection = .dvd(existing.id)
                        continue
                    }
                    self.sources.append(candidate)
                    self.sidebarSelection = .dvd(candidate.id)
                    self.scanSource(id: candidate.id)

                case .invalid(let reason):
                    invalidItems.append((name: url.lastPathComponent, reason: reason))
                }
            }

            if totalSkippedMKVs > 0 {
                self.showStatusBanner("Skipped \(totalSkippedMKVs) non-MPEG-2 .mkv file\(totalSkippedMKVs == 1 ? "" : "s").")
            }

            if !invalidItems.isEmpty {
                self.presentInvalidSourceAlert(invalidItems)
            }
        }
    }

    private func presentInvalidSourceAlert(_ items: [(name: String, reason: String)]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if items.count == 1, let item = items.first {
            alert.messageText = "Not a Valid DVD or MPEG-2 Remux Source"
            alert.informativeText = "“\(item.name)” could not be opened.\n\n\(item.reason)"
        } else {
            alert.messageText = "Some Items Could Not Be Opened"
            let lines = items.prefix(8).map { "• \($0.name)" }.joined(separator: "\n")
            let extra = items.count > 8 ? "\n…and \(items.count - 8) more." : ""
            alert.informativeText = "The following items were skipped because VOBSmith only opens DVD folders (VIDEO_TS), .iso / .img disc images, and MPEG-2 DVD remux .mkv files:\n\n\(lines)\(extra)"
        }
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func removeSource(_ id: UUID) {
        if case .dvd(let activeID) = sidebarSelection, activeID == id {
            player.stop()
            lastPreviewKey = nil
            selectedTitleID = nil
            sidebarSelection = sources.first(where: { $0.id != id }).map { .dvd($0.id) }
        }
        sources.removeAll { $0.id == id }
    }

    func removeAllSources() {
        player.stop()
        lastPreviewKey = nil
        selectedTitleID = nil
        sources.removeAll()
        if case .dvd = sidebarSelection {
            sidebarSelection = nil
        }
    }

    func scanSource(id: UUID) {
        guard let idx = sources.firstIndex(where: { $0.id == id }) else { return }
        let devicePath = sources[idx].dvdDevicePath
        let mkvFiles = sources[idx].mkvFileURLs
        let isMKV = sources[idx].isMKVSource
        sources[idx].isScanning = true
        sources[idx].scanError = nil

        Task {
            do {
                let titles: [DVDTitle]
                if isMKV {
                    let targets = mkvFiles.isEmpty ? [URL(fileURLWithPath: devicePath)] : mkvFiles
                    titles = try await DVDScanner.scanMKVFiles(targets)
                } else {
                    titles = try await DVDScanner.scan(dvdDevicePath: devicePath)
                }
                guard let currentIdx = self.sources.firstIndex(where: { $0.id == id }) else { return }
                self.sources[currentIdx].titles = titles
                self.sources[currentIdx].isScanning = false
                if case .dvd(let activeID) = self.sidebarSelection, activeID == id {
                    if let firstVisible = self.visibleTitles(for: self.sources[currentIdx]).first ?? titles.first {
                        self.selectTitleForPreview(firstVisible, in: self.sources[currentIdx], autoPlay: false)
                    }
                }
                self.detectInterlacing(for: id)
            } catch {
                guard let currentIdx = self.sources.firstIndex(where: { $0.id == id }) else { return }
                self.sources[currentIdx].isScanning = false
                self.sources[currentIdx].scanError = error.localizedDescription
            }
        }
    }

    func detectInterlacing(for dvdID: UUID) {
        guard let idx = sources.firstIndex(where: { $0.id == dvdID }) else { return }
        let devicePath = sources[idx].dvdDevicePath
        let titleRefs = sources[idx].titles.map { ($0.id, $0.index, $0.sourceFilePath, $0.durationSeconds) }
        for tIdx in sources[idx].titles.indices {
            sources[idx].titles[tIdx].interlaceStatus = .analyzing
        }

        Task {
            for (titleID, titleIndex, sourceFilePath, durationSeconds) in titleRefs {
                // Stop early if the user removed this DVD source
                guard self.sources.contains(where: { $0.id == dvdID }) else { return }

                let detected = await InterlaceDetector.detect(
                    dvdDevicePath: devicePath,
                    titleIndex: titleIndex,
                    sourceFilePath: sourceFilePath,
                    durationSeconds: durationSeconds
                )

                guard let dvdIdx = self.sources.firstIndex(where: { $0.id == dvdID }),
                      let tIdx = self.sources[dvdIdx].titles.firstIndex(where: { $0.id == titleID }) else {
                    continue
                }

                self.sources[dvdIdx].titles[tIdx].interlaceStatus = detected

                // Automatically set deinterlacing to Off for progressive titles (and Decomb Bob for mixed)
                // unless the user has already manually set an override.
                if self.sources[dvdIdx].titles[tIdx].deinterlaceOverride == nil {
                    switch detected {
                    case .progressive:
                        self.sources[dvdIdx].titles[tIdx].deinterlaceOverride = .off
                    case .mixed:
                        self.sources[dvdIdx].titles[tIdx].deinterlaceOverride = .decombBob
                    case .interlaced, .unknown, .analyzing:
                        break
                    }
                }

                // If this title is currently loaded in the preview player, sync live bob preview.
                if self.selectedTitleID == titleID {
                    let effective = self.sources[dvdIdx].titles[tIdx].deinterlaceOverride
                        ?? self.sources[dvdIdx].settings.deinterlaceMode
                    self.player.setDeinterlacePreview(effective != .off)
                }
            }
        }
    }

    func visibleTitles(for dvd: DVDSource) -> [DVDTitle] {
        var list = dvd.titles
        if hideExactDuplicates {
            let nonDups = list.filter { $0.duplicateOfTitleIndex == nil }
            if !nonDups.isEmpty {
                list = nonDups
            }
        }
        if hideClips {
            let nonClips = list.filter { $0.subsetOfTitleIndex == nil }
            if !nonClips.isEmpty {
                list = nonClips
            }
        }
        if hideShortTitles {
            let nonShort = list.filter { $0.durationSeconds >= minDurationFilterSeconds }
            if !nonShort.isEmpty {
                list = nonShort
            }
        }
        switch titleSortOrder {
        case .titleNumber:
            return list.sorted { $0.index < $1.index }
        case .discOrder:
            return list.sorted { a, b in
                if a.vtsNumber != b.vtsNumber {
                    return a.vtsNumber < b.vtsNumber
                }
                if a.firstSector != b.firstSector {
                    return a.firstSector < b.firstSector
                }
                if a.totalSectors != b.totalSectors {
                    return a.totalSectors > b.totalSectors
                }
                return a.index < b.index
            }
        case .durationDescending:
            return list.sorted { a, b in
                if a.durationSeconds != b.durationSeconds {
                    return a.durationSeconds > b.durationSeconds
                }
                return a.index < b.index
            }
        }
    }

    func selectTitleForPreview(_ title: DVDTitle, in dvd: DVDSource, autoPlay: Bool? = nil) {
        if selectedTitleID != title.id {
            editingClipID = nil
            selectedTitleID = title.id
        }
        let previewKey = title.sourceFilePath ?? "\(dvd.dvdDevicePath)#\(title.index)"
        let effectiveDeinterlace = title.deinterlaceOverride ?? dvd.settings.deinterlaceMode
        player.setDeinterlacePreview(effectiveDeinterlace != .off)
        guard lastPreviewKey != previewKey else { return }
        lastPreviewKey = previewKey
        let shouldPlay = autoPlay ?? player.isPlaying
        let label = title.sourceTitleName ?? "\(dvd.displayName) — Title \(title.index)"
        player.loadTitle(
            dvdDevicePath: dvd.dvdDevicePath,
            titleIndex: title.index,
            titleLabel: label,
            sourceFilePath: title.sourceFilePath,
            autoPlay: shouldPlay
        )
    }

    // MARK: - Scene Detection & Clip Editing

    func startSceneDetection(for title: DVDTitle, in dvd: DVDSource, mode: SceneDetectionMode) {
        cancelSceneDetection()

        let token = SceneDetectionCancelToken()
        sceneDetectionCancelToken = token
        sceneDetectionTitleID = title.id
        sceneDetectionProgress = 0

        let dvdID = dvd.id
        let titleID = title.id
        let titleIndex = title.index
        let dvdPath = dvd.dvdDevicePath
        let sourceFilePath = title.sourceFilePath
        let duration = title.durationSeconds
        let minClipDur = minDetectedClipSeconds

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let clips = try await SceneDetector.detectScenes(
                    dvdDevicePath: dvdPath,
                    titleIndex: titleIndex,
                    titleDurationSeconds: duration,
                    sourceFilePath: sourceFilePath,
                    mode: mode,
                    minClipDuration: minClipDur,
                    cancelToken: token,
                    onProgress: { [weak self] frac in
                        Task { @MainActor [weak self] in
                            guard let self, self.sceneDetectionTitleID == titleID else { return }
                            self.sceneDetectionProgress = frac
                        }
                    }
                )

                guard self.sceneDetectionTitleID == titleID else { return }
                self.sceneDetectionTitleID = nil
                self.sceneDetectionCancelToken = nil
                self.sceneDetectionProgress = 0

                if clips.count <= 1 {
                    self.showStatusBanner("No black-frame scene breaks found in Title \(titleIndex).")
                    return
                }

                if let dIdx = self.sources.firstIndex(where: { $0.id == dvdID }),
                   let tIdx = self.sources[dIdx].titles.firstIndex(where: { $0.id == titleID }) {
                    self.sources[dIdx].titles[tIdx].savedClips = clips
                    self.sources[dIdx].titles[tIdx].clipStartSeconds = nil
                    self.sources[dIdx].titles[tIdx].clipEndSeconds = nil
                    self.editingClipID = nil
                    self.showStatusBanner("Detected \(clips.count) scenes in Title \(titleIndex).")
                }
            } catch SceneDetectionError.cancelled {
                if self.sceneDetectionTitleID == titleID {
                    self.sceneDetectionTitleID = nil
                    self.sceneDetectionCancelToken = nil
                    self.sceneDetectionProgress = 0
                }
            } catch {
                if self.sceneDetectionTitleID == titleID {
                    self.sceneDetectionTitleID = nil
                    self.sceneDetectionCancelToken = nil
                    self.sceneDetectionProgress = 0
                }
                self.showStatusBanner(error.localizedDescription)
            }
        }
    }

    func cancelSceneDetection() {
        sceneDetectionCancelToken?.cancel()
        sceneDetectionCancelToken = nil
        sceneDetectionTitleID = nil
        sceneDetectionProgress = 0
    }

    func beginEditingClip(_ clip: ClipRange, in titleID: UUID, dvdID: UUID) {
        guard let dIdx = sources.firstIndex(where: { $0.id == dvdID }),
              let tIdx = sources[dIdx].titles.firstIndex(where: { $0.id == titleID }) else { return }
        editingClipID = clip.id
        sources[dIdx].titles[tIdx].clipStartSeconds = clip.startSeconds
        sources[dIdx].titles[tIdx].clipEndSeconds = clip.endSeconds
        player.seek(to: clip.startSeconds)
    }

    func commitEditingClip(in titleID: UUID, dvdID: UUID) {
        guard let editID = editingClipID,
              let dIdx = sources.firstIndex(where: { $0.id == dvdID }),
              let tIdx = sources[dIdx].titles.firstIndex(where: { $0.id == titleID }) else { return }

        let start = sources[dIdx].titles[tIdx].effectiveClipStart
        let end = sources[dIdx].titles[tIdx].effectiveClipEnd
        if end > start + 0.25,
           let cIdx = sources[dIdx].titles[tIdx].savedClips.firstIndex(where: { $0.id == editID }) {
            sources[dIdx].titles[tIdx].savedClips[cIdx].startSeconds = start
            sources[dIdx].titles[tIdx].savedClips[cIdx].endSeconds = end
            sources[dIdx].titles[tIdx].savedClips.sort { $0.startSeconds < $1.startSeconds }
        }
        sources[dIdx].titles[tIdx].clipStartSeconds = nil
        sources[dIdx].titles[tIdx].clipEndSeconds = nil
        editingClipID = nil
    }

    func cancelEditingClip(in titleID: UUID, dvdID: UUID) {
        if let dIdx = sources.firstIndex(where: { $0.id == dvdID }),
           let tIdx = sources[dIdx].titles.firstIndex(where: { $0.id == titleID }) {
            sources[dIdx].titles[tIdx].clipStartSeconds = nil
            sources[dIdx].titles[tIdx].clipEndSeconds = nil
        }
        editingClipID = nil
    }

    func mergeClipWithNext(clipID: UUID, in titleID: UUID, dvdID: UUID) {
        guard let dIdx = sources.firstIndex(where: { $0.id == dvdID }),
              let tIdx = sources[dIdx].titles.firstIndex(where: { $0.id == titleID }),
              let cIdx = sources[dIdx].titles[tIdx].savedClips.firstIndex(where: { $0.id == clipID }),
              cIdx + 1 < sources[dIdx].titles[tIdx].savedClips.count else { return }

        let nextClip = sources[dIdx].titles[tIdx].savedClips[cIdx + 1]
        sources[dIdx].titles[tIdx].savedClips[cIdx].endSeconds = max(
            sources[dIdx].titles[tIdx].savedClips[cIdx].endSeconds,
            nextClip.endSeconds
        )
        sources[dIdx].titles[tIdx].savedClips.remove(at: cIdx + 1)
        if editingClipID == nextClip.id || editingClipID == clipID {
            editingClipID = nil
            sources[dIdx].titles[tIdx].clipStartSeconds = nil
            sources[dIdx].titles[tIdx].clipEndSeconds = nil
        }
    }

    func splitClipAtPlayhead(clipID: UUID, in titleID: UUID, dvdID: UUID) {
        guard let dIdx = sources.firstIndex(where: { $0.id == dvdID }),
              let tIdx = sources[dIdx].titles.firstIndex(where: { $0.id == titleID }),
              let cIdx = sources[dIdx].titles[tIdx].savedClips.firstIndex(where: { $0.id == clipID }) else { return }

        let clip = sources[dIdx].titles[tIdx].savedClips[cIdx]
        let splitTime = player.currentTime
        guard splitTime > clip.startSeconds + 1.0 && splitTime < clip.endSeconds - 1.0 else {
            showStatusBanner("Move the playhead inside the clip (at least 1s from its edges) to split it.")
            return
        }

        let nextColor = (sources[dIdx].titles[tIdx].savedClips.map(\.colorIndex).max() ?? -1) + 1
        let secondHalf = ClipRange(
            startSeconds: splitTime,
            endSeconds: clip.endSeconds,
            customName: "",
            colorIndex: nextColor
        )
        sources[dIdx].titles[tIdx].savedClips[cIdx].endSeconds = splitTime
        sources[dIdx].titles[tIdx].savedClips.insert(secondHalf, at: cIdx + 1)

        if editingClipID == clipID {
            editingClipID = nil
            sources[dIdx].titles[tIdx].clipStartSeconds = nil
            sources[dIdx].titles[tIdx].clipEndSeconds = nil
        }
        showStatusBanner("Split clip at \(DVDChapter.formatTime(splitTime)).")
    }

    func prepareMergeSession(for dvd: DVDSource, titles: [DVDTitle]) {
        flushPendingTextFieldEdits()
        let latestDVD = sources.first(where: { $0.id == dvd.id }) ?? dvd
        let titleIDs = Set(titles.map(\.id))
        let latestTitles = latestDVD.titles.filter { titleIDs.contains($0.id) }
        mergeSessionDVDID = latestDVD.id
        mergeSessionTitles = latestTitles.isEmpty ? titles : latestTitles
        mergeSessionID = UUID()
    }

    @discardableResult
    func enqueueMergedTitles(config: MergeConfig, outputBaseName: String, for dvdID: UUID) -> Bool {
        flushPendingTextFieldEdits()
        guard let dvd = sources.first(where: { $0.id == dvdID }),
              config.segments.count >= 2 else { return false }

        let baseDir = URL(fileURLWithPath: dvd.settings.outputDirectoryPath)
        let targetDir = dvd.settings.createDVDSubfolder
            ? baseDir.appendingPathComponent(dvd.effectiveSubfolderName, isDirectory: true)
            : baseDir

        let cleanName = DVDTitle.sanitizeFilename(outputBaseName.isEmpty ? dvd.displayName : outputBaseName)
        let rawURL = targetDir.appendingPathComponent("\(cleanName).\(dvd.settings.container.fileExtension)")
        let rawPath = rawURL.path

        let pendingQueuePaths = Set(
            queueManager.jobs
                .filter { $0.status == .queued || $0.status == .encoding }
                .map(\.outputFilePath)
        )

        var allowOverwrite = false
        var finalPath = rawPath
        let hasConflict = FileManager.default.fileExists(atPath: rawPath) || pendingQueuePaths.contains(rawPath)
        if hasConflict {
            switch defaultSettings.overwritePolicy {
            case .keepBoth:
                finalPath = EncodeQueueManager.uniqueOutputPath(for: rawPath, avoiding: pendingQueuePaths)
            case .overwrite:
                allowOverwrite = true
            case .ask:
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "\"\(rawURL.lastPathComponent)\" already exists."
                alert.informativeText = "Do you want to keep both files by auto-numbering the merged encode, or overwrite the existing file?"
                alert.addButton(withTitle: "Keep Both (Auto-Number)")
                alert.addButton(withTitle: "Overwrite Existing")
                alert.addButton(withTitle: "Cancel")
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    finalPath = EncodeQueueManager.uniqueOutputPath(for: rawPath, avoiding: pendingQueuePaths)
                case .alertSecondButtonReturn:
                    allowOverwrite = true
                default:
                    return false
                }
            }
        }

        let totalDur = config.segments.reduce(0.0) { $0 + $1.durationSeconds }
        let job = QueueJob(
            id: UUID(),
            dvdName: dvd.displayName,
            dvdDevicePath: dvd.dvdDevicePath,
            titleIndex: config.segments[0].titleIndex,
            titleDurationSeconds: totalDur,
            outputFilePath: finalPath,
            settings: dvd.settings,
            effectiveDeinterlace: dvd.settings.deinterlaceMode,
            audioTrackNumber: config.segments[0].audioTrackNumber,
            subtitleTracks: [],
            allowOverwrite: allowOverwrite,
            mergeConfig: config
        )

        let autoStart = defaultSettings.autoStartQueue
        queueManager.enqueue([job], autoStart: autoStart)
        if autoStart {
            showStatusBanner("Queued merged file (\(config.segments.count) titles) from \(dvd.displayName).")
        } else {
            showStatusBanner("Added merged file (\(config.segments.count) titles) to the queue (click Start Queue when ready).")
        }
        var updatedDefaults = dvd.settings
        updatedDefaults.autoStartQueue = defaultSettings.autoStartQueue
        updatedDefaults.clearQueueOnExit = defaultSettings.clearQueueOnExit
        updatedDefaults.overwritePolicy = defaultSettings.overwritePolicy
        defaultSettings = updatedDefaults
        saveDefaultSettings()
        return true
    }

    func enqueueSingleTitle(_ title: DVDTitle, for dvdID: UUID) {
        flushPendingTextFieldEdits()
        if editingClipID != nil {
            commitEditingClip(in: title.id, dvdID: dvdID)
        }
        guard let dvd = sources.first(where: { $0.id == dvdID }) else { return }
        let latestTitle = dvd.titles.first(where: { $0.id == title.id }) ?? title
        enqueueTitles([latestTitle], for: dvd)
    }

    func enqueueSelectedTitles(for dvdID: UUID) {
        flushPendingTextFieldEdits()
        if editingClipID != nil, let selID = selectedTitleID {
            commitEditingClip(in: selID, dvdID: dvdID)
        }
        guard let dvd = sources.first(where: { $0.id == dvdID }) else { return }
        let selected = visibleTitles(for: dvd).filter { $0.isSelected }
        guard !selected.isEmpty else {
            showStatusBanner("Select at least one title to add to the queue.")
            return
        }
        enqueueTitles(selected, for: dvd)
    }

    private func enqueueTitles(_ titles: [DVDTitle], for dvd: DVDSource) {
        let baseDir = URL(fileURLWithPath: dvd.settings.outputDirectoryPath)
        let targetDir = dvd.settings.createDVDSubfolder
            ? baseDir.appendingPathComponent(dvd.effectiveSubfolderName, isDirectory: true)
            : baseDir
        let fileExt = dvd.settings.effectiveContainer.fileExtension

        let pendingQueuePaths = Set(
            queueManager.jobs
                .filter { $0.status == .queued || $0.status == .encoding }
                .map(\.outputFilePath)
        )

        struct PlannedItem {
            let title: DVDTitle
            let outputPath: String
            let startChapter: Int?
            let endChapter: Int?
            let clipStartSeconds: Double?
            let clipEndSeconds: Double?
            let combinedClips: [ClipRange]?
            let durationSeconds: Double
        }

        var planned: [PlannedItem] = []
        var conflictingFilenames: [String] = []
        var seenInBatch = Set<String>()

        for title in titles {
            let baseName = title.effectiveOutputBaseName(dvdName: dvd.displayName)
            if title.hasAnyClips {
                let clips = title.allClipsForQueue
                if title.combineClipsIntoSingleFile && clips.count > 1 {
                    let fileURL = targetDir.appendingPathComponent("\(baseName).\(fileExt)")
                    let path = fileURL.path
                    let totalDur = clips.reduce(0.0) { $0 + $1.durationSeconds }
                    planned.append(PlannedItem(
                        title: title,
                        outputPath: path,
                        startChapter: nil,
                        endChapter: nil,
                        clipStartSeconds: nil,
                        clipEndSeconds: nil,
                        combinedClips: clips,
                        durationSeconds: max(1, totalDur)
                    ))
                    let existsOnDisk = FileManager.default.fileExists(atPath: path)
                    let existsInQueue = pendingQueuePaths.contains(path) || seenInBatch.contains(path)
                    if existsOnDisk || existsInQueue {
                        conflictingFilenames.append(fileURL.lastPathComponent)
                    }
                    seenInBatch.insert(path)
                } else {
                    for (clipIdx, clip) in clips.enumerated() {
                        let trimmedClipName = clip.customName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let stem: String
                        if !trimmedClipName.isEmpty {
                            stem = DVDTitle.sanitizeFilename(trimmedClipName)
                        } else if clips.count == 1 {
                            stem = baseName
                        } else {
                            stem = String(format: "%@ - Clip %02d", baseName, clipIdx + 1)
                        }
                        let fileURL = targetDir.appendingPathComponent("\(stem).\(fileExt)")
                        let path = fileURL.path
                        planned.append(PlannedItem(
                            title: title,
                            outputPath: path,
                            startChapter: nil,
                            endChapter: nil,
                            clipStartSeconds: clip.startSeconds,
                            clipEndSeconds: clip.endSeconds,
                            combinedClips: nil,
                            durationSeconds: clip.durationSeconds
                        ))
                        let existsOnDisk = FileManager.default.fileExists(atPath: path)
                        let existsInQueue = pendingQueuePaths.contains(path) || seenInBatch.contains(path)
                        if existsOnDisk || existsInQueue {
                            conflictingFilenames.append(fileURL.lastPathComponent)
                        }
                        seenInBatch.insert(path)
                    }
                }
            } else if title.splitByChapter && title.chapters.count > 1 {
                let maxCh = title.chapters.count
                let startCh = max(1, min(title.startChapter ?? 1, maxCh))
                let endCh = max(startCh, min(title.endChapter ?? maxCh, maxCh))
                for ch in startCh...endCh {
                    let chName = String(format: "%@ - Ch %02d.%@", baseName, ch, fileExt)
                    let fileURL = targetDir.appendingPathComponent(chName)
                    let path = fileURL.path
                    let chDur = (ch - 1 < title.chapters.count) ? title.chapters[ch - 1].durationSeconds : title.durationSeconds
                    planned.append(PlannedItem(
                        title: title,
                        outputPath: path,
                        startChapter: ch,
                        endChapter: ch,
                        clipStartSeconds: nil,
                        clipEndSeconds: nil,
                        combinedClips: nil,
                        durationSeconds: max(1, chDur)
                    ))
                    let existsOnDisk = FileManager.default.fileExists(atPath: path)
                    let existsInQueue = pendingQueuePaths.contains(path) || seenInBatch.contains(path)
                    if existsOnDisk || existsInQueue {
                        conflictingFilenames.append(fileURL.lastPathComponent)
                    }
                    seenInBatch.insert(path)
                }
            } else {
                let fileURL = targetDir.appendingPathComponent("\(baseName).\(fileExt)")
                let path = fileURL.path
                planned.append(PlannedItem(
                    title: title,
                    outputPath: path,
                    startChapter: title.startChapter,
                    endChapter: title.endChapter,
                    clipStartSeconds: nil,
                    clipEndSeconds: nil,
                    combinedClips: nil,
                    durationSeconds: title.durationSeconds
                ))
                let existsOnDisk = FileManager.default.fileExists(atPath: path)
                let existsInQueue = pendingQueuePaths.contains(path) || seenInBatch.contains(path)
                if existsOnDisk || existsInQueue {
                    conflictingFilenames.append(fileURL.lastPathComponent)
                }
                seenInBatch.insert(path)
            }
        }

        enum Resolution {
            case keepBoth
            case overwrite
            case cancel
        }

        var resolution: Resolution = .overwrite
        if !conflictingFilenames.isEmpty {
            switch defaultSettings.overwritePolicy {
            case .keepBoth:
                resolution = .keepBoth
            case .overwrite:
                resolution = .overwrite
            case .ask:
                let alert = NSAlert()
                alert.alertStyle = .warning
                if conflictingFilenames.count == 1 {
                    alert.messageText = "\"\(conflictingFilenames[0])\" already exists."
                    alert.informativeText = "Do you want to keep both files by auto-numbering the new output, or overwrite the existing file?"
                } else {
                    let preview = conflictingFilenames.prefix(4).joined(separator: "\n• ")
                    let extra = conflictingFilenames.count > 4 ? "\n• …and \(conflictingFilenames.count - 4) more" : ""
                    alert.messageText = "\(conflictingFilenames.count) output files already exist."
                    alert.informativeText = "• \(preview)\(extra)\n\nDo you want to keep both files by auto-numbering the new outputs, or overwrite the existing files?"
                }
                alert.addButton(withTitle: "Keep Both (Auto-Number)")
                alert.addButton(withTitle: "Overwrite Existing")
                alert.addButton(withTitle: "Cancel")

                let response = alert.runModal()
                switch response {
                case .alertFirstButtonReturn:
                    resolution = .keepBoth
                case .alertSecondButtonReturn:
                    resolution = .overwrite
                default:
                    resolution = .cancel
                }
            }
        }

        if resolution == .cancel {
            return
        }

        var reservedPaths = pendingQueuePaths
        let allowOverwrite = (resolution == .overwrite)

        let jobs: [QueueJob] = planned.map { item in
            let finalPath: String
            if resolution == .keepBoth {
                finalPath = EncodeQueueManager.uniqueOutputPath(for: item.outputPath, avoiding: reservedPaths)
            } else {
                finalPath = item.outputPath
            }
            reservedPaths.insert(finalPath)

            let deint = item.title.deinterlaceOverride ?? dvd.settings.deinterlaceMode
            return QueueJob(
                id: UUID(),
                dvdName: dvd.displayName,
                dvdDevicePath: dvd.dvdDevicePath,
                sourceFilePath: item.title.sourceFilePath,
                titleIndex: item.title.index,
                titleDurationSeconds: item.durationSeconds,
                outputFilePath: finalPath,
                settings: dvd.settings,
                effectiveDeinterlace: deint,
                audioTrackNumber: item.title.effectiveAudioTrackNumber,
                allAudioTrackNumbers: item.title.audioTracks.map(\.trackNumber),
                subtitleTracks: item.title.subtitleTracks,
                startChapter: item.startChapter,
                endChapter: item.endChapter,
                clipStartSeconds: item.clipStartSeconds,
                clipEndSeconds: item.clipEndSeconds,
                combinedClips: item.combinedClips,
                chapters: item.title.chapters,
                allowOverwrite: allowOverwrite
            )
        }

        let autoStart = defaultSettings.autoStartQueue
        queueManager.enqueue(jobs, autoStart: autoStart)
        let noun = dvd.settings.processingMode == .remux ? "remux" : "encode"
        if autoStart {
            showStatusBanner("Added \(jobs.count) \(noun) job\(jobs.count == 1 ? "" : "s") from \(dvd.displayName) to the queue.")
        } else {
            showStatusBanner("Added \(jobs.count) \(noun) job\(jobs.count == 1 ? "" : "s") to the queue (click Start Queue when ready).")
        }
        var updatedDefaults = dvd.settings
        updatedDefaults.autoStartQueue = defaultSettings.autoStartQueue
        updatedDefaults.clearQueueOnExit = defaultSettings.clearQueueOnExit
        updatedDefaults.overwritePolicy = defaultSettings.overwritePolicy
        defaultSettings = updatedDefaults
        saveDefaultSettings()
    }
}
