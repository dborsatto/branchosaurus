// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import BranchosaurusCore
import SwiftUI

/// The toolbar button showing the current branch. It opens the branch picker.
struct BranchPickerButton: View {
    let model: RepositoryModel
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: model.info?.head.isDetached == true ? "smallcircle.filled.circle" : "arrow.triangle.branch")
                Text(model.branchName ?? "No Branch")
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
        }
        .help("Switch branches (⌘K)")
        .keyboardShortcut("k")
        .accessibilityLabel("Branch: \(model.branchName ?? "none")")
        .disabled(model.refs == nil)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            BranchPicker(model: model) { isPresented = false }
        }
        #if DEBUG
            // `BRANCHOSAURUS_BRANCH_PICKER=1` opens the picker once branches load, for snapshots.
            .task(id: model.refs == nil) {
                if model.refs != nil, ProcessInfo.processInfo.environment["BRANCHOSAURUS_BRANCH_PICKER"] == "1" {
                    isPresented = true
                }
            }
        #endif
    }
}

/// Branches and tags, filtered as you type. Clicking a branch checks it out (a remote branch
/// becomes a local one tracking it); clicking a tag shows it in History. Return picks the first
/// match.
struct BranchPicker: View {
    let model: RepositoryModel
    let dismiss: () -> Void

    @State private var filter = ""
    @FocusState private var filterFocused: Bool

    private struct Group: Identifiable {
        let title: String
        let rows: [Row]
        var id: String { title }
    }

    private struct Row: Identifiable {
        let item: RefItem
        let name: String
        let isHead: Bool
        let help: String?
        var id: RefItem { item }
    }

    private var groups: [Group] {
        guard let refs = model.refs else { return [] }
        let query = filter.trimmingCharacters(in: .whitespaces)
        let matches = { (name: String) in query.isEmpty || name.localizedCaseInsensitiveContains(query) }
        var groups: [Group] = []
        let local = refs.localBranches.filter { matches($0.name) }.map {
            Row(
                item: .localBranch(fullName: $0.fullName), name: $0.name, isHead: $0.isHead,
                help: $0.upstream.map { "Tracks \($0)" })
        }
        if !local.isEmpty { groups.append(Group(title: "Branches", rows: local)) }
        let remotes = Dictionary(grouping: refs.remoteBranches, by: \.remote)
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        for (remote, branches) in remotes {
            let rows = branches.compactMap { branch -> Row? in
                let name = String(branch.name.dropFirst(remote.count + 1))
                guard matches(name) || matches(branch.name) else { return nil }
                return Row(item: .remoteBranch(fullName: branch.fullName), name: name, isHead: false, help: branch.name)
            }
            if !rows.isEmpty { groups.append(Group(title: remote, rows: rows)) }
        }
        let tags = refs.tags.reversed().filter { matches($0.name) }.map {
            Row(item: .tag(fullName: $0.fullName), name: $0.name, isHead: false, help: nil)
        }
        if !tags.isEmpty { groups.append(Group(title: "Tags", rows: tags)) }
        return groups
    }

    var body: some View {
        let groups = groups
        VStack(spacing: 0) {
            TextField("Filter branches and tags", text: $filter)
                .textFieldStyle(.roundedBorder)
                .focused($filterFocused)
                .onSubmit {
                    if let first = groups.first?.rows.first { activate(first) }
                }
                .padding(10)
            Divider()
            if groups.isEmpty {
                ContentUnavailableView.search(text: filter)
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    ForEach(groups) { group in
                        Section(group.title) {
                            ForEach(group.rows) { row in
                                RefRow(row: row, model: model, activate: { activate(row) }, dismiss: dismiss)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            Divider()
            HStack {
                Button {
                    dismiss()
                    model.requestNewBranch()
                } label: {
                    Label("New Branch…", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(model.info?.head.target == nil)
                Spacer()
            }
            .padding(10)
        }
        .frame(width: 320, height: 440)
        .onAppear { filterFocused = true }
    }

    private func activate(_ row: Row) {
        dismiss()
        switch row.item {
        case .localBranch:
            if row.isHead {
                model.reveal(row.item)
            } else {
                Task { await model.checkout(.localBranch(name: row.name)) }
            }
        case let .remoteBranch(fullName):
            // A local branch of the same name is the one to switch to.
            if let local = model.refs?.localBranches.first(where: { $0.name == row.name }) {
                Task { await model.checkout(.localBranch(name: local.name)) }
            } else if let remote = model.refs?.remoteBranches.first(where: { $0.fullName == fullName }) {
                Task { await model.checkout(.remoteBranch(name: remote.name)) }
            }
        case .tag:
            model.reveal(row.item)
        }
    }

    /// One branch or tag. The arrow on hover shows it in History without checking it out.
    private struct RefRow: View {
        let row: Row
        let model: RepositoryModel
        let activate: () -> Void
        let dismiss: () -> Void
        @State private var hovering = false

        private var isTag: Bool {
            if case .tag = row.item { return true }
            return false
        }

        private func reveal() {
            dismiss()
            model.reveal(row.item)
        }

        var body: some View {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(row.isHead ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: 16)
                Text(row.name)
                    .fontWeight(row.isHead ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                // Clicking a tag already shows it.
                if hovering && !isTag {
                    Button(action: reveal) {
                        Image(systemName: "arrow.right.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Show in History")
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: activate)
            .onHover { hovering = $0 }
            .help(row.help ?? row.name)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Show in History", reveal)
            .contextMenu { menu }
        }

        private var icon: String {
            switch row.item {
            case .localBranch: row.isHead ? "checkmark.circle.fill" : "arrow.triangle.branch"
            case .remoteBranch: "cloud"
            case .tag: "tag"
            }
        }

        @ViewBuilder
        private var menu: some View {
            switch row.item {
            case .localBranch:
                Button("Check Out", action: activate).disabled(row.isHead)
            case .remoteBranch:
                Button("Check Out as Local Branch", action: activate)
            case let .tag(fullName):
                Button("Check Out (Detached HEAD)") {
                    dismiss()
                    if let tag = model.refs?.tags.first(where: { $0.fullName == fullName }) {
                        Task { await model.checkout(.commit(id: tag.target)) }
                    }
                }
            }
            Button("Show in History", action: reveal)
            if let commit = model.target(of: row.item) {
                Button("New Branch from Here…") {
                    dismiss()
                    model.requestNewBranch(from: commit, description: row.name)
                }
                Divider()
                Button("Copy Commit ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(commit, forType: .string)
                }
            }
        }
    }
}
