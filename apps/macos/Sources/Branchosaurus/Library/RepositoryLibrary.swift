// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import BranchosaurusCore
import Foundation
import Observation

/// The repositories in the sidebar, shared by every window, with a summary of each: the current
/// branch, changed files, and distance from the upstream.
///
/// Summaries come from the core in the background when the app becomes active, and from the
/// open repository's model whenever it refreshes.
@MainActor @Observable
final class RepositoryLibrary {
    static let shared = RepositoryLibrary()

    /// Repository roots, sorted by folder name.
    private(set) var urls: [URL] = []
    private(set) var summaries: [URL: RepositorySummary] = [:]
    /// Why a repository can't be summarized, e.g. its folder was moved.
    private(set) var problems: [URL: String] = [:]

    private static let key = "repositories"
    @ObservationIgnored private let persists: Bool
    @ObservationIgnored private var handles: [URL: Repository] = [:]
    @ObservationIgnored private let refreshing = Coalescer()

    private init() {
        #if DEBUG
            // Snapshot runs leave the real library alone, and can bring their own.
            let environment = ProcessInfo.processInfo.environment
            if environment["BRANCHOSAURUS_SNAPSHOT"] != nil {
                persists = false
                urls = Self.sorted(
                    (environment["BRANCHOSAURUS_LIBRARY"] ?? "").split(separator: ":").map {
                        Self.url(forRoot: String($0))
                    })
                return
            }
        #endif
        persists = true
        if let paths = UserDefaults.standard.stringArray(forKey: Self.key) {
            urls = Self.sorted(paths.map(Self.url(forRoot:)))
        } else {
            urls = Self.sorted(Self.migratedRecents())
            save()
        }
    }

    /// The same folder always gets the same URL, so URLs work as identities.
    nonisolated static func url(forRoot path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    func name(of url: URL) -> String {
        summaries[url]?.name ?? url.lastPathComponent
    }

    /// Adds the repository containing `folder`, and returns its root. Throws when the folder isn't
    /// in a repository.
    @discardableResult
    func add(_ folder: URL) async throws -> URL {
        let path = folder.standardizedFileURL.path
        let (repository, root) = try await offMainActor { () -> (Repository, String) in
            let repository = try Repository.discover(path: path)
            let info = try repository.info()
            return (repository, info.workdir ?? info.gitDir)
        }
        let url = Self.url(forRoot: root)
        handles[url] = repository
        if !urls.contains(url) {
            urls = Self.sorted(urls + [url])
            save()
        }
        await refresh(url)
        return url
    }

    /// Takes a repository out of the sidebar. Its folder is left alone.
    func remove(_ url: URL) {
        urls.removeAll { $0 == url }
        summaries[url] = nil
        problems[url] = nil
        handles[url] = nil
        save()
    }

    func refreshAll() {
        // The library lives as long as the app, so holding on to it is fine.
        Task {
            await refreshing.run {
                for url in self.urls {
                    await self.refresh(url)
                }
            }
        }
    }

    func refresh(_ url: URL) async {
        guard FileManager.default.fileExists(atPath: url.path) else {
            handles[url] = nil
            summaries[url] = nil
            problems[url] = "Folder not found"
            return
        }
        do {
            let repository = try await handle(for: url)
            let summary = try await offMainActor { try repository.summary() }
            summaries[url] = summary
            problems[url] = nil
        } catch {
            handles[url] = nil
            summaries[url] = nil
            problems[url] = (error as? BranchosaurusError)?.message ?? error.localizedDescription
        }
    }

    /// A fresher summary from an open repository's model.
    func update(_ url: URL, summary: RepositorySummary) {
        guard urls.contains(url), summaries[url] != summary else { return }
        summaries[url] = summary
        problems[url] = nil
    }

    private func handle(for url: URL) async throws -> Repository {
        if let handle = handles[url] {
            return handle
        }
        let path = url.path
        let handle = try await offMainActor { try Repository.discover(path: path) }
        handles[url] = handle
        return handle
    }

    private func save() {
        guard persists else { return }
        UserDefaults.standard.set(urls.map(\.path), forKey: Self.key)
    }

    private static func sorted(_ urls: [URL]) -> [URL] {
        Array(Set(urls)).sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    /// The recent repositories of earlier versions, which had no sidebar list. Folders in
    /// temporary directories are left out: the system cleans those up.
    private static func migratedRecents() -> [URL] {
        let temporary = ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"]
        return (UserDefaults.standard.stringArray(forKey: "recentRepositories") ?? [])
            .filter { path in
                !temporary.contains { path.hasPrefix($0) } && FileManager.default.fileExists(atPath: path)
            }
            .map(url(forRoot:))
    }
}

/// Adds a repository to the library, telling the person when the folder isn't one. Returns the
/// repository's root.
@MainActor
func addRepository(_ folder: URL) async -> URL? {
    do {
        return try await RepositoryLibrary.shared.add(folder)
    } catch {
        let alert = NSAlert()
        alert.messageText = "Can’t Add “\(folder.lastPathComponent)”"
        alert.informativeText = (error as? BranchosaurusError)?.message ?? error.localizedDescription
        alert.runModal()
        return nil
    }
}

/// Asks for a folder to add to the library.
@MainActor
func chooseRepositoryFolder() -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Add"
    panel.message = "Choose a Git repository"
    return panel.runModal() == .OK ? panel.url : nil
}
