// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

@main
struct BranchosaurusApp: App {
    init() {
        #if DEBUG
            DebugSnapshot.scheduleIfRequested()
        #endif
    }

    var body: some Scene {
        // Each window has the repository library in its sidebar; its value is the repository it
        // shows, so windows reopen where they were.
        WindowGroup("Branchosaurus", id: "main", for: URL.self) { $selection in
            MainWindow(selection: $selection)
        }
        // Folders opened from Finder or the Dock arrive as external events.
        .handlesExternalEvents(matching: ["*"])
        .defaultSize(width: 1280, height: 800)
        .commands {
            RepositoryCommands()
        }

        Settings {
            SettingsView()
        }
    }
}

/// The repository library on the left, the selected repository on the right.
struct MainWindow: View {
    @Binding var selection: URL?
    @State private var models = RepositoryModelCache()
    /// All columns start visible: with the inspector open, SwiftUI would otherwise fold the
    /// sidebar away in windows of ordinary width.
    @State private var columns: NavigationSplitViewVisibility = .all
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    private let library = RepositoryLibrary.shared

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            RepositoryList(selection: $selection, openInNewWindow: { openWindow(value: $0) }, add: chooseAndAdd)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } detail: {
            if let selection {
                RepositoryDetail(model: models.model(for: selection))
                    .id(selection)
            } else {
                WelcomeView(hasRepositories: !library.urls.isEmpty, add: chooseAndAdd)
                    .navigationTitle("Branchosaurus")
            }
        }
        .focusedSceneValue(\.repositorySelection, $selection)
        .onAppear {
            if let launch = LaunchArguments.take() {
                open(launch)
            } else if let selection, !library.urls.contains(selection) {
                // A window restored from an earlier version, or for a repository since removed.
                open(selection)
            }
            library.refreshAll()
            #if DEBUG
                if ProcessInfo.processInfo.environment["BRANCHOSAURUS_SETTINGS"] != nil {
                    openSettings()
                }
            #endif
        }
        .onOpenURL { opened in
            guard opened.isFileURL, opened.hasDirectoryPath || isDirectory(opened) else { return }
            open(opened)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            library.refreshAll()
        }
        .onDisappear { models.closeAll() }
    }

    private func chooseAndAdd() {
        if let folder = chooseRepositoryFolder() {
            open(folder)
        }
    }

    /// Adds a folder's repository to the library and shows it here.
    private func open(_ folder: URL) {
        Task {
            if let root = await addRepository(folder) {
                selection = root
            }
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }
}

/// Keeps the last few repositories a window showed loaded, so switching back to one is instant.
/// Older ones are closed, which stops their file watchers.
@MainActor
final class RepositoryModelCache {
    private static let capacity = 4
    private var models: [RepositoryModel] = []

    func model(for url: URL) -> RepositoryModel {
        if let index = models.firstIndex(where: { $0.url == url }) {
            let model = models.remove(at: index)
            models.append(model)
            return model
        }
        let model = RepositoryModel(url: url)
        models.append(model)
        if models.count > Self.capacity {
            models.removeFirst().close()
        }
        return model
    }

    func closeAll() {
        models.forEach { $0.close() }
        models.removeAll()
    }
}

struct RepositoryCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.repositorySelection) private var selection

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(id: "main") }
                .keyboardShortcut("n")
            Button("Add Repository…") {
                guard let folder = chooseRepositoryFolder() else { return }
                Task {
                    guard let root = await addRepository(folder) else { return }
                    if let selection {
                        selection.wrappedValue = root
                    } else {
                        openWindow(value: root)
                    }
                }
            }
            .keyboardShortcut("o")
        }
    }
}

extension FocusedValues {
    /// The focused window's selected repository, for menu commands.
    var repositorySelection: Binding<URL?>? {
        get { self[RepositorySelectionKey.self] }
        set { self[RepositorySelectionKey.self] = newValue }
    }

}

private struct RepositorySelectionKey: FocusedValueKey {
    typealias Value = Binding<URL?>
}

/// A repository given on the command line as `-repository <path>`, e.g.
/// `open Branchosaurus.app --args -repository ~/code/repo`. (A bare path would be taken by AppKit
/// as a document to open, which this app does not handle yet.)
enum LaunchArguments {
    @MainActor static var repositoryURL: URL? = {
        guard let path = UserDefaults.standard.string(forKey: "repository") else { return nil }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        return url
    }()

    /// The launch argument is used by the first window only.
    @MainActor static func take() -> URL? {
        defer { repositoryURL = nil }
        return repositoryURL
    }
}
