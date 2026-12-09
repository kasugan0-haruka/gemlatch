use std::path::{Path, PathBuf};
use std::process::Stdio;

use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, Command};

use super::{DelegateError, DelegateErrorKind};

#[derive(Clone, Debug, clap::Args)]
pub struct RemoteAttachOptions {
    /// SSH destination on the Chrome host that should receive validated attachments.
    #[arg(long = "remote-attach-ssh", env = "GEMLATCH_REMOTE_ATTACH_SSH", value_name = "HOST")]
    pub ssh: Option<String>,
    /// Optional OpenSSH configuration file.
    #[arg(long = "remote-attach-ssh-config", env = "GEMLATCH_REMOTE_ATTACH_SSH_CONFIG", value_name = "PATH")]
    pub config: Option<PathBuf>,
    /// Absolute POSIX staging directory on the Chrome host.
    #[arg(long = "remote-attach-dir", env = "GEMLATCH_REMOTE_ATTACH_DIR", default_value = "/var/tmp/gemlatch-attach", value_name = "REMOTE_DIR")]
    pub dir: String,
}

fn error(message: impl std::fmt::Display) -> DelegateError {
    DelegateError::new(DelegateErrorKind::LocalError, format!("SSH attachment staging: {message}"))
}

fn shell_quote(s: &str) -> String { format!("'{}'", s.replace('\'', "'\\''")) }

fn stage_path(base: &str, nonce: u128) -> Result<String, DelegateError> {
    let base = base.trim_end_matches('/');
    if !base.starts_with('/') || base.chars().any(char::is_control)
        || base[1..].split('/').any(|c| matches!(c, "" | "." | "..")) {
        return Err(error("expected an absolute staging directory without traversal"));
    }
    Ok(format!("{base}/{nonce:032x}"))
}

fn file_path(dir: &str, index: usize, local: &Path) -> Result<String, DelegateError> {
    let name = local.file_name().and_then(|s| s.to_str()).ok_or_else(|| error("invalid attachment filename"))?;
    let name: String = name.chars().map(|c| if c.is_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '_' }).collect();
    let leaf = format!("{index}_{name}");
    if leaf.len() > 255 { return Err(error("staged filename exceeds 255 bytes")); }
    Ok(format!("{dir}/{leaf}"))
}

impl RemoteAttachOptions {
    fn command(&self, host: &str) -> Command {
        let mut cmd = Command::new("ssh");
        if let Some(config) = &self.config { cmd.arg("-F").arg(config); }
        cmd.args(["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3", "--", host]);
        cmd
    }

    pub(super) async fn open<'a>(&'a self, host: &'a str) -> Result<Stage<'a>, DelegateError> {
        if host.is_empty() || host.starts_with('-') || host.chars().any(|c| c.is_whitespace() || c.is_control()) {
            return Err(error("invalid SSH destination"));
        }
        let dir = stage_path(&self.dir, rand::random())?;
        // The SSH session owns this directory. Closing its stdin (including client
        // exit) runs the remote cleanup even if the upload future is interrupted.
        let script = format!(
            "umask 027; stage={}; mkdir -p -- {} && mkdir -m 0750 -- \"$stage\" || exit 1; \
             trap 'rm -rf -- \"$stage\" || exit 1' 0; trap 'exit 1' HUP INT TERM; \
             printf 'ready\\n'; cat >/dev/null",
            shell_quote(&dir), shell_quote(self.dir.trim_end_matches('/'))
        );
        let mut owner = self.command(host).arg(script).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().map_err(error)?;
        let mut reply = String::new();
        let output = owner.stdout.take().expect("piped SSH output");
        let handshake = BufReader::new(output).read_line(&mut reply).await;
        let stage = Stage { options: self, host, dir, owner };
        if handshake.is_err() || reply.trim_end() != "ready" {
            stage.clean().await?;
            return Err(error("remote staging directory was not ready"));
        }
        Ok(stage)
    }
}

pub(super) struct Stage<'a> {
    options: &'a RemoteAttachOptions,
    host: &'a str,
    dir: String,
    owner: Child,
}

impl Stage<'_> {
    pub(super) async fn copy_files(&self, files: &[PathBuf]) -> Result<Vec<PathBuf>, DelegateError> {
        let mut paths = Vec::with_capacity(files.len());
        for (i, local) in files.iter().enumerate() {
            let path = file_path(&self.dir, i, local)?;
            let input = std::fs::File::open(local).map_err(error)?;
            let script = format!("umask 027; file={}; cat > \"$file\" && chmod 0640 -- \"$file\"", shell_quote(&path));
            let status = self.options.command(self.host).arg(script).stdin(input).kill_on_drop(true).status().await.map_err(error)?;
            if !status.success() { return Err(error(format!("copy of attachment {} failed ({status})", i + 1))); }
            paths.push(PathBuf::from(path));
        }
        Ok(paths)
    }

    pub(super) async fn clean(mut self) -> Result<(), DelegateError> {
        drop(self.owner.stdin.take());
        let status = self.owner.wait().await.map_err(error)?;
        if !status.success() { return Err(error(format!("remote staging session exited with {status}; verify cleanup of {}", self.dir))); }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_absolute_posix_paths_and_distinguishes_duplicate_names() {
        let stage = stage_path("/var/tmp/shared files/", 1).unwrap();
        assert_eq!(stage, "/var/tmp/shared files/00000000000000000000000000000001");
        for base in ["/", ".", "relative", "/tmp/../etc", "/tmp/\n"] { assert!(stage_path(base, 0).is_err()); }
        let file = Path::new("nested/截图 (1).png");
        assert_eq!(file_path(&stage, 0, file).unwrap(), format!("{stage}/0_截图__1_.png"));
        assert_ne!(file_path(&stage, 0, file).unwrap(), file_path(&stage, 1, file).unwrap());
        assert_eq!(shell_quote("/tmp/a'b"), "'/tmp/a'\\''b'");
    }
}
