// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import BranchosaurusCore
import SwiftUI

/// Uncommitted changes in the inspector: unstaged and staged files, and the commit message.
/// Clicking a file shows its diff in place of the graph; double-clicking moves it to the other
/// list.
struct WorkingCopyPanel: View {
    @Bindable var model: RepositoryModel
    @State private var selection: Set<ChangeSelection> = []

    var body: some View {
        if let status = model.status {
            VStack(spacing: 0) {
                header(status)
                Divider()
                fileList(status)
                Divider()
                CommitComposer(model: model)
            }
            .onChange(of: selection) { _, items in
                if items.count == 1, let item = items.first {
                    model.openDiff = .workingCopy(item)
                }
            }
            // Keep the list in step with the diff, which can close or move to the other list.
            .onChange(of: model.openDiff, initial: true) { _, diff in
                switch diff {
                case let .workingCopy(item):
                    if selection.count <= 1 && selection != [item] { selection = [item] }
                default:
                    if selection.count == 1 { selection = [] }
                }
            }
            #if DEBUG
                // `BRANCHOSAURUS_DIFF=1` opens the first file, for snapshots.
                .onAppear {
                    if ProcessInfo.processInfo.environment["BRANCHOSAURUS_DIFF"] == "1",
                        let first = status.firstSelection
                    {
                        selection = [first]
                    }
                }
            #endif
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(_ status: WorkingCopyStatus) -> some View {
        let files = Set(status.unstaged.map(\.id) + status.staged.map(\.id) + status.conflicted.map(\.bytes)).count
        return VStack(alignment: .leading, spacing: 2) {
            Text("Uncommitted Changes")
                .font(.headline)
            Text(files == 1 ? "1 file" : "\(files) files")
                .font(.callout)
                .foregroundStyle(.secondary)
                + Text(model.branchName.map { " on \($0)" } ?? "")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fileList(_ status: WorkingCopyStatus) -> some View {
        List(selection: $selection) {
            if !status.conflicted.isEmpty {
                Section("Conflicts (\(status.conflicted.count))") {
                    ForEach(status.conflicted, id: \.bytes) { path in
                        Label {
                            Text(path.display).lineLimit(1).truncationMode(.middle)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                        }
                        .selectionDisabled()
                    }
                }
            }
            Section {
                ForEach(status.unstaged) { entry in
                    StatusRow(entry: entry, action: "Stage") { Task { await model.stage([entry]) } }
                        .tag(ChangeSelection.unstaged(entry.id))
                }
            } header: {
                SectionHeader(
                    title: "Unstaged", count: status.unstaged.count, actionTitle: "Stage All",
                    disabled: status.unstaged.isEmpty
                ) {
                    Task { await model.stageAll() }
                }
            }
            Section {
                ForEach(status.staged) { entry in
                    StatusRow(entry: entry, action: "Unstage") { Task { await model.unstage([entry]) } }
                        .tag(ChangeSelection.staged(entry.id))
                }
            } header: {
                SectionHeader(
                    title: "Staged", count: status.staged.count, actionTitle: "Unstage All",
                    disabled: status.staged.isEmpty
                ) {
                    Task { await model.unstageAll() }
                }
            }
        }
        .listStyle(.inset)
        .frame(minHeight: 0, maxHeight: .infinity)
        .contextMenu(forSelectionType: ChangeSelection.self) { items in
            fileMenu(items, status: status)
        } primaryAction: { items in
            // Double-click or Return moves files to the other list.
            Task { await toggle(items, status: status) }
        }
        .overlay {
            if status.unstaged.isEmpty && status.staged.isEmpty && status.conflicted.isEmpty {
                ContentUnavailableView(
                    "No Changes", systemImage: "checkmark.circle",
                    description: Text("The working copy matches the last commit."))
            }
        }
    }

    @ViewBuilder
    private func fileMenu(_ items: Set<ChangeSelection>, status: WorkingCopyStatus) -> some View {
        let unstaged = status.entries(items, staged: false)
        let staged = status.entries(items, staged: true)
        if !unstaged.isEmpty {
            Button(unstaged.count == 1 ? "Stage" : "Stage \(unstaged.count) Files") {
                Task { await model.stage(unstaged) }
            }
            Button(unstaged.count == 1 ? "Discard Changes…" : "Discard Changes to \(unstaged.count) Files…") {
                model.pendingDiscard = .files(unstaged)
            }
        }
        if !staged.isEmpty {
            Button(staged.count == 1 ? "Unstage" : "Unstage \(staged.count) Files") {
                Task { await model.unstage(staged) }
            }
        }
        if let workdir = model.info?.workdir {
            let entries = unstaged + staged
            Divider()
            Button("Show in Finder") {
                let urls = entries
                    .map { URL(fileURLWithPath: workdir).appendingPathComponent($0.path.display) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(
                    entries.map(\.path.display).joined(separator: "\n"), forType: .string)
            }
        }
    }

    private func toggle(_ items: Set<ChangeSelection>, status: WorkingCopyStatus) async {
        let unstaged = status.entries(items, staged: false)
        let staged = status.entries(items, staged: true)
        if !unstaged.isEmpty { await model.stage(unstaged) }
        if !staged.isEmpty { await model.unstage(staged) }
    }
}

/// A file in one of the two lists.
enum ChangeSelection: Hashable, Sendable {
    case unstaged(Data)
    case staged(Data)

    var isStaged: Bool {
        if case .staged = self { return true }
        return false
    }

    /// The same file in the other list.
    var counterpart: ChangeSelection {
        switch self {
        case let .unstaged(id): .staged(id)
        case let .staged(id): .unstaged(id)
        }
    }
}

extension WorkingCopyStatus {
    func entry(for item: ChangeSelection) -> StatusEntry? {
        switch item {
        case let .unstaged(id): unstaged.first { $0.id == id }
        case let .staged(id): staged.first { $0.id == id }
        }
    }

    func entries(_ items: Set<ChangeSelection>, staged: Bool) -> [StatusEntry] {
        items.filter { $0.isStaged == staged }.compactMap(entry(for:))
    }

    var firstSelection: ChangeSelection? {
        if let entry = unstaged.first { return .unstaged(entry.id) }
        if let entry = staged.first { return .staged(entry.id) }
        return nil
    }
}

/// A discard waiting for confirmation: it can't be undone (untracked files go to the trash).
enum PendingDiscard: Sendable {
    case files([StatusEntry])
    case lines(StatusEntry, LineSelection)

    var title: String {
        switch self {
        case let .files(entries) where entries.count == 1:
            "Discard changes to “\(fileName(entries[0].path))”?"
        case let .files(entries): "Discard changes to \(entries.count) files?"
        case .lines: "Discard the selected lines?"
        }
    }

    var message: String {
        switch self {
        case let .files(entries) where entries.contains { $0.kind == .untracked }:
            "Untracked files are moved to the Trash. Other changes can’t be recovered."
        default: "This can’t be undone."
        }
    }

    @MainActor func run(_ model: RepositoryModel) async {
        switch self {
        case let .files(entries): await model.discard(entries)
        case let .lines(entry, lines): await model.apply(.discard, to: entry, lines: lines)
        }
    }
}

private struct SectionHeader: View {
    let title: String
    let count: Int
    let actionTitle: String
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            Text("\(title) (\(count))")
            Spacer()
            Button(actionTitle, action: action)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(disabled)
        }
    }
}

/// A changed file, with its Stage or Unstage button on hover.
private struct StatusRow: View {
    let entry: StatusEntry
    let action: String
    let perform: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            ChangeKindBadge(kind: entry.kind)
            VStack(alignment: .leading, spacing: 0) {
                Text(fileName(entry.path))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let directory = directory(entry.path, oldPath: entry.oldPath) {
                    Text(directory)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            if hovering {
                Button(action, action: perform)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
        }
        .onHover { hovering = $0 }
        .help(entry.path.display)
    }
}
