// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import BranchosaurusCore

/// Forwards history progress from the core's worker thread.
final class ProgressRelay: HistoryObserver {
    private let handler: @Sendable (HistoryProgress) -> Void

    init(_ handler: @escaping @Sendable (HistoryProgress) -> Void) {
        self.handler = handler
    }

    func onProgress(progress: HistoryProgress) {
        handler(progress)
    }
}

/// Forwards repository changes from the core's watcher thread.
final class WatchRelay: WatchObserver {
    private let handler: @Sendable (WatchEvent) -> Void

    init(_ handler: @escaping @Sendable (WatchEvent) -> Void) {
        self.handler = handler
    }

    func onChange(event: WatchEvent) {
        handler(event)
    }
}

/// Forwards fetch/pull/push progress, and asks the person when git needs credentials.
final class RemoteRelay: RemoteObserver {
    private let handler: @Sendable (RemoteProgress) -> Void

    init(_ handler: @escaping @Sendable (RemoteProgress) -> Void) {
        self.handler = handler
    }

    func onProgress(progress: RemoteProgress) {
        handler(progress)
    }

    func askCredential(prompt: String, secret: Bool) -> String? {
        CredentialDialog.ask(prompt, secret: secret)
    }
}

/// Asks for an SSH signing key's passphrase while committing, and remembers whether the person
/// cancelled, so that isn't reported as an error.
final class PromptRelay: CredentialPrompt, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var wasCancelled: Bool {
        lock.withLock { cancelled }
    }

    func askCredential(prompt: String, secret: Bool) -> String? {
        let answer = CredentialDialog.ask(prompt, secret: secret)
        if answer == nil {
            lock.withLock { cancelled = true }
        }
        return answer
    }
}

/// Asks for a username, password, passphrase or confirmation that git or ssh needs. Credential
/// helpers (the keychain) are consulted first, so this only appears when nothing is stored.
enum CredentialDialog {
    /// Called on a core thread, which waits until the person answers.
    static func ask(_ prompt: String, secret: Bool) -> String? {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { show(prompt, secret: secret) }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { show(prompt, secret: secret) }
        }
    }

    @MainActor private static func show(_ prompt: String, secret: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText =
            !secret ? "Git Is Asking"
            : prompt.lowercased().contains("passphrase") ? "Passphrase Required" : "Password Required"
        alert.informativeText = prompt.trimmingCharacters(in: .whitespaces)
        let field = secret ? NSSecureTextField() : NSTextField()
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        field.placeholderString = secret ? (prompt.lowercased().contains("passphrase") ? "Passphrase" : "Password") : nil
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
}
