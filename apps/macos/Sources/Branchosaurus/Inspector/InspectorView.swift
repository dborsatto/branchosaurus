// SPDX-License-Identifier: GPL-3.0-or-later

import BranchosaurusCore
import SwiftUI

/// The column on the right: the selected commit's message and files, or, for the row of
/// uncommitted changes, the files to stage and the commit message.
struct InspectorView: View {
    @Bindable var model: RepositoryModel

    var body: some View {
        Group {
            if model.isWorkingCopySelected {
                WorkingCopyPanel(model: model)
            } else if let commitID = model.selectedCommitID {
                CommitPanel(model: model, commitID: commitID)
                    .id(commitID)
            } else {
                ContentUnavailableView(
                    "No Commit Selected", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
            }
        }
        // Take the column's height whatever the content asks for: a commit with many files would
        // otherwise grow the window, or, when it can't grow, push the whole window's content up
        // under the toolbar. The lists scroll instead.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }
}
