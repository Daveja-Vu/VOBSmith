import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class ContentViewState: ObservableObject {
    @Published var isDropTargeted = false
    @Published var columnVisibility: NavigationSplitViewVisibility = .all
}

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var queueManager: EncodeQueueManager
    @StateObject private var viewState = ContentViewState()

    var body: some View {
        NavigationSplitView(columnVisibility: $viewState.columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            detailContent
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: appState.isPlayerFullScreen) { _, fullScreen in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                viewState.columnVisibility = fullScreen ? .detailOnly : .all
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            appState.handleWindowDidExitNativeFullScreen()
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    appState.openFolderPicker()
                } label: {
                    Label("Add DVD / ISO / MKV", systemImage: "folder.badge.plus")
                }
                .help("Open DVD / VIDEO_TS folders, .iso/.img disc images, or MPEG-2 .mkv remuxes (⌘O)")

                if queueManager.isProcessing, let active = queueManager.activeJob {
                    Button {
                        appState.sidebarSelection = .queue
                    } label: {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("\(Int((active.progress * 100).rounded()))% • \(String(format: "%.0f", active.currentFPS)) fps")
                                .font(.caption.monospacedDigit())
                        }
                    }
                    .help("Show active encode queue")
                }

                SettingsLink {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Open default encode & subtitle settings (⌘,)")
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $viewState.isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .overlay {
            if viewState.isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $appState.sidebarSelection) {
            Section {
                ForEach(appState.sources) { dvd in
                    HStack(spacing: 8) {
                        Image(systemName: "opticaldisc")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dvd.displayName)
                                .lineLimit(1)
                            if dvd.isScanning {
                                Text("Scanning…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else if dvd.scanError != nil {
                                Text("Scan failed")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            } else {
                                let analyzingCount = dvd.titles.filter { $0.interlaceStatus == .analyzing }.count
                                if analyzingCount > 0 {
                                    let doneCount = dvd.titles.count - analyzingCount
                                    Text("Analyzing \(doneCount)/\(dvd.titles.count)…")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    let visible = appState.visibleTitles(for: dvd)
                                    let selCount = visible.filter(\.isSelected).count
                                    let hiddenCount = max(0, dvd.titles.count - visible.count)
                                    let hiddenSuffix = hiddenCount > 0 ? " (\(hiddenCount) hidden)" : ""
                                    Text("\(selCount)/\(visible.count) selected\(hiddenSuffix)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Spacer()
                        if dvd.isScanning || dvd.titles.contains(where: { $0.interlaceStatus == .analyzing }) {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .tag(SidebarSelection.dvd(dvd.id))
                    .contextMenu {
                        Button("Rescan DVD") {
                            appState.scanSource(id: dvd.id)
                        }
                        Divider()
                        Button("Remove", role: .destructive) {
                            appState.removeSource(dvd.id)
                        }
                        if appState.sources.count > 1 {
                            Button("Remove All DVD Sources", role: .destructive) {
                                appState.removeAllSources()
                            }
                        }
                    }
                }
            } header: {
                Text("DVD Sources")
            }
            .collapsible(false)

            Section("Encoding") {
                HStack {
                    Label("Encode Queue", systemImage: "list.bullet.rectangle")
                    Spacer()
                    if queueManager.isProcessing {
                        Text("Running")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    } else if queueManager.queuedCount > 0 {
                        Text("\(queueManager.queuedCount)")
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                }
                .tag(SidebarSelection.queue)
            }
            .collapsible(false)
            }
            .listStyle(.sidebar)

            if !appState.sources.isEmpty {
                Divider()
                HStack {
                    Button(role: .destructive) {
                        appState.removeAllSources()
                    } label: {
                        Label("Clear All Sources", systemImage: "trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove all loaded DVD sources")
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch appState.sidebarSelection {
        case .dvd(let dvdID):
            if let dvdBinding = bindingForDVD(id: dvdID) {
                DVDWorkspaceView(dvd: dvdBinding)
                    .id(dvdID)
            } else {
                emptyStateView
            }
        case .queue:
            QueueView(queueManager: queueManager)
        case nil:
            emptyStateView
        }
    }

    private func bindingForDVD(id: UUID) -> Binding<DVDSource>? {
        guard let initial = appState.sources.first(where: { $0.id == id }) else {
            return nil
        }
        return Binding<DVDSource>(
            get: {
                appState.sources.first(where: { $0.id == id }) ?? initial
            },
            set: { newValue in
                if let idx = appState.sources.firstIndex(where: { $0.id == id }) {
                    appState.sources[idx] = newValue
                }
            }
        )
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("Welcome to VOBSmith", systemImage: "opticaldisc")
        } description: {
            Text("Drag and drop VIDEO_TS folders, .iso/.img disc images, or MPEG-2 .mkv remuxes here to preview titles live and queue encodes or lossless remuxes.")
        } actions: {
            Button {
                appState.openFolderPicker()
            } label: {
                Label("Add DVD, ISO, or MKV…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            if BinaryLocator.findHandBrakeCLI() == nil {
                Label("HandBrakeCLI not found — install with `brew install handbrake`.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.top, 6)
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }

        let group = DispatchGroup()
        let lock = NSLock()
        var collectedURLs: [URL] = []

        for provider in fileProviders {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                lock.lock()
                collectedURLs.append(url)
                lock.unlock()
            }
        }

        group.notify(queue: .main) {
            let urls = collectedURLs
            guard !urls.isEmpty else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                appState.addFolders(urls)
            }
        }
        return true
    }
}

@MainActor
private final class DVDWorkspaceLayoutState: ObservableObject {
    private static let titleListWidthKey = "VOBSmith.TitleListWidth"
    private static let videoHeightKey = "VOBSmith.VideoPreviewHeight"

    @Published var titleListWidth: CGFloat
    var dragStartWidth: CGFloat?
    @Published var videoHeight: CGFloat
    var dragStartHeight: CGFloat?

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.titleListWidthKey) != nil {
            self.titleListWidth = min(max(CGFloat(defaults.double(forKey: Self.titleListWidthKey)), 260), 540)
        } else {
            self.titleListWidth = 330
        }
        if defaults.object(forKey: Self.videoHeightKey) != nil {
            self.videoHeight = min(max(CGFloat(defaults.double(forKey: Self.videoHeightKey)), 180), 680)
        } else {
            self.videoHeight = 320
        }
    }

    func saveTitleListWidth() {
        UserDefaults.standard.set(Double(titleListWidth), forKey: Self.titleListWidthKey)
    }

    func saveVideoHeight() {
        UserDefaults.standard.set(Double(videoHeight), forKey: Self.videoHeightKey)
    }
}

struct DVDWorkspaceView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @Binding var dvd: DVDSource
    @StateObject private var layoutState = DVDWorkspaceLayoutState()

    private func bindingForTitle(id: UUID) -> Binding<DVDTitle>? {
        guard let initial = dvd.titles.first(where: { $0.id == id }) else {
            return nil
        }
        return Binding<DVDTitle>(
            get: {
                dvd.titles.first(where: { $0.id == id }) ?? initial
            },
            set: { newValue in
                if let idx = dvd.titles.firstIndex(where: { $0.id == id }) {
                    dvd.titles[idx] = newValue
                }
            }
        )
    }

    private var selectedTitleBinding: Binding<DVDTitle>? {
        guard let selectedID = appState.selectedTitleID else { return nil }
        return bindingForTitle(id: selectedID)
    }

    var body: some View {
        HStack(spacing: 0) {
            if !appState.isPlayerFullScreen {
                titleListPane
                    .frame(width: layoutState.titleListWidth)

                // Draggable vertical divider to resize the title list pane smoothly
                ZStack {
                    Divider()
                    Color.clear
                        .frame(width: 7)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering {
                                NSCursor.resizeLeftRight.push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .onChanged { value in
                                    if layoutState.dragStartWidth == nil {
                                        layoutState.dragStartWidth = layoutState.titleListWidth
                                    }
                                    let proposed = (layoutState.dragStartWidth ?? 330) + value.translation.width
                                    layoutState.titleListWidth = min(max(proposed, 260), 540)
                                }
                                .onEnded { _ in
                                    layoutState.dragStartWidth = nil
                                    layoutState.saveTitleListWidth()
                                }
                        )
                }
                .frame(width: 7)
            }

            VStack(spacing: 0) {
                TitlePreviewPanel(
                    player: appState.player,
                    dvd: dvd,
                    selectedTitle: appState.selectedTitle,
                    isFullScreen: appState.isPlayerFullScreen,
                    videoHeight: layoutState.videoHeight,
                    editingClipID: appState.editingClipID,
                    onToggleFullScreen: {
                        appState.togglePlayerFullScreen()
                    },
                    onSetClipIn: { time in
                        guard let selID = appState.selectedTitleID,
                              let idx = dvd.titles.firstIndex(where: { $0.id == selID }) else { return }
                        let clamped = max(0, min(time, dvd.titles[idx].durationSeconds))
                        dvd.titles[idx].clipStartSeconds = clamped
                        if let existingEnd = dvd.titles[idx].clipEndSeconds, existingEnd <= clamped {
                            dvd.titles[idx].clipEndSeconds = nil
                        }
                    },
                    onSetClipOut: { time in
                        guard let selID = appState.selectedTitleID,
                              let idx = dvd.titles.firstIndex(where: { $0.id == selID }) else { return }
                        let clamped = max(0, min(time, dvd.titles[idx].durationSeconds))
                        dvd.titles[idx].clipEndSeconds = clamped
                        if let existingStart = dvd.titles[idx].clipStartSeconds, existingStart >= clamped {
                            dvd.titles[idx].clipStartSeconds = nil
                        }
                    },
                    onAddClip: {
                        guard let selID = appState.selectedTitleID,
                              let idx = dvd.titles.firstIndex(where: { $0.id == selID }),
                              dvd.titles[idx].hasCustomClipRange else { return }
                        if appState.editingClipID != nil {
                            appState.commitEditingClip(in: selID, dvdID: dvd.id)
                            return
                        }
                        let start = dvd.titles[idx].effectiveClipStart
                        let end = dvd.titles[idx].effectiveClipEnd
                        guard end > start + 0.25 else { return }
                        let nextColor = (dvd.titles[idx].savedClips.map(\.colorIndex).max() ?? -1) + 1
                        dvd.titles[idx].savedClips.append(ClipRange(startSeconds: start, endSeconds: end, colorIndex: nextColor))
                        dvd.titles[idx].savedClips.sort { $0.startSeconds < $1.startSeconds }
                        dvd.titles[idx].clipStartSeconds = nil
                        dvd.titles[idx].clipEndSeconds = nil
                    },
                    onClearClip: {
                        guard let selID = appState.selectedTitleID else { return }
                        appState.cancelEditingClip(in: selID, dvdID: dvd.id)
                    }
                )

                if !appState.isPlayerFullScreen {
                    // Draggable horizontal divider to resize the video preview height smoothly
                    ZStack {
                        Divider()
                        Color.clear
                            .frame(height: 7)
                            .contentShape(Rectangle())
                            .onHover { hovering in
                                if hovering {
                                    NSCursor.resizeUpDown.push()
                                } else {
                                    NSCursor.pop()
                                }
                            }
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { value in
                                        if layoutState.dragStartHeight == nil {
                                            layoutState.dragStartHeight = layoutState.videoHeight
                                        }
                                        let proposed = (layoutState.dragStartHeight ?? 320) + value.translation.height
                                        layoutState.videoHeight = min(max(proposed, 180), 680)
                                    }
                                    .onEnded { _ in
                                        layoutState.dragStartHeight = nil
                                        layoutState.saveVideoHeight()
                                    }
                            )
                    }
                    .frame(height: 7)

                    EncodeSettingsPanel(dvd: $dvd, selectedTitle: selectedTitleBinding)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: appState.selectedTitleID) { _, newID in
            guard let newID,
                  let title = dvd.titles.first(where: { $0.id == newID }) else { return }
            appState.selectTitleForPreview(title, in: dvd)
        }
        .onChange(of: dvd.id) { _, _ in
            if let currentID = appState.selectedTitleID,
               dvd.titles.contains(where: { $0.id == currentID }) {
                return
            }
            if let first = appState.visibleTitles(for: dvd).first ?? dvd.titles.first {
                appState.selectTitleForPreview(first, in: dvd, autoPlay: false)
            }
        }
        .overlay(alignment: .bottom) {
            if let banner = appState.statusBanner {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(banner)
                        .font(.callout)
                    Spacer()
                    Button("View Queue") {
                        appState.sidebarSelection = .queue
                        appState.dismissStatusBanner()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button {
                        appState.dismissStatusBanner()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .modifier(GlassSurfaceModifier(cornerRadius: 12))
                .shadow(radius: 8)
                .padding(16)
            }
        }
    }

    private var titleListPane: some View {
        VStack(spacing: 0) {
            // Compact filter & selection header
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(dvd.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    let analyzingCount = dvd.titles.filter { $0.interlaceStatus == .analyzing }.count
                    if dvd.isScanning {
                        Text("Scanning DVD structure…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if analyzingCount > 0 {
                        let doneCount = dvd.titles.count - analyzingCount
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Analyzing interlacing (\(doneCount)/\(dvd.titles.count))…")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        let visible = appState.visibleTitles(for: dvd)
                        let hiddenCount = max(0, dvd.titles.count - visible.count)
                        let hiddenSuffix = hiddenCount > 0 ? " (\(hiddenCount) hidden)" : ""
                        Text("\(visible.filter(\.isSelected).count) of \(visible.count) titles selected\(hiddenSuffix)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                TitleListFilterMenu(
                    dvdID: dvd.id,
                    sortOrder: $appState.titleSortOrder,
                    hideDuplicates: $appState.hideExactDuplicates,
                    hideClips: $appState.hideClips,
                    hideShortTitles: $appState.hideShortTitles,
                    minDurationSeconds: appState.minDurationFilterSeconds,
                    onSelectAll: {
                        let visibleIDs = Set(appState.visibleTitles(for: dvd).map(\.id))
                        for i in dvd.titles.indices where visibleIDs.contains(dvd.titles[i].id) {
                            dvd.titles[i].isSelected = true
                        }
                    },
                    onDeselectAll: {
                        for i in dvd.titles.indices {
                            dvd.titles[i].isSelected = false
                        }
                    }
                )
                .equatable()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if dvd.isScanning {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning VIDEO_TS titles…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = dvd.scanError {
                ContentUnavailableView {
                    Label("Scan Failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry Scan") {
                        appState.scanSource(id: dvd.id)
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                List(selection: $appState.selectedTitleID) {
                    ForEach(appState.visibleTitles(for: dvd)) { title in
                        if let titleBinding = bindingForTitle(id: title.id) {
                            TitleRowView(
                                title: titleBinding,
                                defaultDeinterlace: dvd.settings.deinterlaceMode,
                                showVTS: appState.titleSortOrder == .discOrder
                            )
                            .tag(title.id)
                        }
                    }
                }
                .listStyle(.inset)

                Divider()

                // Always-visible batch action bar pinned at the bottom of the title list
                let selectedTitles = appState.visibleTitles(for: dvd).filter(\.isSelected)
                let selectedCount = selectedTitles.count
                VStack(spacing: 8) {
                    Button {
                        appState.enqueueSelectedTitles(for: dvd.id)
                    } label: {
                        let verb = dvd.settings.processingMode == .remux ? "Remux" : "Queue"
                        Label(
                            "\(verb) \(selectedCount) Selected Title\(selectedCount == 1 ? "" : "s")",
                            systemImage: "plus.circle.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(selectedCount == 0 || dvd.isScanning)

                    Button {
                        let selected = appState.visibleTitles(for: dvd).filter(\.isSelected)
                        appState.prepareMergeSession(for: dvd, titles: selected)
                        openWindow(id: "merge-titles")
                    } label: {
                        Label("Merge Selected into One File…", systemImage: "film.stack")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(selectedCount < 2 || dvd.isScanning)
                    .help("Combine 2 or more selected titles into a single file with chapter markers")
                }
                .padding(12)
                .background(.bar)
            }
        }
    }
}

private struct TitleListFilterMenu: View, Equatable {
    let dvdID: UUID
    @Binding var sortOrder: TitleSortOrder
    @Binding var hideDuplicates: Bool
    @Binding var hideClips: Bool
    @Binding var hideShortTitles: Bool
    let minDurationSeconds: Double
    let onSelectAll: () -> Void
    let onDeselectAll: () -> Void

    static func == (lhs: TitleListFilterMenu, rhs: TitleListFilterMenu) -> Bool {
        lhs.dvdID == rhs.dvdID
            && lhs.sortOrder == rhs.sortOrder
            && lhs.hideDuplicates == rhs.hideDuplicates
            && lhs.hideClips == rhs.hideClips
            && lhs.hideShortTitles == rhs.hideShortTitles
            && lhs.minDurationSeconds == rhs.minDurationSeconds
    }

    var body: some View {
        Menu {
            Picker("Sort By", selection: $sortOrder) {
                ForEach(TitleSortOrder.allCases) { order in
                    Text(order.displayName).tag(order)
                }
            }
            Divider()
            Button("Select All Visible", action: onSelectAll)
            Button("Deselect All", action: onDeselectAll)
            Divider()
            Toggle("Hide Exact Duplicates", isOn: $hideDuplicates)
            Toggle("Hide Clips of Larger Titles", isOn: $hideClips)
            Toggle("Hide Titles Under \(Int(minDurationSeconds))s", isOn: $hideShortTitles)
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Sort, filter, and bulk-select titles")
    }
}

private struct TitleRowView: View {
    @Binding var title: DVDTitle
    let defaultDeinterlace: DeinterlaceMode
    let showVTS: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Toggle("", isOn: $title.isSelected)
                .labelsHidden()
                .toggleStyle(.checkbox)
                .help("Include this title when adding checked titles to the queue")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if let mkvName = title.sourceTitleName, !mkvName.isEmpty {
                        Text(mkvName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("Title \(title.index)")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Text(title.formattedDuration)
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                    if let dupOf = title.duplicateOfTitleIndex {
                        Text("Dup of T\(dupOf)")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.purple.opacity(0.16), in: Capsule())
                            .foregroundStyle(.purple)
                    } else if let clipOf = title.subsetOfTitleIndex {
                        Text("Clip of T\(clipOf)")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.blue.opacity(0.16), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                    if title.interlaceStatus == .interlaced {
                        Text("Interlaced")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    } else if title.interlaceStatus == .progressive {
                        Text("Progressive")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.16), in: Capsule())
                            .foregroundStyle(.green)
                    } else if title.interlaceStatus == .mixed {
                        Text("Mixed")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.yellow.opacity(0.22), in: Capsule())
                            .foregroundStyle(.yellow)
                    } else if title.interlaceStatus == .analyzing {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }

                let trimmedName = title.customOutputName.trimmingCharacters(in: .whitespacesAndNewlines)
                let vtsPrefix = (showVTS && title.vtsNumber > 0) ? "VTS \(title.vtsNumber) • " : ""
                let meta = "\(vtsPrefix)\(title.chapters.count) ch • \(title.resolutionSummary)"
                Text(trimmedName.isEmpty ? meta : "\(trimmedName) • \(meta)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}
