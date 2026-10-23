// SPDX-License-Identifier: GPL-3.0-or-later

//! A repository at a glance, for lists of repositories: the checked-out branch, how many files
//! have changes, and how far the branch is from its upstream. Much cheaper than loading history,
//! though it still reads the working copy's status.

use std::collections::BTreeSet;

use gix::ObjectId;
use gix::bstr::ByteSlice;

use crate::error::Context;
use crate::repo::{Head, RepositoryState};
use crate::{Repository, Result};

/// Ahead and behind counts stop here, so unrelated histories don't walk every commit.
pub const MAX_TRACKING_COUNT: u32 = 10_000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RepositorySummary {
    /// Directory name of the working tree (or of the git dir for bare repositories).
    pub name: String,
    pub head: Head,
    /// Files with changes, staged or not (untracked included) or in conflict, each counted once.
    pub changed_files: u32,
    /// How far the checked-out branch is from its upstream, when it has one.
    pub tracking: Option<Tracking>,
    pub state: Option<RepositoryState>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Tracking {
    /// The upstream's short name, e.g. `origin/main`.
    pub upstream: String,
    /// Commits on the branch that the upstream lacks, at most [`MAX_TRACKING_COUNT`].
    pub ahead: u32,
    /// Commits on the upstream that the branch lacks, at most [`MAX_TRACKING_COUNT`].
    pub behind: u32,
}

impl Repository {
    pub fn summary(&self) -> Result<RepositorySummary> {
        let info = self.info()?;
        let changed_files = match info.workdir {
            Some(_) => {
                let status = self.status()?;
                let mut paths = BTreeSet::new();
                paths.extend(status.staged.iter().map(|entry| &entry.path));
                paths.extend(status.unstaged.iter().map(|entry| &entry.path));
                paths.extend(status.conflicted.iter());
                paths.len() as u32
            }
            None => 0,
        };
        Ok(RepositorySummary {
            name: info.name,
            head: info.head,
            changed_files,
            // A summary without counts beats no summary (e.g. a shallow clone missing history).
            tracking: self.tracking().ok().flatten(),
            state: info.state,
        })
    }

    /// How far the checked-out branch is from its upstream. `None` when HEAD is detached, the
    /// branch has no commits or no upstream, or the upstream hasn't been fetched yet.
    pub fn tracking(&self) -> Result<Option<Tracking>> {
        let repo = self.local();
        let head = repo.head().context("reading HEAD")?;
        let (Some(branch), Some(local)) = (head.referent_name(), head.id()) else {
            return Ok(None);
        };
        let Some(Ok(upstream_name)) =
            repo.branch_remote_tracking_ref_name(branch, gix::remote::Direction::Fetch)
        else {
            return Ok(None);
        };
        let Ok(mut upstream_ref) = repo.find_reference(upstream_name.as_ref()) else {
            return Ok(None);
        };
        let Ok(upstream) = upstream_ref.peel_to_id() else {
            return Ok(None);
        };
        let (local, upstream) = (local.detach(), upstream.detach());
        Ok(Some(Tracking {
            upstream: upstream_name.as_ref().shorten().to_str_lossy().into_owned(),
            ahead: count_only_in(&repo, local, upstream)?,
            behind: count_only_in(&repo, upstream, local)?,
        }))
    }
}

/// Commits reachable from `tip` but not from `hidden`, up to [`MAX_TRACKING_COUNT`].
fn count_only_in(repo: &gix::Repository, tip: ObjectId, hidden: ObjectId) -> Result<u32> {
    if tip == hidden {
        return Ok(0);
    }
    let walk = repo
        .rev_walk([tip])
        .with_hidden([hidden])
        .all()
        .context("counting commits")?;
    let mut count = 0;
    for commit in walk {
        commit.context("counting commits")?;
        count += 1;
        if count == MAX_TRACKING_COUNT {
            break;
        }
    }
    Ok(count)
}
