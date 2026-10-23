// SPDX-License-Identifier: GPL-3.0-or-later

import BranchosaurusCore
import Foundation
import Observation

/// What the center shows in place of the graph: the diff of a file picked in the inspector.
enum OpenDiff: Equatable {
    case commit(id: String, change: FileChange)
    case workingCopy(ChangeSelection)
}

/// A branch or tag, as the branch picker lists them.
enum RefItem: Hashable {
    case localBranch(fullName: String)
    case remoteBranch(fullName: String)
    case tag(fullName: String)
}

/// A long-running remote operation, shown with progress and a Cancel button.
struct OperationStatus: Equatable {
    var title: String
    var detail: String?
    /// 0…1, when git reports a percentage.
    var fraction: Double?
}

/// An error to show in an alert.
struct AlertMessage: Identifiable, Equatable, Sendable {
    let id = UUID()
    let title: String
    let message: String
}

/// A request to show the New Branch sheet.
struct NewBranchRequest: Identifiable {
    let id = UUID()
    /// Commit to start from, or `nil` for HEAD.
    let start: String?
    /// What the branch starts from, for the sheet's text ("main", "a1b2c3d4").
    let startDescription: String
}

/// Everything a window shows about one repository, and the actions it offers. Core calls block, so
/// they run on background tasks and their results are applied here, on the main actor.
@MainActor @Observable
final class RepositoryModel {
    let url: URL

    private(set) var repository: Repository?
    private(set) var info: RepositoryInfo?
    private(set) var refs: Refs?
    /// Names of the configured remotes.
    private(set) var remotes: [String] = []
    private(set) var status: WorkingCopyStatus?
    /// How far the checked-out branch is from its upstream.
    private(set) var tracking: Tracking?
    /// How commits are signed here (`commit.gpgsign`, `gpg.format`, `user.signingkey`).
    private(set) var signingConfig: SigningConfig?
    /// The commit box's Sign switch, when it differs from `commit.gpgsign`. Cleared after
    /// each commit.
    var signOverride: Bool?

    /// Whether the next commit is signed.
    var signsNextCommit: Bool {
        signOverride ?? signingConfig?.signCommits ?? false
    }
    private(set) var history: History?
    private(set) var historyProgress: HistoryProgress?
    private(set) var openError: String?
    private(set) var historyError: String?

    /// The commit selected in the history list, or `workingCopyID` for uncommitted changes.
    var selectedCommitID: String?
    /// A file's diff, shown in place of the graph until closed.
    var openDiff: OpenDiff?
    /// A discard waiting for confirmation.
    var pendingDiscard: PendingDiscard?

    /// The selection key of the row for uncommitted changes.
    static let workingCopyID = "working-copy"

    var isWorkingCopySelected: Bool { selectedCommitID == Self.workingCopyID }

    /// The commit message being written, kept while switching between views.
    var commitMessage = ""
    var amendCommit = false {
        didSet {
            if amendCommit && !oldValue && commitMessage.isEmpty {
                Task { await prefillAmendMessage() }
            }
        }
    }

    /// The remote operation in progress, if any.
    var operation: OperationStatus?
    var alert: AlertMessage?
    var newBranchRequest: NewBranchRequest?

    @ObservationIgnored var operationCancel: CancelToken?
    @ObservationIgnored private var historyCancel: CancelToken?
    @ObservationIgnored private var historyGeneration = 0
    @ObservationIgnored private var watcher: Watcher?
    @ObservationIgnored private var statusRefresh = Coalescer()
    @ObservationIgnored private var historyRefresh = Coalescer()
    @ObservationIgnored private var opened = false
    /// Whether the loaded history has a row for uncommitted changes.
    @ObservationIgnored private var historyHasWorkingCopy = false

    init(url: URL) {
        self.url = url
    }

    var branchName: String? {
        switch info?.head {
        case let .branch(name, _): name
        case let .detached(target): String(target.prefix(8))
        case nil: nil
        }
    }

    var changeCount: Int {
        guard let status else { return 0 }
        return status.staged.count + status.unstaged.count + status.conflicted.count
    }

    /// Whether history should start with a row for uncommitted changes.
    private var wantsWorkingCopyRow: Bool {
        info?.workdir != nil && changeCount > 0
    }

    var canCommit: Bool {
        let hasMessage = !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasChanges = !(status?.staged.isEmpty ?? true)
        return hasMessage && (hasChanges || amendCommit) && operation == nil
    }

    // MARK: Loading

    /// Opens the repository the first time its view appears. Switching back to it later finds it
    /// loaded, and kept current by the watcher.
    func openIfNeeded() async {
        guard !opened else { return }
        opened = true
        await open()
    }

    func open() async {
        openError = nil
        let path = url.path
        do {
            repository = try await offMainActor { try Repository.discover(path: path) }
            await reload()
            startWatching()
        } catch {
            openError = describe(error)
        }
    }

    func reload() async {
        await refreshRefsAndStatus()
        await loadHistory()
    }

    /// Branches, HEAD and the working copy. Cheap enough to run whenever something changes.
    func refreshRefsAndStatus() async {
        guard let repository else { return }
        await statusRefresh.run { [weak self] in
            do {
                let (info, refs, remotes, status, tracking, signing) = try await offMainActor {
                    let info = try repository.info()
                    let status = info.workdir == nil ? nil : try repository.status()
                    let tracking = try? repository.tracking()
                    return (
                        info, try repository.refs(), try repository.remotes(), status, tracking ?? nil,
                        repository.signingConfig()
                    )
                }
                guard let self else { return }
                self.info = info
                self.refs = refs
                self.remotes = remotes
                self.status = status
                self.tracking = tracking
                self.signingConfig = signing
                self.publishSummary()
                // The row for uncommitted changes comes and goes with them.
                if self.history != nil, self.wantsWorkingCopyRow != self.historyHasWorkingCopy {
                    Task { await self.loadHistory() }
                }
            } catch {
                self?.openError = self?.describe(error)
            }
        }
    }

    func loadHistory() async {
        guard let repository else { return }
        await historyRefresh.run { [weak self] in
            await self?.loadHistory(from: repository)
        }
    }

    private func loadHistory(from repository: Repository) async {
        historyCancel?.cancel()
        let cancel = CancelToken()
        historyCancel = cancel
        historyGeneration += 1
        let generation = historyGeneration
        historyError = nil

        let relay = ProgressRelay { [weak self] progress in
            Task { @MainActor in
                guard let self, self.historyGeneration == generation else { return }
                self.historyProgress = progress
            }
        }
        let workingCopy = wantsWorkingCopyRow
        do {
            let history = try await offMainActor {
                try repository.loadHistory(observer: relay, cancel: cancel, workingCopy: workingCopy)
            }
            guard generation == historyGeneration else { return }
            self.history = history
            historyHasWorkingCopy = workingCopy
            historyProgress = nil
            if isWorkingCopySelected && !workingCopy {
                selectedCommitID = nil
                if case .workingCopy = openDiff { openDiff = nil }
            }
            if selectedCommitID == nil {
                selectedCommitID =
                    workingCopy
                    ? Self.workingCopyID
                    : info?.head.target ?? (try? history.rows(start: 0, count: 1))?.first?.id
            }
        } catch let error as BranchosaurusError where error.isCancellation {
            // A newer load replaced this one.
        } catch {
            historyError = describe(error)
        }
    }

    /// Shows the commit a branch or tag points to in History.
    func reveal(_ item: RefItem) {
        if let target = target(of: item) {
            selectedCommitID = target
            openDiff = nil
        }
    }

    func target(of item: RefItem) -> String? {
        guard let refs else { return nil }
        switch item {
        case let .localBranch(fullName):
            return refs.localBranches.first { $0.fullName == fullName }?.target
        case let .remoteBranch(fullName):
            return refs.remoteBranches.first { $0.fullName == fullName }?.target
        case let .tag(fullName):
            return refs.tags.first { $0.fullName == fullName }?.target
        }
    }

    /// Keeps the sidebar's line about this repository as current as this model.
    private func publishSummary() {
        guard let info else { return }
        var changed = Set<Data>()
        if let status {
            changed.formUnion(status.staged.map(\.path.bytes))
            changed.formUnion(status.unstaged.map(\.path.bytes))
            changed.formUnion(status.conflicted.map(\.bytes))
        }
        RepositoryLibrary.shared.update(
            url,
            summary: RepositorySummary(
                name: info.name, head: info.head, changedFiles: UInt32(changed.count), tracking: tracking,
                state: info.state))
    }

    // MARK: Watching

    private func startWatching() {
        guard let repository, watcher == nil else { return }
        let relay = WatchRelay { [weak self] event in
            Task { @MainActor in await self?.repositoryChanged(event) }
        }
        watcher = try? repository.watch(observer: relay)
    }

    private func repositoryChanged(_ event: WatchEvent) async {
        // Our own operations refresh when they finish.
        guard operation == nil else { return }
        await refreshRefsAndStatus()
        if event.refs {
            await loadHistory()
        }
    }

    func close() {
        historyCancel?.cancel()
        operationCancel?.cancel()
        watcher?.stop()
        watcher = nil
    }

    func describe(_ error: Error) -> String {
        (error as? BranchosaurusError)?.message ?? error.localizedDescription
    }
}

/// Runs a refresh, and if more requests arrive while it runs, runs it once more afterwards instead
/// of once per request.
@MainActor
final class Coalescer {
    private var running = false
    private var again = false

    func run(_ work: @escaping @MainActor () async -> Void) async {
        if running {
            again = true
            return
        }
        running = true
        repeat {
            again = false
            await work()
        } while again
        running = false
    }
}

extension Head {
    /// The commit HEAD points to, if there is one.
    var target: String? {
        switch self {
        case let .branch(_, target): target
        case let .detached(target): target
        }
    }
}

/// Runs blocking core work off the main actor.
func offMainActor<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached(priority: .userInitiated, operation: work).value
}
