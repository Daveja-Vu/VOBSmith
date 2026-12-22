import SwiftUI
import AppKit

@main
struct VOBSmithApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup("VOBSmith") {
            ContentView(queueManager: appState.queueManager)
                .environmentObject(appState)
                .frame(minWidth: 1120, minHeight: 680)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.queueManager.shutdown()
                    appState.player.shutdown()
                }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add DVD Folder or ISO…") {
                    appState.openFolderPicker()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Remove All DVD Sources") {
                    appState.removeAllSources()
                }
                .disabled(appState.sources.isEmpty)
            }
        }

        Settings {
            AppSettingsView()
                .environmentObject(appState)
        }

        Window("Merge Titles", id: "merge-titles") {
            MergeTitlesWindowHost()
                .environmentObject(appState)
        }
        .defaultSize(width: 700, height: 660)
    }
}
