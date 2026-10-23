// SPDX-License-Identifier: GPL-3.0-or-later

//! Commit signing. Git signs (`commit.gpgsign`, `gpg.format`, `user.signingkey`) and checks
//! signatures (`%G?`); this module reads what it found, explains why signing failed, and reads
//! and writes the settings and lists the keys an app's settings offer.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use gix::ObjectId;
use gix::bstr::ByteSlice;

use crate::cli::{GitCli, tool_path};
use crate::error::Context;
use crate::{Error, Repository, Result};

/// The kind of signature, from `gpg.format`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SignatureFormat {
    /// GnuPG, git's default.
    #[default]
    OpenPgp,
    Ssh,
    /// S/MIME certificates, through gpgsm or smimesign.
    X509,
}

impl SignatureFormat {
    /// The `gpg.format` value.
    pub fn config_value(self) -> &'static str {
        match self {
            Self::OpenPgp => "openpgp",
            Self::Ssh => "ssh",
            Self::X509 => "x509",
        }
    }

    fn from_config(value: Option<&str>) -> Self {
        match value.map(str::to_ascii_lowercase).as_deref() {
            Some("ssh") => Self::Ssh,
            Some("x509") => Self::X509,
            _ => Self::OpenPgp,
        }
    }

    /// Recognises a signature by its armor.
    fn of_signature(signature: &[u8]) -> Self {
        if signature.starts_with(b"-----BEGIN SSH SIGNATURE") {
            Self::Ssh
        } else if signature.starts_with(b"-----BEGIN SIGNED MESSAGE") {
            Self::X509
        } else {
            Self::OpenPgp
        }
    }
}

/// What checking a commit's signature found (git's `%G?`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SignatureStatus {
    /// Good, by a key that is trusted (GPG) or listed as an allowed signer (SSH).
    Good,
    /// Good, but nothing says whose key it is (GPG: unknown validity).
    GoodUntrusted,
    /// Good, but the signature or the key has expired.
    Expired,
    /// Good, but the key has been revoked.
    Revoked,
    /// The commit doesn't match its signature.
    Bad,
    /// It can't be checked here: the public key is missing, or for SSH there is no
    /// allowed-signers file.
    Unverifiable,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CommitSignature {
    pub format: SignatureFormat,
    pub status: SignatureStatus,
    /// Who signed: the GPG user id, or the SSH principal (usually an email).
    pub signer: Option<String>,
    /// The key that signed: a GPG key id, or an SSH key fingerprint.
    pub key: Option<String>,
    /// What gpg or ssh-keygen said, or why the signature can't be checked.
    pub details: String,
}

/// How commits are signed: the `commit.gpgsign`, `gpg.format`, `user.signingkey` and
/// `gpg.ssh.allowedSignersFile` settings.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SigningConfig {
    /// Commits are signed unless asked otherwise.
    pub sign_commits: bool,
    pub format: SignatureFormat,
    /// A GPG key id or fingerprint; for SSH, a public key file or `key::` and the key itself.
    /// Without one, GPG picks a key by the committer's email and SSH can't sign.
    pub key: Option<String>,
    /// SSH: the file listing whose keys git trusts when checking signatures.
    pub allowed_signers: Option<String>,
}

/// A key that `user.signingkey` can be set to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SigningKey {
    pub format: SignatureFormat,
    /// The `user.signingkey` value: a GPG fingerprint, or an SSH public key file or `key::` line.
    pub value: String,
    /// The GPG user id, or the SSH key's comment or file name.
    pub label: String,
    /// SSH: the public key (`ssh-ed25519 AAAA…`), as allowed-signers files list it. GPG: the
    /// key's id.
    pub public_key: String,
}

impl Repository {
    /// The signing settings that apply in this repository: its own, then global and system ones.
    pub fn signing_config(&self) -> SigningConfig {
        let repo = self.local();
        let config = repo.config_snapshot();
        let string = |key: &str| {
            config
                .string(key)
                .map(|value| value.to_str_lossy().into_owned())
        };
        SigningConfig {
            sign_commits: config.boolean("commit.gpgsign").unwrap_or(false),
            format: SignatureFormat::from_config(string("gpg.format").as_deref()),
            key: string("user.signingkey").filter(|key| !key.is_empty()),
            allowed_signers: string("gpg.ssh.allowedSignersFile").filter(|path| !path.is_empty()),
        }
    }

    /// The commit's signature and what checking it found, or `None` if it isn't signed. Unsigned
    /// commits are answered without running git; signed ones run gpg or ssh-keygen, so call this
    /// for one commit at a time, off the UI thread.
    pub fn commit_signature(&self, id: ObjectId) -> Result<Option<CommitSignature>> {
        let format = {
            let repo = self.local();
            let commit = repo
                .find_commit(id)
                .map_err(|_| Error::NotFound(format!("commit {id}")))?;
            let decoded = commit.decode().context("reading the commit")?;
            let signature = decoded
                .extra_headers()
                .pgp_signature()
                .or_else(|| decoded.extra_headers().find("gpgsig-sha256"));
            match signature {
                Some(signature) => SignatureFormat::of_signature(signature.trim_start()),
                None => return Ok(None),
            }
        };
        let output = self.run_git(
            [
                "log",
                "-1",
                "--no-show-signature",
                "--format=%G?%x00%GS%x00%GK%x00%GG",
                &id.to_string(),
                "--",
            ],
            None,
        )?;
        let output = String::from_utf8_lossy(&output);
        let mut fields = output.splitn(4, '\0');
        let mut next = || fields.next().map(str::trim).unwrap_or_default().to_owned();
        let (letter, signer, key, details) = (next(), next(), next(), next());
        let status = match letter.as_str() {
            "G" => SignatureStatus::Good,
            "U" => SignatureStatus::GoodUntrusted,
            "X" | "Y" => SignatureStatus::Expired,
            "R" => SignatureStatus::Revoked,
            "B" => SignatureStatus::Bad,
            _ => SignatureStatus::Unverifiable,
        };
        let details = if details.is_empty() && status == SignatureStatus::Unverifiable {
            match format {
                SignatureFormat::Ssh if self.signing_config().allowed_signers.is_none() => {
                    "Git needs an allowed-signers file (gpg.ssh.allowedSignersFile) to check SSH \
                     signatures."
                        .to_owned()
                }
                _ => "The key that made this signature isn't available here.".to_owned(),
            }
        } else {
            details
        };
        let present = |value: String| (!value.is_empty()).then_some(value);
        Ok(Some(CommitSignature {
            format,
            status,
            signer: present(signer),
            key: present(key),
            details,
        }))
    }
}

/// The user's own signing settings (`~/.gitconfig` or `~/.config/git/config`), which an app's
/// settings show and change. They apply in the terminal too.
pub fn global_signing_config(git: &GitCli) -> Result<SigningConfig> {
    let output = match git.run(
        home(),
        [
            "config",
            "--global",
            "--includes",
            "-z",
            "--get-regexp",
            r"^(commit\.gpgsign|gpg\.format|user\.signingkey|gpg\.ssh\.allowedsignersfile)$",
        ],
    ) {
        Ok(output) => output,
        // Nothing matched, or there is no global configuration file yet.
        Err(Error::GitCommand { stderr, .. }) if stderr.is_empty() => Vec::new(),
        Err(error) => return Err(error),
    };
    let mut config = SigningConfig::default();
    for entry in output
        .split(|byte| *byte == 0)
        .filter(|entry| !entry.is_empty())
    {
        let entry = String::from_utf8_lossy(entry);
        let (key, value) = entry.split_once('\n').unwrap_or((&entry, ""));
        match key {
            "commit.gpgsign" => {
                config.sign_commits = matches!(
                    value.to_ascii_lowercase().as_str(),
                    "true" | "yes" | "on" | "1"
                )
            }
            "gpg.format" => config.format = SignatureFormat::from_config(Some(value)),
            "user.signingkey" if !value.is_empty() => config.key = Some(value.to_owned()),
            "gpg.ssh.allowedsignersfile" if !value.is_empty() => {
                config.allowed_signers = Some(value.to_owned())
            }
            _ => {}
        }
    }
    Ok(config)
}

/// Writes the user's own signing settings. `None` fields are removed.
pub fn set_global_signing_config(git: &GitCli, config: &SigningConfig) -> Result<()> {
    let set = |key: &str, value: Option<&str>| -> Result<()> {
        match value {
            Some(value) => git
                .run(home(), ["config", "--global", key, value])
                .map(drop),
            // Exit status 5: it wasn't set.
            None => match git.run(home(), ["config", "--global", "--unset-all", key]) {
                Ok(_) => Ok(()),
                Err(Error::GitCommand { stderr, .. }) if stderr.is_empty() => Ok(()),
                Err(error) => Err(error),
            },
        }
    };
    set(
        "commit.gpgsign",
        Some(if config.sign_commits { "true" } else { "false" }),
    )?;
    set("gpg.format", Some(config.format.config_value()))?;
    set("user.signingkey", config.key.as_deref())?;
    set(
        "gpg.ssh.allowedSignersFile",
        config.allowed_signers.as_deref(),
    )
}

/// Lets git check SSH signatures made with `public_key` (`ssh-ed25519 AAAA…`) by the user: adds
/// it with their `user.email` to the allowed-signers file. Without a file configured, creates
/// `~/.config/git/allowed_signers` and points `gpg.ssh.allowedSignersFile` at it. Returns the
/// file.
pub fn add_allowed_signer(git: &GitCli, public_key: &str) -> Result<PathBuf> {
    let get = |key: &str, kind: Option<&str>| -> Option<String> {
        let mut args = vec!["config", "--global", "--includes"];
        args.extend(kind);
        args.extend(["--get", key]);
        let output = git.run(home(), args).ok()?;
        let value = String::from_utf8_lossy(&output).trim().to_owned();
        (!value.is_empty()).then_some(value)
    };
    let email = get("user.email", None)
        .ok_or_else(|| Error::Unsupported("Set your email in git (user.email) first.".into()))?;
    let mut parts = public_key.split_whitespace();
    let (Some(kind), Some(key)) = (parts.next(), parts.next()) else {
        return Err(Error::Unsupported(format!(
            "`{public_key}` isn't an SSH public key."
        )));
    };
    if get("gpg.ssh.allowedSignersFile", None).is_none() {
        git.run(
            home(),
            [
                "config",
                "--global",
                "gpg.ssh.allowedSignersFile",
                "~/.config/git/allowed_signers",
            ],
        )?;
    }
    // Git expands `~` with its own HOME.
    let file = get("gpg.ssh.allowedSignersFile", Some("--type=path"))
        .map(PathBuf::from)
        .ok_or_else(|| Error::NotFound("the allowed-signers file setting".into()))?;
    let io = |source| Error::Io {
        context: "updating the allowed-signers file",
        source,
    };
    let existing = std::fs::read_to_string(&file).unwrap_or_default();
    let already = existing.lines().any(|line| {
        let mut words = line.split_whitespace();
        words.next() == Some(email.as_str()) && line.contains(key)
    });
    if !already {
        if let Some(parent) = file.parent() {
            std::fs::create_dir_all(parent).map_err(io)?;
        }
        let mut contents = existing;
        if !contents.is_empty() && !contents.ends_with('\n') {
            contents.push('\n');
        }
        contents.push_str(&format!("{email} namespaces=\"git\" {kind} {key}\n"));
        std::fs::write(&file, contents).map_err(io)?;
    }
    Ok(file)
}

/// Keys the user could sign with: SSH keys in the agent and in `~/.ssh`, and GPG secret keys.
pub fn signing_keys(git: &GitCli) -> Vec<SigningKey> {
    let mut keys = Vec::new();
    // Files first: their path is the better `user.signingkey`.
    if let Some(home) = std::env::var_os("HOME") {
        let ssh = Path::new(&home).join(".ssh");
        let mut files: Vec<PathBuf> = std::fs::read_dir(&ssh)
            .map(|entries| {
                entries
                    .filter_map(|entry| entry.ok().map(|entry| entry.path()))
                    .collect()
            })
            .unwrap_or_default();
        files.sort();
        for file in files
            .iter()
            .filter(|file| file.extension().is_some_and(|ext| ext == "pub"))
        {
            let Ok(line) = std::fs::read_to_string(file) else {
                continue;
            };
            let name = file
                .file_name()
                .map(|name| name.to_string_lossy().into_owned())
                .unwrap_or_default();
            if let Some(key) = ssh_key(line.trim(), file.display().to_string(), Some(name)) {
                keys.push(key);
            }
        }
    }
    if let Some(output) = run_tool("ssh-add", &["-L"]) {
        for line in String::from_utf8_lossy(&output).lines() {
            let line = line.trim();
            let Some(key) = ssh_key(line, format!("key::{line}"), None) else {
                continue;
            };
            if !keys.iter().any(|known| known.public_key == key.public_key) {
                keys.push(key);
            }
        }
    }
    let gpg = git
        .run(
            home(),
            ["config", "--global", "--includes", "--get", "gpg.program"],
        )
        .ok()
        .map(|output| String::from_utf8_lossy(&output).trim().to_owned())
        .filter(|program| !program.is_empty())
        .unwrap_or_else(|| "gpg".to_owned());
    if let Some(output) = run_tool(&gpg, &["--list-secret-keys", "--with-colons"]) {
        keys.extend(gpg_secret_keys(&String::from_utf8_lossy(&output)));
    }
    keys
}

/// An SSH public key line (`ssh-ed25519 AAAA… comment`) as a signing key.
fn ssh_key(line: &str, value: String, file_name: Option<String>) -> Option<SigningKey> {
    let mut words = line.split_whitespace();
    let (kind, key) = (words.next()?, words.next()?);
    if !(kind.starts_with("ssh-") || kind.starts_with("ecdsa-") || kind.starts_with("sk-")) {
        return None;
    }
    let comment = words.collect::<Vec<_>>().join(" ");
    Some(SigningKey {
        format: SignatureFormat::Ssh,
        value,
        label: file_name.filter(|_| comment.is_empty()).unwrap_or_else(|| {
            if comment.is_empty() {
                kind.to_owned()
            } else {
                comment
            }
        }),
        public_key: format!("{kind} {key}"),
    })
}

/// Usable secret keys from `gpg --list-secret-keys --with-colons`.
fn gpg_secret_keys(listing: &str) -> Vec<SigningKey> {
    let mut keys: Vec<SigningKey> = Vec::new();
    // Fields: type, validity, length, algorithm, key id, …, capabilities (12th).
    let mut current: Option<(String, bool)> = None;
    for line in listing.lines() {
        let fields: Vec<&str> = line.split(':').collect();
        match fields.first() {
            Some(&"sec") => {
                let usable = !matches!(fields.get(1), Some(&("e" | "r" | "d" | "i")))
                    && fields.get(11).is_some_and(|caps| caps.contains('S'));
                current = Some((
                    fields.get(4).copied().unwrap_or_default().to_owned(),
                    usable,
                ));
            }
            Some(&"fpr") => {
                if let Some((id, true)) = &current
                    && !keys.iter().any(|key| key.public_key == *id)
                {
                    keys.push(SigningKey {
                        format: SignatureFormat::OpenPgp,
                        value: fields.get(9).copied().unwrap_or(id.as_str()).to_owned(),
                        label: String::new(),
                        public_key: id.clone(),
                    });
                }
            }
            Some(&"uid") => {
                if let (Some((id, true)), Some(key)) = (&current, keys.last_mut())
                    && key.public_key == *id
                    && key.label.is_empty()
                {
                    key.label = fields
                        .get(9)
                        .copied()
                        .unwrap_or_default()
                        .replace("\\x3a", ":");
                }
            }
            Some(&"ssb") => current = None,
            _ => {}
        }
    }
    keys
}

/// Runs a helper like ssh-add or gpg with the extended `PATH`; `None` if it isn't there or fails.
fn run_tool(program: &str, args: &[&str]) -> Option<Vec<u8>> {
    let mut command = Command::new(program);
    command
        .args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    if let Some(path) = tool_path() {
        command.env("PATH", path);
    }
    let output = command.output().ok()?;
    output.status.success().then_some(output.stdout)
}

/// Where git runs for `--global` settings: any existing directory will do, and home is the
/// natural one. It may not exist (a container's `HOME`), and git can't start in a missing folder.
fn home() -> &'static Path {
    static HOME: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    HOME.get_or_init(|| {
        std::env::var_os("HOME")
            .map(PathBuf::from)
            .filter(|home| home.is_dir())
            .unwrap_or_else(std::env::temp_dir)
    })
}

/// Turns a failed `git commit` that couldn't sign into [`Error::Signing`], saying what to do.
pub(crate) fn explain_failure(error: Error) -> Error {
    let Error::GitCommand { stderr, .. } = &error else {
        return error;
    };
    match signing_problem(stderr) {
        Some(problem) => Error::Signing(format!("{problem}\n\n{}", stderr.trim())),
        None => error,
    }
}

fn signing_problem(stderr: &str) -> Option<&'static str> {
    let text = stderr.to_lowercase();
    let gpg_failed = text.contains("gpg failed to sign");
    if gpg_failed && (text.contains("cannot exec") || text.contains("cannot run")) {
        Some(
            "Git couldn't find gpg. Install GnuPG (for example with `brew install gnupg`), or set \
             gpg.program to its full path.",
        )
    } else if text.contains("inappropriate ioctl for device")
        || text.contains("no pinentry")
        || (text.contains("pinentry") && gpg_failed)
    {
        Some(
            "gpg needs your key's passphrase, but its prompt (pinentry) only works in a terminal. \
             Install pinentry-mac (`brew install pinentry-mac`), add `pinentry-program` with its \
             path to ~/.gnupg/gpg-agent.conf, and run `gpgconf --kill gpg-agent`.",
        )
    } else if text.contains("no secret key") || text.contains("unusable secret key") {
        Some(
            "gpg has no usable secret key for this commit. Choose a key in Settings, or check that \
             user.signingkey names one of your keys.",
        )
    } else if text.contains("incorrect passphrase") {
        Some("The SSH signing key's passphrase was wrong, or the prompt was cancelled.")
    } else if text.contains("couldn't load public key") {
        Some(
            "Git couldn't read the SSH signing key. Set user.signingkey to a public key file, or \
             to `key::` followed by the key.",
        )
    } else if gpg_failed || text.contains("failed to sign") || text.contains("signing failed") {
        Some("The commit couldn't be signed.")
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explains_common_signing_failures() {
        let problem = |stderr: &str| signing_problem(stderr).unwrap_or("none");
        assert!(
            problem("fatal: cannot exec '/no/such/gpg': No such file or directory\nerror: gpg failed to sign the data:")
                .contains("find gpg")
        );
        assert!(
            problem("gpg: signing failed: Inappropriate ioctl for device\nerror: gpg failed to sign the data")
                .contains("pinentry")
        );
        assert!(
            problem("error: Load key \"k\": incorrect passphrase supplied to decrypt private key?")
                .contains("passphrase")
        );
        assert!(
            problem("error: Couldn't load public key k.pub: No such file or directory?")
                .contains("user.signingkey")
        );
        assert_eq!(problem("fatal: no changes added to commit"), "none");
    }

    #[test]
    fn reads_ssh_public_keys() {
        let key = ssh_key(
            "ssh-ed25519 AAAAC3Nz ada@laptop",
            "/home/ada/.ssh/id.pub".into(),
            Some("id.pub".into()),
        )
        .unwrap();
        assert_eq!(key.label, "ada@laptop");
        assert_eq!(key.public_key, "ssh-ed25519 AAAAC3Nz");
        let bare = ssh_key(
            "sk-ssh-ed25519@openssh.com AAAAGnNr",
            "/k.pub".into(),
            Some("k.pub".into()),
        )
        .unwrap();
        assert_eq!(bare.label, "k.pub");
        assert!(ssh_key("not a key", String::new(), None).is_none());
    }

    #[test]
    fn reads_gpg_secret_keys() {
        let listing = "\
sec:u:255:22:1111AAAA2222BBBB:1700000000:::u:::scESC:::+:::ed25519:::0:
fpr:::::::::0123456789ABCDEF01231111AAAA2222BBBB:
grp:::::::::AAAA:
uid:u::::1700000000::HASH::Ada Lovelace <ada@example.com>::::::::::0:
ssb:u:255:18:3333CCCC4444DDDD:1700000000::::::e:::+:::cv25519::
fpr:::::::::FFFF3333CCCC4444DDDD:
sec:e:255:22:5555EEEE6666FFFF:1600000000:1650000000::u:::scESC:::+:::ed25519:::0:
fpr:::::::::AAAA5555EEEE6666FFFF:
uid:e::::1600000000::HASH::Old Key <old@example.com>::::::::::0:
";
        let keys = gpg_secret_keys(listing);
        assert_eq!(keys.len(), 1, "{keys:?}");
        assert_eq!(keys[0].value, "0123456789ABCDEF01231111AAAA2222BBBB");
        assert_eq!(keys[0].label, "Ada Lovelace <ada@example.com>");
        assert_eq!(keys[0].public_key, "1111AAAA2222BBBB");
    }
}
