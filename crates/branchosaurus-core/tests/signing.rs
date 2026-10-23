// SPDX-License-Identifier: GPL-3.0-or-later

//! Signing commits with SSH keys, through git and ssh-keygen like in a terminal, and reading the
//! signatures back. Checked against `git log --format=%G?`.

mod support;

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};

use branchosaurus_core::{
    CancelToken, CommitOptions, CredentialPrompter, Error, SignatureFormat, SignatureStatus,
    SigningConfig, add_allowed_signer, global_signing_config, parse_object_id,
    set_global_signing_config,
};
use support::Fixture;

/// An ed25519 key pair in `dir`, with `passphrase` (empty for none). Returns the public key file.
fn ssh_key(dir: &Path, name: &str, passphrase: &str) -> PathBuf {
    let private = dir.join(name);
    let status = Command::new("ssh-keygen")
        .args([
            "-q",
            "-t",
            "ed25519",
            "-C",
            "ada@laptop",
            "-N",
            passphrase,
            "-f",
        ])
        .arg(&private)
        .status()
        .expect("ssh-keygen is installed");
    assert!(status.success());
    private.with_extension("pub")
}

fn public_key(file: &Path) -> String {
    let line = std::fs::read_to_string(file).unwrap();
    line.split_whitespace()
        .take(2)
        .collect::<Vec<_>>()
        .join(" ")
}

/// Signs with `key` in this repository; with `allowed` it can check the signatures too.
fn sign_with(fixture: &Fixture, key: &Path, allowed: bool) {
    fixture.git(&["config", "gpg.format", "ssh"]);
    fixture.git(&["config", "user.signingkey", key.to_str().unwrap()]);
    fixture.git(&["config", "commit.gpgsign", "true"]);
    if allowed {
        let file = fixture.home().join("allowed_signers");
        std::fs::write(&file, format!("ada@example.com {}\n", public_key(key))).unwrap();
        fixture.git(&[
            "config",
            "gpg.ssh.allowedSignersFile",
            file.to_str().unwrap(),
        ]);
    }
}

/// Stages a change, so there is something to commit.
fn change(fixture: &Fixture, text: &str) {
    fixture.write("notes.txt", text);
    fixture.git(&["add", "notes.txt"]);
}

fn options(sign: Option<bool>) -> CommitOptions<'static> {
    static CANCEL: std::sync::OnceLock<CancelToken> = std::sync::OnceLock::new();
    CommitOptions {
        amend: false,
        sign,
        credentials: None,
        cancel: CANCEL.get_or_init(CancelToken::new),
    }
}

#[test]
fn ssh_signed_commits_are_verified() {
    let fixture = Fixture::new();
    let key = ssh_key(fixture.home(), "key", "");
    sign_with(&fixture, &key, true);
    let repo = fixture.repo();

    change(&fixture, "one");
    let signed = repo.commit("signed", false).unwrap();
    assert_eq!(fixture.git(&["log", "-1", "--format=%G?"]).trim(), "G");
    let signature = repo.commit_signature(signed).unwrap().expect("signed");
    assert_eq!(signature.format, SignatureFormat::Ssh);
    assert_eq!(signature.status, SignatureStatus::Good);
    assert_eq!(signature.signer.as_deref(), Some("ada@example.com"));
    assert!(signature.key.unwrap().starts_with("SHA256:"));
    assert!(signature.details.contains("Good"), "{}", signature.details);

    let config = repo.signing_config();
    assert!(config.sign_commits);
    assert_eq!(config.format, SignatureFormat::Ssh);
    assert_eq!(config.key.as_deref(), key.to_str());

    // The commit box's switch wins over commit.gpgsign, both ways.
    change(&fixture, "two");
    let unsigned = repo.commit_with("unsigned", options(Some(false))).unwrap();
    assert_eq!(repo.commit_signature(unsigned).unwrap(), None);
    fixture.git(&["config", "commit.gpgsign", "false"]);
    change(&fixture, "three");
    let forced = repo.commit_with("forced", options(Some(true))).unwrap();
    assert!(repo.commit_signature(forced).unwrap().is_some());
}

#[test]
fn ssh_signatures_need_allowed_signers_to_be_checked() {
    let fixture = Fixture::new();
    let key = ssh_key(fixture.home(), "key", "");
    sign_with(&fixture, &key, false);
    let repo = fixture.repo();
    change(&fixture, "one");
    let id = repo.commit("signed", false).unwrap();
    let signature = repo.commit_signature(id).unwrap().expect("signed");
    assert_eq!(signature.status, SignatureStatus::Unverifiable);
    assert!(
        signature.details.contains("allowedSignersFile"),
        "{}",
        signature.details
    );
}

/// Answers prompts with a fixed reply and remembers them.
struct Prompter {
    reply: Option<String>,
    prompts: Mutex<Vec<(String, bool)>>,
}

impl CredentialPrompter for Prompter {
    fn ask(&self, prompt: &str, secret: bool) -> Option<String> {
        self.prompts
            .lock()
            .unwrap()
            .push((prompt.to_owned(), secret));
        self.reply.clone()
    }
}

#[test]
fn passphrases_are_asked_through_the_app() {
    let fixture = Fixture::new();
    let key = ssh_key(fixture.home(), "locked", "s3cret");
    sign_with(&fixture, &key, true);
    let repo = fixture.repo();
    let cancel = CancelToken::new();
    let commit = |reply: Option<&str>| {
        change(&fixture, reply.unwrap_or("cancelled"));
        let prompter = Arc::new(Prompter {
            reply: reply.map(str::to_owned),
            prompts: Mutex::new(Vec::new()),
        });
        let result = repo.commit_with(
            "signed",
            CommitOptions {
                amend: false,
                sign: None,
                credentials: Some(prompter.clone()),
                cancel: &cancel,
            },
        );
        let prompts = prompter.prompts.lock().unwrap().clone();
        (result, prompts)
    };

    let (result, prompts) = commit(Some("s3cret"));
    let id = result.unwrap();
    assert_eq!(prompts.len(), 1, "{prompts:?}");
    assert!(
        prompts[0].0.to_lowercase().contains("passphrase"),
        "{prompts:?}"
    );
    assert!(prompts[0].1, "passphrases are secret");
    let signature = repo.commit_signature(id).unwrap().expect("signed");
    assert_eq!(signature.status, SignatureStatus::Good);

    // Cancelling the prompt fails the commit, explained.
    let (result, _) = commit(None);
    match result {
        Err(Error::Signing(message)) => assert!(message.contains("passphrase"), "{message}"),
        other => panic!("expected a signing error, got {other:?}"),
    }
    assert_eq!(fixture.rev_parse("HEAD"), id.to_string());
}

#[test]
fn signing_failures_are_explained() {
    let fixture = Fixture::new();
    sign_with(&fixture, &fixture.home().join("missing.pub"), false);
    change(&fixture, "one");
    match fixture.repo().commit("signed", false) {
        Err(Error::Signing(message)) => {
            assert!(message.contains("user.signingkey"), "{message}");
            assert!(
                message.contains("Couldn't load public key"),
                "git's own words follow: {message}"
            );
        }
        other => panic!("expected a signing error, got {other:?}"),
    }
}

#[test]
fn global_settings_round_trip_and_trust_your_own_key() {
    let fixture = Fixture::new();
    let git = fixture.cli();
    assert_eq!(
        global_signing_config(&git).unwrap(),
        SigningConfig::default()
    );

    let key = ssh_key(fixture.home(), "key", "");
    let config = SigningConfig {
        sign_commits: true,
        format: SignatureFormat::Ssh,
        key: Some(key.display().to_string()),
        allowed_signers: None,
    };
    set_global_signing_config(&git, &config).unwrap();
    assert_eq!(global_signing_config(&git).unwrap(), config);
    // The repository picks them up, its own `commit.gpgsign = false` aside.
    fixture.git(&["config", "--unset", "commit.gpgsign"]);
    let repo = fixture.repo();

    git.run(
        fixture.home(),
        ["config", "--global", "user.email", "ada@example.com"],
    )
    .unwrap();
    let file = add_allowed_signer(&git, &public_key(&key)).unwrap();
    assert_eq!(file, fixture.home().join(".config/git/allowed_signers"));
    // Adding it again doesn't repeat it.
    add_allowed_signer(&git, &public_key(&key)).unwrap();
    assert_eq!(std::fs::read_to_string(&file).unwrap().lines().count(), 1);
    assert_eq!(
        global_signing_config(&git)
            .unwrap()
            .allowed_signers
            .as_deref(),
        Some("~/.config/git/allowed_signers")
    );

    change(&fixture, "one");
    let id = repo.commit("signed with global settings", false).unwrap();
    assert_eq!(
        repo.commit_signature(id)
            .unwrap()
            .map(|signature| signature.status),
        Some(SignatureStatus::Good)
    );

    // Turning it off keeps the key.
    let off = SigningConfig {
        sign_commits: false,
        ..global_signing_config(&git).unwrap()
    };
    set_global_signing_config(&git, &off).unwrap();
    assert_eq!(global_signing_config(&git).unwrap(), off);
    change(&fixture, "two");
    let id = repo.commit("unsigned", false).unwrap();
    assert_eq!(repo.commit_signature(id).unwrap(), None);
    assert!(parse_object_id(&id.to_string()).is_ok());
}
