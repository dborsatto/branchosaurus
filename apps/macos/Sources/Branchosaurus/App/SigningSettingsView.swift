// SPDX-License-Identifier: GPL-3.0-or-later

import BranchosaurusCore
import SwiftUI

extension Notification.Name {
    /// Posted after the signing settings are saved, so open repositories reread them.
    static let signingSettingsChanged = Notification.Name("SigningSettingsChanged")
}

/// Commit signing settings. These are the user's own git settings (`commit.gpgsign`, `gpg.format`,
/// `user.signingkey`, `gpg.ssh.allowedSignersFile`), so they apply in the terminal too; changes
/// are confirmed before they are written.
struct SigningSettingsView: View {
    @State private var saved: SigningConfig?
    @State private var draft = SigningConfig(signCommits: false, format: .ssh, key: nil, allowedSigners: nil)
    @State private var keys: [SigningKey] = []
    @State private var pending: PendingWrite?
    @State private var error: String?

    /// A change to the user's git configuration waiting for confirmation.
    private enum PendingWrite: Identifiable {
        case save
        case trust(SigningKey)

        var id: String {
            switch self {
            case .save: "save"
            case let .trust(key): key.value
            }
        }
    }

    private var keysForFormat: [SigningKey] {
        keys.filter { $0.format == draft.format }
    }

    private var selectedSSHKey: SigningKey? {
        guard draft.format == .ssh, let value = draft.key else { return nil }
        return keys.first { $0.value == value }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Sign commits by default", isOn: $draft.signCommits)
                Picker("Sign with", selection: $draft.format) {
                    Text("SSH key").tag(SignatureFormat.ssh)
                    Text("GPG key").tag(SignatureFormat.openPgp)
                    if draft.format == .x509 {
                        Text("X.509 certificate").tag(SignatureFormat.x509)
                    }
                }
                Picker("Key", selection: $draft.key) {
                    Text(draft.format == .openPgp ? "Chosen by gpg from your email" : "None")
                        .tag(String?.none)
                    ForEach(keysForFormat, id: \.value) { key in
                        Text(title(key)).tag(Optional(key.value))
                    }
                    // A key set by hand that isn't in the lists.
                    if let key = draft.key, !keysForFormat.contains(where: { $0.value == key }) {
                        Text(key).tag(Optional(key))
                    }
                }
            } header: {
                Text("Commit Signing")
            } footer: {
                Text(
                    "Commits can also be signed or not one at a time, with the Sign switch next to "
                        + "the commit message."
                )
                .foregroundStyle(.secondary)
            }

            switch draft.format {
            case .ssh:
                Section {
                    LabeledContent("Allowed signers", value: draft.allowedSigners ?? "Not set up")
                    Button("Trust This Key for My Commits") {
                        if let key = selectedSSHKey { pending = .trust(key) }
                    }
                    .disabled(selectedSSHKey == nil)
                } header: {
                    Text("Checking Signatures")
                } footer: {
                    Text(
                        "Git checks SSH signatures against an allowed-signers file. Adding your key "
                            + "with your email lets your own commits show as verified."
                    )
                    .foregroundStyle(.secondary)
                }
            case .openPgp:
                Section {
                    Text(
                        "gpg asks for your key’s passphrase with its own window. If signing fails "
                            + "from Branchosaurus but works in the terminal, install pinentry-mac "
                            + "(brew install pinentry-mac) and set it as pinentry-program in "
                            + "~/.gnupg/gpg-agent.conf."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            case .x509:
                EmptyView()
            }

            Section {
                HStack {
                    Text("Saved to your git configuration, which the terminal uses too.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Revert") { if let saved { draft = saved } }
                        .disabled(saved == nil || draft == saved)
                    Button("Save…") { pending = .save }
                        .buttonStyle(.borderedProminent)
                        .disabled(saved == nil || draft == saved)
                }
            }
        }
        .formStyle(.grouped)
        // Tall enough for the Save button without scrolling.
        .frame(minHeight: 560)
        .task { await load() }
        .onChange(of: draft.format) { _, _ in
            // A key of the other kind can't sign in this format.
            if let key = draft.key, keys.contains(where: { $0.value == key && $0.format != draft.format }) {
                draft.key = nil
            }
        }
        .confirmationDialog(
            pending.map(confirmationTitle) ?? "", isPresented: isPresented($pending), presenting: pending
        ) { write in
            Button(confirmationButton(write)) { Task { await perform(write) } }
            Button("Cancel", role: .cancel) {}
        } message: { write in
            Text(confirmationMessage(write))
        }
        .alert("Couldn’t Change the Signing Settings", isPresented: isPresented($error), presenting: error) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    private func title(_ key: SigningKey) -> String {
        switch key.format {
        case .ssh:
            let kind = key.publicKey.split(separator: " ").first.map(String.init) ?? ""
            let source = key.value.hasPrefix("key::") ? "agent" : (key.value as NSString).lastPathComponent
            return "\(key.label) — \(kind), \(source)"
        case .openPgp, .x509:
            return "\(key.label) — \(key.publicKey.suffix(8))"
        }
    }

    private func confirmationTitle(_ write: PendingWrite) -> String {
        switch write {
        case .save: "Change your git signing settings?"
        case .trust: "Trust this key for your commits?"
        }
    }

    private func confirmationButton(_ write: PendingWrite) -> String {
        switch write {
        case .save: "Save"
        case .trust: "Trust Key"
        }
    }

    private func confirmationMessage(_ write: PendingWrite) -> String {
        switch write {
        case .save:
            "This writes commit.gpgsign, gpg.format and user.signingkey to your global git "
                + "configuration (~/.gitconfig), which git also uses in the terminal."
        case .trust:
            "This adds the key with your git email to "
                + (draft.allowedSigners ?? "~/.config/git/allowed_signers, and points "
                    + "gpg.ssh.allowedSignersFile at it in your global git configuration")
                + "."
        }
    }

    private func load() async {
        do {
            let (config, keys) = try await offMainActor { (try globalSigningConfig(), try signingKeys()) }
            self.keys = keys
            saved = config
            draft = config
        } catch {
            self.error = (error as? BranchosaurusError)?.message ?? error.localizedDescription
        }
    }

    private func perform(_ write: PendingWrite) async {
        do {
            switch write {
            case .save:
                let config = draft
                try await offMainActor { try setGlobalSigningConfig(config: config) }
            case let .trust(key):
                let publicKey = key.publicKey
                _ = try await offMainActor { try addAllowedSigner(publicKey: publicKey) }
            }
            // Keep any unsaved choices, with what was just written.
            let draft = self.draft
            await load()
            if case .trust = write {
                self.draft = SigningConfig(
                    signCommits: draft.signCommits, format: draft.format, key: draft.key,
                    allowedSigners: saved?.allowedSigners)
            }
            NotificationCenter.default.post(name: .signingSettingsChanged, object: nil)
        } catch {
            self.error = (error as? BranchosaurusError)?.message ?? error.localizedDescription
        }
    }
}
