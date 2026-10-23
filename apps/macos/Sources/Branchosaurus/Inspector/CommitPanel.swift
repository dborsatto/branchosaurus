// SPDX-License-Identifier: GPL-3.0-or-later

import BranchosaurusCore
import SwiftUI

/// A commit in the inspector: its message and metadata, and the files it changed. Clicking a file
/// shows its diff in place of the graph.
struct CommitPanel: View {
    let model: RepositoryModel
    let commitID: String

    @State private var details: CommitDetails?
    @State private var error: String?
    @State private var selectedFile: FileChange.ID?
    @State private var signature: CommitSignature?

    var body: some View {
        Group {
            if let details {
                VStack(spacing: 0) {
                    CommitHeader(details: details, signature: signature)
                    Divider()
                    List(details.changes, selection: $selectedFile) { change in
                        FileChangeRow(change: change)
                    }
                    .listStyle(.inset)
                    .frame(minHeight: 0, maxHeight: .infinity)
                    .overlay {
                        if details.changes.isEmpty {
                            ContentUnavailableView("No Changed Files", systemImage: "doc")
                        }
                    }
                }
            } else if let error {
                ContentUnavailableView(
                    "Can’t Read Commit", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: commitID) { await load() }
        .onChange(of: selectedFile) { _, id in
            if let id, let change = details?.changes.first(where: { $0.id == id }) {
                model.openDiff = .commit(id: commitID, change: change)
            }
        }
        // Closing the diff clears the selection, so the same file can be clicked again.
        .onChange(of: model.openDiff) { _, diff in
            if diff == nil { selectedFile = nil }
        }
    }

    private func load() async {
        guard let repository = model.repository else { return }
        do {
            let loaded = try await offMainActor { try repository.commitDetails(id: commitID) }
            guard !Task.isCancelled else { return }
            details = loaded
            // Checking a signature runs gpg or ssh-keygen, so it comes after the rest.
            signature = (try? await offMainActor { try repository.commitSignature(id: commitID) }) ?? nil
            #if DEBUG
                // `BRANCHOSAURUS_DIFF=1` opens the first file, for snapshots.
                if ProcessInfo.processInfo.environment["BRANCHOSAURUS_DIFF"] == "1" {
                    selectedFile = loaded.changes.first?.id
                }
            #endif
        } catch {
            self.error = (error as? BranchosaurusError)?.message ?? error.localizedDescription
        }
    }
}

private struct CommitHeader: View {
    let details: CommitDetails
    let signature: CommitSignature?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(details.summary)
                .font(.headline)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if !details.body.isEmpty {
                ScrollView {
                    Text(details.body)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 3) {
                GridRow {
                    Text("Author").foregroundStyle(.secondary)
                    Text(details.author.name)
                        .lineLimit(1)
                        .help("\(details.author.name) <\(details.author.email)>")
                }
                GridRow {
                    Text("Date").foregroundStyle(.secondary)
                    Text(details.author.date.formatted(date: .abbreviated, time: .shortened))
                }
                if details.committer.name != details.author.name || details.committer.time != details.author.time {
                    GridRow {
                        Text("Committer").foregroundStyle(.secondary)
                        Text(details.committer.name)
                            .lineLimit(1)
                            .help(
                                "\(details.committer.name), "
                                    + details.committer.date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                if let signature {
                    GridRow {
                        Text("Signature").foregroundStyle(.secondary)
                        SignatureLabel(signature: signature)
                    }
                }
                GridRow {
                    Text("Commit").foregroundStyle(.secondary)
                    Text(details.shortID)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .help(details.id)
                }
                if !details.parents.isEmpty {
                    GridRow {
                        Text(details.parents.count > 1 ? "Parents" : "Parent").foregroundStyle(.secondary)
                        Text(details.parents.map { String($0.prefix(8)) }.joined(separator: ", "))
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .font(.callout)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What checking the signature found: "Verified · ada@example.com", "Signed · can’t verify"…
/// The tooltip has what gpg or ssh-keygen said.
private struct SignatureLabel: View {
    let signature: CommitSignature

    var body: some View {
        Label {
            Text(text).lineLimit(1)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .labelStyle(.titleAndIcon)
        .help(help)
    }

    private var who: String { signature.signer.map { " · \($0)" } ?? "" }

    private var text: String {
        switch signature.status {
        case .good: "Verified\(who)"
        case .goodUntrusted: "Signed\(who) · key not trusted"
        case .expired: "Signed\(who) · expired"
        case .revoked: "Signed\(who) · key revoked"
        case .bad: "Bad signature"
        case .unverifiable: "Signed · can’t verify"
        }
    }

    private var symbol: String {
        switch signature.status {
        case .good: "checkmark.seal.fill"
        case .goodUntrusted, .expired: "checkmark.seal"
        case .revoked, .bad: "xmark.seal.fill"
        case .unverifiable: "questionmark.diamond"
        }
    }

    private var color: Color {
        switch signature.status {
        case .good: .green
        case .goodUntrusted, .expired: .orange
        case .revoked, .bad: .red
        case .unverifiable: .secondary
        }
    }

    private var help: String {
        let format =
            switch signature.format {
            case .ssh: "SSH"
            case .openPgp: "GPG"
            case .x509: "X.509"
            }
        let key = signature.key.map { " key \($0)" } ?? ""
        return "\(format) signature\(key)\n\(signature.details)"
    }
}

struct FileChangeRow: View {
    let change: FileChange

    var body: some View {
        HStack(spacing: 6) {
            ChangeKindBadge(kind: change.kind)
            VStack(alignment: .leading, spacing: 0) {
                Text(fileName(change.path))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let directory = directory(change.path, oldPath: change.oldPath) {
                    Text(directory)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            if let stats = change.stats {
                LineStatsView(stats: stats)
            }
        }
        .help(change.path.display)
    }
}

struct LineStatsView: View {
    let stats: LineStats

    var body: some View {
        HStack(spacing: 4) {
            if stats.additions > 0 {
                Text("+\(stats.additions)").foregroundStyle(.green)
            }
            if stats.deletions > 0 {
                Text("−\(stats.deletions)").foregroundStyle(.red)
            }
        }
        .font(.caption.monospacedDigit())
    }
}

struct ChangeKindBadge: View {
    let kind: ChangeKind

    var body: some View {
        Image(systemName: kind.symbolName)
            .foregroundStyle(kind.color)
            .help(kind.title)
            .accessibilityLabel(kind.title)
    }
}

extension ChangeKind {
    var title: String {
        switch self {
        case .added: "Added"
        case .deleted: "Deleted"
        case .modified: "Modified"
        case .renamed: "Renamed"
        case .copied: "Copied"
        case .typeChanged: "Type changed"
        case .untracked: "Untracked"
        }
    }

    var symbolName: String {
        switch self {
        case .added: "plus.circle.fill"
        case .deleted: "minus.circle.fill"
        case .modified: "pencil.circle.fill"
        case .renamed: "arrow.right.circle.fill"
        case .copied: "doc.on.doc.fill"
        case .typeChanged: "arrow.triangle.2.circlepath.circle.fill"
        case .untracked: "questionmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .added, .untracked: .green
        case .deleted: .red
        case .modified, .typeChanged: .orange
        case .renamed, .copied: .blue
        }
    }
}

func fileName(_ path: RepoPath) -> String {
    path.display.split(separator: "/").last.map(String.init) ?? path.display
}

/// The containing directory, or for renames, where the file came from.
func directory(_ path: RepoPath, oldPath: RepoPath? = nil) -> String? {
    if let oldPath {
        return "from \(oldPath.display)"
    }
    let components = path.display.split(separator: "/")
    guard components.count > 1 else { return nil }
    return components.dropLast().joined(separator: "/")
}
