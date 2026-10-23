// SPDX-License-Identifier: GPL-3.0-or-later

//! Repository summaries, checked against `git status` and `git rev-list --count`.

mod support;

use branchosaurus_core::{Head, Tracking};
use support::Fixture;

/// A remote-tracking branch for `main`, the way `git clone` would set it up.
fn track(fixture: &Fixture, upstream_target: &str) {
    fixture.git(&["remote", "add", "origin", "https://example.com/repo.git"]);
    fixture.git(&["update-ref", "refs/remotes/origin/main", upstream_target]);
    fixture.git(&["config", "branch.main.remote", "origin"]);
    fixture.git(&["config", "branch.main.merge", "refs/heads/main"]);
}

fn git_count(fixture: &Fixture, range: &str) -> u32 {
    fixture
        .git(&["rev-list", "--count", range])
        .trim()
        .parse()
        .unwrap()
}

#[test]
fn counts_changed_files_once() {
    let fixture = Fixture::new();
    fixture.write("a.txt", "one\n");
    fixture.write("b.txt", "one\n");
    fixture.commit_all("initial");
    // Staged and then changed again: one file.
    fixture.write("a.txt", "two\n");
    fixture.git(&["add", "a.txt"]);
    fixture.write("a.txt", "three\n");
    fixture.write("b.txt", "two\n");
    fixture.write("new.txt", "new\n");

    let summary = fixture.repo().summary().unwrap();
    assert_eq!(summary.changed_files, 3);
    let git = fixture.git(&["status", "--porcelain"]).lines().count();
    assert_eq!(summary.changed_files as usize, git);
    assert!(matches!(summary.head, Head::Branch { ref name, .. } if name == "main"));
    assert_eq!(summary.tracking, None);
    assert_eq!(summary.state, None);
}

#[test]
fn counts_commits_ahead_and_behind_the_upstream() {
    let fixture = Fixture::new();
    fixture.commit("base");
    fixture.git(&["switch", "--quiet", "-c", "theirs"]);
    let theirs = fixture.commit("theirs");
    fixture.git(&["switch", "--quiet", "main"]);
    fixture.git(&["branch", "--quiet", "-D", "theirs"]);
    fixture.commit("mine 1");
    fixture.commit("mine 2");
    track(&fixture, &theirs);

    let tracking = fixture.repo().tracking().unwrap();
    assert_eq!(
        tracking,
        Some(Tracking {
            upstream: "origin/main".into(),
            ahead: git_count(&fixture, "origin/main..main"),
            behind: git_count(&fixture, "main..origin/main"),
        })
    );
    assert_eq!(tracking.map(|t| (t.ahead, t.behind)), Some((2, 1)));
    assert_eq!(
        fixture.repo().summary().unwrap().tracking.map(|t| t.ahead),
        Some(2)
    );
}

#[test]
fn in_sync_detached_and_untracked_branches() {
    let fixture = Fixture::new();
    let first = fixture.commit("one");
    let repo = || fixture.repo();
    // No upstream configured.
    assert_eq!(repo().tracking().unwrap(), None);

    track(&fixture, &first);
    let in_sync = repo().tracking().unwrap().unwrap();
    assert_eq!((in_sync.ahead, in_sync.behind), (0, 0));

    // The upstream ref is gone, as before the first fetch.
    fixture.git(&["update-ref", "-d", "refs/remotes/origin/main"]);
    assert_eq!(repo().tracking().unwrap(), None);

    fixture.git(&["switch", "--quiet", "--detach", &first]);
    assert_eq!(repo().tracking().unwrap(), None);
    assert!(matches!(
        repo().summary().unwrap().head,
        Head::Detached { .. }
    ));
}
