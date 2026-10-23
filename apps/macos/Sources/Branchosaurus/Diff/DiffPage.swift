// SPDX-License-Identifier: GPL-3.0-or-later

import BranchosaurusCore
import SwiftUI

/// A file's diff in place of the graph, opened from the inspector. The close button or Esc goes
/// back to the graph.
struct DiffPage: View {
    @Bindable var model: RepositoryModel
    let diff: OpenDiff

    var body: some View {
        switch diff {
        case let .commit(commitID, change):
            CommitFileDiff(model: model, commitID: commitID, change: change)
        case let .workingCopy(item):
            WorkingCopyDiff(model: model, item: item)
        }
    }
}

/// A file as a commit changed it. Read-only.
private struct CommitFileDiff: View {
    let model: RepositoryModel
    let commitID: String
    let change: FileChange
    @State private var diff: DiffState = .loading

    var body: some View {
        VStack(spacing: 0) {
            DiffPageHeader(kind: change.kind, path: change.path.display, close: { model.openDiff = nil }) {
                if let stats = change.stats {
                    LineStatsView(stats: stats)
                }
            }
            Divider()
            DiffPane(state: diff)
        }
        .task(id: change) { await load() }
    }

    private func load() async {
        guard let repository = model.repository else { return }
        diff = .loading
        do {
            let loaded = try await offMainActor { try repository.commitFileDiff(change: change) }
            guard !Task.isCancelled else { return }
            diff = .loaded(loaded)
        } catch {
            diff = .failed(model.describe(error))
        }
    }
}

/// An uncommitted file, with file, hunk and line actions to stage, unstage or discard.
private struct WorkingCopyDiff: View {
    @Bindable var model: RepositoryModel
    let item: ChangeSelection

    @State private var diff: DiffState = .loading
    @State private var selectedLines = LineSelection(removed: [], added: [])

    var body: some View {
        Group {
            if let status = model.status, let entry = status.entry(for: item) {
                VStack(spacing: 0) {
                    DiffPageHeader(kind: entry.kind, path: entry.path.display, close: { model.openDiff = nil }) {
                        WorkingCopyActions(
                            isStaged: item.isStaged, selectedLines: selectedLines,
                            perform: { action in Task { await fileAction(action, entry: entry) } },
                            performLines: { action in lineAction(action, entry: entry, lines: selectedLines) })
                    }
                    Divider()
                    DiffPane(
                        state: diff,
                        actions: DiffActions(mode: item.isStaged ? .staged : .unstaged) { action, lines in
                            lineAction(action, entry: entry, lines: lines)
                        },
                        selectedLines: $selectedLines)
                }
                // Reload when the status refreshes: the file may have changed on disk.
                .task(id: DiffKey(item: item, status: status)) { await load(entry) }
            } else {
                Color.clear
            }
        }
        // Staging a whole file moves it to the other list; follow it there, or close.
        .onChange(of: model.status, initial: true) { _, status in
            guard let status, status.entry(for: item) == nil else { return }
            model.openDiff = status.entry(for: item.counterpart) != nil ? .workingCopy(item.counterpart) : nil
        }
    }

    private func fileAction(_ action: LineAction, entry: StatusEntry) async {
        switch action {
        case .stage: await model.stage([entry])
        case .unstage: await model.unstage([entry])
        case .discard: model.pendingDiscard = .files([entry])
        }
    }

    private func lineAction(_ action: LineAction, entry: StatusEntry, lines: LineSelection) {
        guard !lines.removed.isEmpty || !lines.added.isEmpty else { return }
        if action == .discard {
            model.pendingDiscard = .lines(entry, lines)
        } else {
            Task { await model.apply(action, to: entry, lines: lines) }
        }
    }

    private func load(_ entry: StatusEntry) async {
        guard let repository = model.repository else { return }
        let staged = item.isStaged
        do {
            let loaded = try await offMainActor {
                staged ? try repository.stagedDiff(entry: entry) : try repository.unstagedDiff(entry: entry)
            }
            guard !Task.isCancelled else { return }
            diff = .loaded(loaded)
        } catch {
            diff = .failed(model.describe(error))
        }
        selectedLines = LineSelection(removed: [], added: [])
    }
}

private struct DiffKey: Hashable {
    let item: ChangeSelection
    let status: WorkingCopyStatus
}

/// The file's name, its actions, and the button back to the graph.
private struct DiffPageHeader<Actions: View>: View {
    let kind: ChangeKind
    let path: String
    let close: () -> Void
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 8) {
            ChangeKindBadge(kind: kind)
            Text(path)
                .lineLimit(1)
                .truncationMode(.head)
                .help(path)
            Spacer(minLength: 12)
            actions
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
            .help("Back to the graph (Esc)")
            .accessibilityLabel("Close diff")
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}

/// Actions for the whole file or the selected lines.
private struct WorkingCopyActions: View {
    let isStaged: Bool
    let selectedLines: LineSelection
    let perform: (LineAction) -> Void
    let performLines: (LineAction) -> Void

    var body: some View {
        let lineCount = selectedLines.removed.count + selectedLines.added.count
        if lineCount > 0 {
            if isStaged {
                Button("Unstage \(lineCount) Lines") { performLines(.unstage) }
            } else {
                Button("Discard \(lineCount) Lines…") { performLines(.discard) }
                Button("Stage \(lineCount) Lines") { performLines(.stage) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
            }
        } else if isStaged {
            Button("Unstage File") { perform(.unstage) }
        } else {
            Button("Discard File…") { perform(.discard) }
            Button("Stage File") { perform(.stage) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
        }
    }
}
