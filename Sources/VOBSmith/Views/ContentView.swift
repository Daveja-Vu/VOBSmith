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
                    Label("Add DVD / ISO", systemImage: "folder.badge.plus")
                }
                .help("Open one or more DVD / VIDEO_TS folders or .iso/.img disc images (⌘O)")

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
        List(selection: $appState.sidebarSelection) {
            Section {
                if appState.sources.isEmpty {
                    Text("Drop VIDEO_TS folders or .iso files here")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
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
                                    let selCount = appState.visibleTitles(for: dvd).filter(\.isSelected).count
                                    Text("\(selCount)/\(dvd.titles.count) titles checked")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if dvd.isScanning {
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
                }
            } header: {
                HStack {
                    Text("DVD Sources")
                    Spacer()
                    if !appState.sources.isEmpty {
                        Button("Clear All") {
                            appState.removeAllSources()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Remove all loaded DVD sources")
                    }
                }
            }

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
        }
        .listStyle(.sidebar)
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
            Text("Drag and drop VIDEO_TS folders or .iso/.img disc images here to preview titles live and queue HEVC, AVC, or AV1 encodes.")
        } actions: {
            Button {
                appState.openFolderPicker()
            } label: {
                Label("Add DVD Folder or ISO…", systemImage: "folder.badge.plus")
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
        var matched = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            matched = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                let isSupportedImage = DVDSource.supportedImageExtensions.contains(url.pathExtension.lowercased())
                if exists && (isDir.boolValue || isSupportedImage) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        appState.addFolders([url])
                    }
                }
            }
        }
        return matched
    }
}

@MainActor
private final class DVDWorkspaceState: ObservableObject {
    @Published var isMergeSheetPresented = false
}

struct DVDWorkspaceView: View {
    @EnvironmentObject var appState: AppState
    @Binding var dvd: DVDSource
    @StateObject private var workspaceState = DVDWorkspaceState()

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
                    .frame(width: 290)

                Divider()
            }

            VStack(spacing: 0) {
                TitlePreviewPanel(
                    player: appState.player,
                    dvd: dvd,
                    selectedTitle: appState.selectedTitle,
                    isFullScreen: appState.isPlayerFullScreen,
                    onToggleFullScreen: {
                        appState.togglePlayerFullScreen()
                    }
                )

                if !appState.isPlayerFullScreen {
                    Divider()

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
                        appState.statusBanner = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button {
                        appState.statusBanner = nil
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
                VStack(alignment: .leading, spacing: 1) {
                    Text(dvd.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    let visible = appState.visibleTitles(for: dvd)
                    Text("\(visible.filter(\.isSelected).count) of \(visible.count) titles checked")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Menu {
                    Picker("Sort By", selection: $appState.titleSortOrder) {
                        ForEach(TitleSortOrder.allCases) { order in
                            Text(order.displayName).tag(order)
                        }
                    }
                    Divider()
                    Button("Check All Visible") {
                        let visibleIDs = Set(appState.visibleTitles(for: dvd).map(\.id))
                        for i in dvd.titles.indices where visibleIDs.contains(dvd.titles[i].id) {
                            dvd.titles[i].isSelected = true
                        }
                    }
                    Button("Uncheck All") {
                        for i in dvd.titles.indices {
                            dvd.titles[i].isSelected = false
                        }
                    }
                    Divider()
                    Toggle("Hide Exact Duplicates", isOn: $appState.hideExactDuplicates)
                    Toggle("Hide Titles Under \(Int(appState.minDurationFilterSeconds))s", isOn: $appState.hideShortTitles)
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Sort, filter, and bulk-check titles")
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
                let checkedTitles = appState.visibleTitles(for: dvd).filter(\.isSelected)
                let checkedCount = checkedTitles.count
                VStack(spacing: 8) {
                    Button {
                        appState.enqueueSelectedTitles(for: dvd.id)
                    } label: {
                        Label(
                            "Queue \(checkedCount) Checked Title\(checkedCount == 1 ? "" : "s")",
                            systemImage: "plus.circle.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(checkedCount == 0 || dvd.isScanning)

                    Button {
                        workspaceState.isMergeSheetPresented = true
                    } label: {
                        Label("Merge Checked into One File…", systemImage: "film.stack")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(checkedCount < 2 || dvd.isScanning)
                    .help("Combine 2 or more checked titles into a single file with chapter markers")
                }
                .padding(12)
                .background(.bar)
            }
        }
        .sheet(isPresented: $workspaceState.isMergeSheetPresented) {
            let checked = appState.visibleTitles(for: dvd).filter(\.isSelected)
            MergeTitlesSheet(dvd: dvd, titles: checked) {
                workspaceState.isMergeSheetPresented = false
            }
            .environmentObject(appState)
        }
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
                    Text("Title \(title.index)")
                        .font(.subheadline.weight(.semibold))
                    Text(title.formattedDuration)
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                    if let dupOf = title.duplicateOfTitleIndex {
                        Text("Dup of T\(dupOf)")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.purple.opacity(0.16), in: Capsule())
                            .foregroundStyle(.purple)
                    } else if let clipOf = title.subsetOfTitleIndex {
                        Text("Clip of T\(clipOf)")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.blue.opacity(0.16), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                    if title.interlaceStatus == .interlaced {
                        Text("Interlaced")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    } else if title.interlaceStatus == .progressive {
                        Text("Progressive")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.16), in: Capsule())
                            .foregroundStyle(.green)
                    } else if title.interlaceStatus == .mixed {
                        Text("Mixed")
                            .font(.caption2.weight(.medium))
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
