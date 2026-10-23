// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import SwiftUI

/// The detail pane when no repository is selected: a welcome when the library is empty, a hint
/// otherwise.
struct WelcomeView: View {
    let hasRepositories: Bool
    let add: () -> Void

    var body: some View {
        if hasRepositories {
            ContentUnavailableView(
                "No Repository Selected", systemImage: "sidebar.left",
                description: Text("Choose a repository in the sidebar."))
        } else {
            VStack(spacing: 24) {
                VStack(spacing: 8) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .frame(width: 112, height: 112)
                        .accessibilityHidden(true)
                    Text("Branchosaurus")
                        .font(.largeTitle.weight(.semibold))
                    Text("A fast, native Git client")
                        .foregroundStyle(.secondary)
                }
                Button(action: add) {
                    Label("Add Repository…", systemImage: "plus")
                        .frame(minWidth: 180)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Text("You can also drop repository folders on the sidebar.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
