use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};

use ignore::WalkBuilder;

use super::{
    AgentTools, EXCLUDED, MAX_FILE_BYTES, MUTATION_RESPONSE_BYTES, TRUNCATED, ToolError, ToolResult,
};
use crate::guard::truncate_utf8;
use crate::sandbox::SandboxPath;

impl AgentTools {
    pub(super) fn bounded_read(&self, result: ToolResult<String>) -> String {
        let text = result.unwrap_or_else(|error| format!("[ERROR] {error}"));
        truncate_utf8(&text, self.response_bytes, TRUNCATED)
    }

    pub(super) fn relative(&self, path: &Path) -> String {
        self.sandbox.display_path(path)
    }

    pub(super) fn resolve_path(&self, input: &str) -> ToolResult<PathBuf> {
        let unrestricted = self.sandbox.is_unrestricted();
        reject_reserved_with_mode(Path::new(input), unrestricted)?;
        let resolved = self.sandbox.resolve_existing(input)?;
        if let Ok(rel) = resolved.strip_prefix(self.sandbox.root()) {
            reject_reserved_with_mode(rel, unrestricted)?;
        } else {
            reject_external_reserved(&resolved)?;
        }
        Ok(resolved)
    }

    pub(super) fn resolve_path_for_create(&self, input: &str) -> ToolResult<PathBuf> {
        let unrestricted = self.sandbox.is_unrestricted();
        reject_reserved_with_mode(Path::new(input), unrestricted)?;
        let resolved = self.sandbox.resolve_for_write(input)?;
        if let Ok(rel) = resolved.strip_prefix(self.sandbox.root()) {
            reject_reserved_with_mode(rel, unrestricted)?;
        } else {
            reject_external_reserved(&resolved)?;
        }
        match fs::symlink_metadata(&resolved) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(resolved),
            Ok(_) => Err(problem(format!(
                "cannot create {}: path already exists",
                self.relative(&resolved)
            ))),
            Err(error) => Err(error.into()),
        }
    }
}

pub(super) fn bounded(result: ToolResult<String>) -> String {
    let text = match result {
        Ok(text) => text,
        Err(error) => format!("[ERROR] {error}"),
    };
    truncate_utf8(&text, MUTATION_RESPONSE_BYTES, TRUNCATED)
}

pub(super) fn problem(message: impl Into<String>) -> ToolError {
    io::Error::other(message.into()).into()
}

pub(super) fn tail_utf8(input: &str, max_bytes: usize) -> String {
    if input.len() <= max_bytes {
        return input.to_owned();
    }
    let prefix = "...[tail]\n";
    if max_bytes <= prefix.len() {
        return truncate_utf8(input, max_bytes, "");
    }
    let budget = max_bytes - prefix.len();
    let mut start = input.len() - budget;
    while start < input.len() && !input.is_char_boundary(start) {
        start += 1;
    }
    format!("{prefix}{}", &input[start..])
}

pub(super) fn poisoned<T>(_: std::sync::PoisonError<T>) -> io::Error {
    io::Error::other("workspace ledger lock poisoned")
}

pub(crate) fn reject_reserved(path: &Path) -> ToolResult<()> {
    reject_reserved_with_mode(path, false)
}

pub(crate) fn reject_reserved_with_mode(path: &Path, unrestricted: bool) -> ToolResult<()> {
    let _ = unrestricted;
    for component in path.components() {
        if let Component::Normal(part) = component {
            let name = part.to_string_lossy();
            if EXCLUDED
                .iter()
                .any(|reserved| name.eq_ignore_ascii_case(reserved))
                || name.contains(':')
            {
                return Err(problem(format!(
                    "reserved/generated workspace path: {}",
                    path.display()
                )));
            }
        }
    }
    Ok(())
}

pub(super) fn reject_external_reserved(path: &Path) -> ToolResult<()> {
    for component in path.components() {
        if let Component::Normal(part) = component {
            let name = part.to_string_lossy();
            if name.eq_ignore_ascii_case(".git")
                || name.eq_ignore_ascii_case(".mcp-trash")
                || name.contains(':')
            {
                return Err(problem(format!(
                    "reserved/generated workspace path: {}",
                    path.display()
                )));
            }
        }
    }
    Ok(())
}

pub(super) fn walk(path: &Path, sandbox: &SandboxPath) -> WalkBuilder {
    let sandbox = sandbox.clone();
    let mut builder = WalkBuilder::new(path);
    builder
        .git_ignore(true)
        .git_exclude(true)
        .git_global(false)
        .hidden(false)
        .require_git(false)
        .follow_links(false)
        .sort_by_file_name(|a, b| a.cmp(b))
        .filter_entry(move |entry| {
            !entry.file_type().is_some_and(|kind| kind.is_symlink())
                && !sandbox.is_protected(entry.path())
                && (entry.depth() == 0
                    || !EXCLUDED.iter().any(|name| {
                        entry
                            .file_name()
                            .to_string_lossy()
                            .eq_ignore_ascii_case(name)
                    }))
        });
    builder
}

pub(super) fn read_text(path: &Path) -> ToolResult<String> {
    if !path.is_file() {
        return Err(problem(format!("not a regular file: {}", path.display())));
    }
    let mut bytes = Vec::new();
    File::open(path)?
        .take(MAX_FILE_BYTES + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(problem("file exceeds 8MiB safety limit; narrow the input"));
    }
    if bytes.contains(&0) {
        return Err(problem(
            "binary file is not supported by this text tool (use read_image for supported PNG/JPEG/WebP/GIF images if enabled)",
        ));
    }
    Ok(String::from_utf8(bytes)?)
}

pub(crate) fn clip_chars(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        text.to_owned()
    } else {
        text.chars()
            .take(max.saturating_sub(1))
            .chain(std::iter::once('…'))
            .collect()
    }
}
