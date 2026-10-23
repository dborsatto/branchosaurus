// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import BranchosaurusCore
import SwiftUI

/// The sidebar: every repository in the library, with its branch and status underneath, like
/// accounts in Mail. Branches live in the toolbar's branch picker.
struct RepositoryList: View {
    @Binding var selection: URL?
    var openInNewWindow: (URL) -> Void
    var add: () -> Void

    private let library = RepositoryLibrary.shared

    var body: some View {
        List(selection: $selection) {
            Section("Repositories") {
                ForEach(library.urls, id: \.self) { url in
                    RepositoryRow(
                        name: library.name(of: url), summary: library.summaries[url],
                        problem: library.problems[url]
                    )
                    .tag(url)
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: URL.self) { urls in
            if let url = urls.first, urls.count == 1 {
                Button("Open in New Window") { openInNewWindow(url) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.path, forType: .string)
                }
                Divider()
                Button("Remove from Sidebar") {
                    if selection == url { selection = nil }
                    library.remove(url)
                }
            }
        }
        .overlay {
            if library.urls.isEmpty {
                Text("Drop repository folders here")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
        // Folders dropped from Finder join the library.
        .dropDestination(for: URL.self) { urls, _ in
            let folders = urls.filter(\.hasDirectoryPath)
            guard !folders.isEmpty else { return false }
            Task {
                for folder in folders {
                    if let root = await addRepository(folder) { selection = root }
                }
            }
            return true
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Button(action: add) {
                    Label("Add Repository", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .help("Add a repository to the sidebar (⌘O)")
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}

/// A repository's name, with its branch, changed files and distance from the upstream.
private struct RepositoryRow: View {
    let name: String
    let summary: RepositorySummary?
    let problem: String?

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .lineLimit(1)
                Text(problem ?? summary.map(Self.describe) ?? " ")
                    .font(.caption)
                    .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } icon: {
            Image(systemName: problem == nil ? "folder" : "questionmark.folder")
        }
        .padding(.vertical, 2)
        .help(problem ?? summary.map(Self.describeLong) ?? name)
        .accessibilityElement(children: .combine)
    }

    /// "main · 3 changes · ↑2 ↓1".
    private static func describe(_ summary: RepositorySummary) -> String {
        var parts = [branch(summary.head)]
        if let state = summary.state {
            parts.append(state.title.lowercased())
        }
        if summary.changedFiles > 0 {
            parts.append(summary.changedFiles == 1 ? "1 change" : "\(summary.changedFiles) changes")
        }
        if let tracking = summary.tracking, tracking.ahead + tracking.behind > 0 {
            parts.append(
                [tracking.ahead > 0 ? "↑\(tracking.ahead)" : nil, tracking.behind > 0 ? "↓\(tracking.behind)" : nil]
                    .compactMap { $0 }.joined(separator: " "))
        }
        return parts.joined(separator: " · ")
    }

    /// For the tooltip and VoiceOver: "On main, 2 ahead of origin/main and 1 behind".
    private static func describeLong(_ summary: RepositorySummary) -> String {
        var text = "On \(branch(summary.head))"
        if let tracking = summary.tracking {
            text += ", \(tracking.ahead) ahead of \(tracking.upstream) and \(tracking.behind) behind"
        }
        return text
    }

    private static func branch(_ head: Head) -> String {
        switch head {
        case let .branch(name, _): name
        case let .detached(target): "detached at \(target.prefix(7))"
        }
    }
}

extension RepositoryState {
    var title: String {
        switch self {
        case .merge: "Merging"
        case .rebase: "Rebasing"
        case .cherryPick: "Cherry-picking"
        case .revert: "Reverting"
        case .bisect: "Bisecting"
        case .applyMailbox: "Applying patches"
        }
    }
}
