use anyhow::{anyhow, Result};
use base64::{engine::general_purpose::STANDARD as BASE64_STANDARD, Engine as _};
use hippo_proto::{ErrorCode, GitChangedFile, GitCommitSummary, TreeEntry};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    io::{Read, Seek, SeekFrom, Write},
    path::{Component, Path, PathBuf},
};
use uuid::Uuid;

pub const DEFAULT_FILE_READ_LIMIT_BYTES: u64 = 16 * 1024 * 1024;
pub const MIN_CONFIGURABLE_READ_BYTES: u64 = 64 * 1024;
pub const MAX_CONFIGURABLE_READ_BYTES: u64 = 128 * 1024 * 1024;
const MAX_DIFF_PREVIEW_BYTES: usize = 2 * 1024 * 1024;
const MAX_BINARY_FILE_BYTES: u64 = 64 * 1024 * 1024;
const MAX_BINARY_CHUNK_BYTES: usize = 1_500_000;
const MAX_WRITE_BYTES: usize = 16 * 1024 * 1024;
const MAX_DIFF_BYTES: usize = 1024 * 1024;
const MAX_UNTRACKED_DIFF_FILES: usize = 100;
const MAX_UNTRACKED_DIFF_BYTES: usize = 128 * 1024;

#[derive(Debug)]
pub struct WorkspaceError {
    pub code: ErrorCode,
    pub message: String,
}

impl WorkspaceError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

impl std::fmt::Display for WorkspaceError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for WorkspaceError {}

/// Resolve `rel_path` strictly inside `workspace_root`, rejecting `..`, symlinks escaping the jail,
/// and dangling symlinks on write targets.
pub fn resolve_jailed_path(
    workspace_root: &Path,
    rel_path: &str,
    must_exist: bool,
) -> std::result::Result<PathBuf, WorkspaceError> {
    if rel_path.contains('\0') {
        return Err(WorkspaceError::new(
            ErrorCode::PathForbidden,
            "invalid null byte in path",
        ));
    }

    let root_canon = fs::canonicalize(workspace_root)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, format!("workspace missing: {e}")))?;

    let rel = Path::new(rel_path);
    if rel.is_absolute() {
        return Err(WorkspaceError::new(
            ErrorCode::PathForbidden,
            "absolute paths are forbidden",
        ));
    }
    for comp in rel.components() {
        match comp {
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(WorkspaceError::new(
                    ErrorCode::PathForbidden,
                    "path traversal outside workspace is forbidden",
                ));
            }
            Component::Normal(s) if s == ".git" => {
                return Err(WorkspaceError::new(
                    ErrorCode::PathForbidden,
                    "accessing .git internals is forbidden",
                ));
            }
            _ => {}
        }
    }

    // Walk components incrementally checking symlink_metadata so broken/dangling symlinks are caught.
    let mut cur = root_canon.clone();
    let normal_comps: Vec<_> = rel
        .components()
        .filter_map(|c| match c {
            Component::Normal(s) => Some(s),
            _ => None,
        })
        .collect();

    for (idx, comp) in normal_comps.iter().enumerate() {
        let is_last = idx + 1 == normal_comps.len();
        cur.push(comp);
        match fs::symlink_metadata(&cur) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    if !must_exist && is_last {
                        return Err(WorkspaceError::new(
                            ErrorCode::PathForbidden,
                            "cannot write through a symbolic link",
                        ));
                    }
                    let target_canon = fs::canonicalize(&cur).map_err(|_| {
                        WorkspaceError::new(
                            ErrorCode::PathForbidden,
                            "dangling or unreadable symbolic link is forbidden",
                        )
                    })?;
                    if !target_canon.starts_with(&root_canon) {
                        return Err(WorkspaceError::new(
                            ErrorCode::PathForbidden,
                            "symlink escapes workspace jail",
                        ));
                    }
                    cur = target_canon;
                }
            }
            Err(_) => {
                if must_exist {
                    return Err(WorkspaceError::new(ErrorCode::NotFound, "not found"));
                }
                // Remaining components do not exist yet; cur's parent has already been verified inside root_canon.
                for rem in &normal_comps[idx + 1..] {
                    cur.push(rem);
                }
                return Ok(cur);
            }
        }
    }

    if must_exist {
        let target_canon = fs::canonicalize(&cur)
            .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, format!("not found: {e}")))?;
        if !target_canon.starts_with(&root_canon) {
            return Err(WorkspaceError::new(
                ErrorCode::PathForbidden,
                "symlink escapes workspace jail",
            ));
        }
        return Ok(target_canon);
    }

    Ok(cur)
}

pub fn list_tree(
    workspace_root: &Path,
    rel_path: &str,
) -> std::result::Result<Vec<TreeEntry>, WorkspaceError> {
    let target = if rel_path.is_empty() || rel_path == "." {
        fs::canonicalize(workspace_root)
            .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?
    } else {
        resolve_jailed_path(workspace_root, rel_path, true)?
    };

    let mut entries = Vec::new();
    let rd = fs::read_dir(&target)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
    let root_canon = fs::canonicalize(workspace_root)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;

    for item in rd.flatten() {
        let name = item.file_name().to_string_lossy().into_owned();
        if name == ".git" || name == "target" || name == "node_modules" {
            continue;
        }
        let Ok(smeta) = fs::symlink_metadata(item.path()) else {
            continue;
        };
        let meta = if smeta.file_type().is_symlink() {
            let Ok(canon) = fs::canonicalize(item.path()) else {
                continue;
            };
            if !canon.starts_with(&root_canon) {
                continue;
            }
            let Ok(m) = fs::metadata(&canon) else {
                continue;
            };
            m
        } else {
            smeta
        };
        let path_rel = item
            .path()
            .strip_prefix(&root_canon)
            .unwrap_or(&item.path())
            .to_string_lossy()
            .replace('\\', "/");
        entries.push(TreeEntry {
            name,
            path: path_rel,
            is_dir: meta.is_dir(),
            size_bytes: if meta.is_file() { meta.len() } else { 0 },
        });
    }

    entries.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then_with(|| a.name.cmp(&b.name)));
    Ok(entries)
}

pub fn resolve_file_read_limit_bytes(requested: Option<u64>) -> u64 {
    requested
        .unwrap_or(DEFAULT_FILE_READ_LIMIT_BYTES)
        .clamp(MIN_CONFIGURABLE_READ_BYTES, MAX_CONFIGURABLE_READ_BYTES)
}

#[allow(dead_code)]
pub fn read_file_checked(
    workspace_root: &Path,
    rel_path: &str,
) -> std::result::Result<(String, String, bool), WorkspaceError> {
    read_file_checked_with_limit(workspace_root, rel_path, None)
}

pub fn read_file_checked_with_limit(
    workspace_root: &Path,
    rel_path: &str,
    max_bytes: Option<u64>,
) -> std::result::Result<(String, String, bool), WorkspaceError> {
    let limit_bytes = resolve_file_read_limit_bytes(max_bytes);
    let target = resolve_jailed_path(workspace_root, rel_path, true)?;
    let meta = fs::symlink_metadata(&target)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
    if !meta.is_file() {
        return Err(WorkspaceError::new(
            ErrorCode::InvalidRequest,
            "target is not a regular file",
        ));
    }
    if meta.len() > limit_bytes {
        return Err(WorkspaceError::new(
            ErrorCode::InvalidRequest,
            format!(
                "File exceeds {} MB read limit — increase File Read Limit in Settings.",
                (limit_bytes / (1024 * 1024)).max(1)
            ),
        ));
    }

    let limit_usize = limit_bytes as usize;
    let mut file = open_regular_readonly(&target)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
    let mut hasher = Sha256::new();
    let mut preview = Vec::with_capacity((meta.len() as usize).min(limit_usize));
    let mut buf = [0u8; 64 * 1024];
    let mut total_read = 0u64;

    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
        if n == 0 {
            break;
        }
        total_read += n as u64;
        if total_read > limit_bytes {
            return Err(WorkspaceError::new(
                ErrorCode::InvalidRequest,
                format!(
                    "File exceeds {} MB read limit — increase File Read Limit in Settings.",
                    (limit_bytes / (1024 * 1024)).max(1)
                ),
            ));
        }
        hasher.update(&buf[..n]);
        preview.extend_from_slice(&buf[..n]);
    }

    let sha = format!("{:x}", hasher.finalize());

    let content = String::from_utf8(preview).map_err(|_| {
        WorkspaceError::new(ErrorCode::InvalidRequest, "file is not valid UTF-8 text")
    })?;
    Ok((content, sha, false))
}

pub struct FileBytesChunk {
    pub offset: u64,
    pub total_bytes: u64,
    pub data_b64: String,
    pub mime_type: String,
    pub sha256: String,
    pub eof: bool,
}

pub fn guess_mime_type(rel_path: &str) -> &'static str {
    let ext = Path::new(rel_path)
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase());
    match ext.as_deref() {
        Some("png") => "image/png",
        Some("jpg") | Some("jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("bmp") => "image/bmp",
        Some("ico") => "image/x-icon",
        Some("svg") => "image/svg+xml",
        Some("mp4") | Some("m4v") => "video/mp4",
        Some("webm") => "video/webm",
        Some("mov") => "video/quicktime",
        Some("mkv") => "video/x-matroska",
        Some("avi") => "video/x-msvideo",
        Some("3gp") => "video/3gpp",
        Some("ogv") => "video/ogg",
        Some("mp3") => "audio/mpeg",
        Some("wav") => "audio/wav",
        Some("ogg") => "audio/ogg",
        Some("pdf") => "application/pdf",
        Some("zip") => "application/zip",
        Some("json") => "application/json",
        Some("html") | Some("htm") => "text/html",
        Some("css") => "text/css",
        Some("js") | Some("mjs") => "application/javascript",
        Some("txt") | Some("md") | Some("rs") | Some("dart") | Some("ts") | Some("tsx")
        | Some("py") | Some("yaml") | Some("yml") | Some("toml") | Some("xml") | Some("csv") => {
            "text/plain"
        }
        _ => "application/octet-stream",
    }
}

#[allow(dead_code)]
pub fn read_file_bytes_checked(
    workspace_root: &Path,
    rel_path: &str,
    offset: u64,
    limit: Option<u32>,
) -> std::result::Result<FileBytesChunk, WorkspaceError> {
    read_file_bytes_checked_with_limit(workspace_root, rel_path, offset, limit, None)
}

pub fn read_file_bytes_checked_with_limit(
    workspace_root: &Path,
    rel_path: &str,
    offset: u64,
    limit: Option<u32>,
    max_bytes: Option<u64>,
) -> std::result::Result<FileBytesChunk, WorkspaceError> {
    let binary_limit = max_bytes
        .unwrap_or(MAX_BINARY_FILE_BYTES)
        .clamp(MAX_BINARY_FILE_BYTES, MAX_CONFIGURABLE_READ_BYTES);
    let target = resolve_jailed_path(workspace_root, rel_path, true)?;
    let meta = fs::symlink_metadata(&target)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
    if !meta.is_file() {
        return Err(WorkspaceError::new(
            ErrorCode::InvalidRequest,
            "target is not a regular file",
        ));
    }
    let total_bytes = meta.len();
    if total_bytes > binary_limit {
        return Err(WorkspaceError::new(
            ErrorCode::InvalidRequest,
            format!(
                "file exceeds {} MB mobile binary read limit — increase File Read Limit in Settings",
                binary_limit / (1024 * 1024)
            ),
        ));
    }

    let chunk_limit = limit
        .map(|v| v as usize)
        .unwrap_or(MAX_BINARY_CHUNK_BYTES)
        .clamp(1, MAX_BINARY_CHUNK_BYTES);

    let mut file = open_regular_readonly(&target)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;

    if offset >= total_bytes {
        return Ok(FileBytesChunk {
            offset,
            total_bytes,
            data_b64: String::new(),
            mime_type: guess_mime_type(rel_path).to_string(),
            sha256: String::new(),
            eof: true,
        });
    }

    file.seek(SeekFrom::Start(offset))
        .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;

    let mut chunk =
        Vec::with_capacity((total_bytes.saturating_sub(offset) as usize).min(chunk_limit));
    let mut limited = file.take(chunk_limit as u64);
    limited
        .read_to_end(&mut chunk)
        .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;

    let mut hasher = Sha256::new();
    hasher.update(&chunk);
    let sha256 = format!("{:x}", hasher.finalize());
    let eof = offset.saturating_add(chunk.len() as u64) >= total_bytes;

    Ok(FileBytesChunk {
        offset,
        total_bytes,
        data_b64: BASE64_STANDARD.encode(&chunk),
        mime_type: guess_mime_type(rel_path).to_string(),
        sha256,
        eof,
    })
}

pub fn write_file_optimistic(
    workspace_root: &Path,
    rel_path: &str,
    content: &str,
    base_sha256: &str,
    dirty_in_ide: bool,
    force_dirty: bool,
) -> std::result::Result<String, WorkspaceError> {
    if content.len() > MAX_WRITE_BYTES {
        return Err(WorkspaceError::new(
            ErrorCode::InvalidRequest,
            format!(
                "write payload exceeds {} MB limit",
                MAX_WRITE_BYTES / (1024 * 1024)
            ),
        ));
    }
    if dirty_in_ide && !force_dirty {
        return Err(WorkspaceError::new(
            ErrorCode::DirtyBufferConflict,
            "file has unsaved edits in the open IDE; save in IDE or pass force_dirty",
        ));
    }

    let target = resolve_jailed_path(workspace_root, rel_path, false)?;
    match fs::symlink_metadata(&target) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_file() {
                return Err(WorkspaceError::new(
                    ErrorCode::PathForbidden,
                    "refusing to write to symlink or non-regular file",
                ));
            }
            let mut file = open_regular_readonly(&target)
                .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
            let current_sha = stream_sha256(&mut file)
                .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
            if current_sha != base_sha256 {
                return Err(WorkspaceError::new(
                    ErrorCode::HashMismatch,
                    format!("file modified on disk (expected {base_sha256}, found {current_sha})"),
                ));
            }
        }
        Err(_) => {
            if !base_sha256.is_empty() {
                return Err(WorkspaceError::new(
                    ErrorCode::HashMismatch,
                    "target file does not exist but non-empty base_sha256 was provided",
                ));
            }
        }
    }

    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
        let root_canon = fs::canonicalize(workspace_root)
            .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
        let parent_canon = fs::canonicalize(parent)
            .map_err(|e| WorkspaceError::new(ErrorCode::PathForbidden, e.to_string()))?;
        if !parent_canon.starts_with(&root_canon) {
            return Err(WorkspaceError::new(
                ErrorCode::PathForbidden,
                "parent directory escapes workspace jail",
            ));
        }

        // Atomic write in verified parent dir.
        let file_name = target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("hippo_edit");
        let tmp = parent_canon.join(format!(".{file_name}.{}.hippo.tmp", Uuid::new_v4()));
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
        f.write_all(content.as_bytes())
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
        f.sync_all()
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
        fs::rename(&tmp, parent_canon.join(file_name))
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
    }

    Ok(sha256_hex(content.as_bytes()))
}

fn git_command(workspace_root: &Path) -> tokio::process::Command {
    let mut cmd = tokio::process::Command::new("git");
    cmd.arg("-C")
        .arg(workspace_root)
        .args(["-c", "diff.external=", "-c", "core.quotePath=false"])
        .env("GIT_TERMINAL_PROMPT", "0");
    cmd
}

fn trim_utf8_prefix(bytes: &[u8], limit: usize) -> &[u8] {
    if bytes.len() <= limit {
        return bytes;
    }
    let mut end = limit;
    let min_end = limit.saturating_sub(4);
    while end > min_end && std::str::from_utf8(&bytes[..end]).is_err() {
        end -= 1;
    }
    &bytes[..end]
}

fn format_diff_output(stdout: &[u8]) -> String {
    if stdout.len() > MAX_DIFF_BYTES {
        let slice = trim_utf8_prefix(stdout, MAX_DIFF_BYTES);
        let mut s = String::from_utf8_lossy(slice).into_owned();
        s.push_str("\n\n... [diff truncated at 1 MB] ...");
        return s;
    }
    String::from_utf8_lossy(stdout).into_owned()
}

fn decode_file_preview(bytes: &[u8]) -> (Option<String>, bool) {
    let truncated = bytes.len() > MAX_DIFF_PREVIEW_BYTES;
    let slice = trim_utf8_prefix(bytes, MAX_DIFF_PREVIEW_BYTES);
    match std::str::from_utf8(slice) {
        Ok(s) => (Some(s.to_string()), truncated),
        Err(_) => (None, false),
    }
}

pub fn validate_git_commit_hash(hash: &str) -> std::result::Result<(), WorkspaceError> {
    if !(4..=64).contains(&hash.len()) || !hash.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(WorkspaceError::new(
            ErrorCode::InvalidRequest,
            "invalid commit hash",
        ));
    }
    Ok(())
}

pub fn validate_git_rel_path(rel_path: &str) -> std::result::Result<(), WorkspaceError> {
    if rel_path.is_empty() || rel_path.contains('\0') {
        return Err(WorkspaceError::new(
            ErrorCode::PathForbidden,
            "invalid relative path",
        ));
    }
    let rel = Path::new(rel_path);
    if rel.is_absolute() {
        return Err(WorkspaceError::new(
            ErrorCode::PathForbidden,
            "absolute paths are forbidden",
        ));
    }
    for comp in rel.components() {
        match comp {
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(WorkspaceError::new(
                    ErrorCode::PathForbidden,
                    "path traversal outside workspace is forbidden",
                ));
            }
            Component::Normal(s) if s == ".git" => {
                return Err(WorkspaceError::new(
                    ErrorCode::PathForbidden,
                    "accessing .git internals is forbidden",
                ));
            }
            _ => {}
        }
    }
    Ok(())
}

fn parse_raw_and_numstat(tokens: &[&[u8]]) -> Vec<GitChangedFile> {
    let mut status_map: HashMap<String, (String, Option<String>)> = HashMap::new();
    let mut files: Vec<GitChangedFile> = Vec::new();
    let mut idx = 0usize;

    while idx < tokens.len() {
        let tok = tokens[idx];
        let trimmed = tok.strip_prefix(b"\n").unwrap_or(tok);
        if trimmed.is_empty() {
            idx += 1;
            continue;
        }
        if trimmed.starts_with(b":") {
            let line = String::from_utf8_lossy(trimmed);
            let status_raw = line.split_whitespace().last().unwrap_or("M");
            let status = status_raw
                .chars()
                .next()
                .map(|c| c.to_ascii_uppercase().to_string())
                .unwrap_or_else(|| "M".to_string());
            idx += 1;
            if (status == "R" || status == "C") && idx + 1 < tokens.len() {
                let old_path = String::from_utf8_lossy(tokens[idx]).into_owned();
                let new_path = String::from_utf8_lossy(tokens[idx + 1]).into_owned();
                idx += 2;
                status_map.insert(new_path, (status, Some(old_path)));
            } else if idx < tokens.len() {
                let path = String::from_utf8_lossy(tokens[idx]).into_owned();
                idx += 1;
                status_map.insert(path, (status, None));
            }
            continue;
        }

        let line = String::from_utf8_lossy(trimmed);
        let mut parts = line.splitn(3, '\t');
        let (Some(adds_s), Some(dels_s), Some(rest)) = (parts.next(), parts.next(), parts.next())
        else {
            idx += 1;
            continue;
        };
        let is_binary = adds_s == "-" || dels_s == "-";
        let additions = if is_binary {
            0
        } else {
            adds_s.parse::<u64>().unwrap_or(0)
        };
        let deletions = if is_binary {
            0
        } else {
            dels_s.parse::<u64>().unwrap_or(0)
        };

        let (path, inline_old) = if rest.is_empty() && idx + 2 < tokens.len() {
            let old_p = String::from_utf8_lossy(tokens[idx + 1]).into_owned();
            let new_p = String::from_utf8_lossy(tokens[idx + 2]).into_owned();
            idx += 3;
            (new_p, Some(old_p))
        } else {
            idx += 1;
            (rest.to_string(), None)
        };

        let (status, mapped_old) = status_map
            .remove(&path)
            .unwrap_or_else(|| ("M".to_string(), None));
        files.push(GitChangedFile {
            path,
            old_path: inline_old.or(mapped_old),
            status,
            additions,
            deletions,
            is_binary,
        });
    }

    if files.is_empty() && !status_map.is_empty() {
        for (path, (status, old_path)) in status_map {
            files.push(GitChangedFile {
                path,
                old_path,
                status,
                additions: 0,
                deletions: 0,
                is_binary: false,
            });
        }
        files.sort_by(|a, b| a.path.cmp(&b.path));
    }

    files
}

fn synthesize_untracked_diff(path: &str, content: &str) -> (String, u64) {
    let lines: Vec<&str> = if content.is_empty() {
        Vec::new()
    } else {
        content.split('\n').collect()
    };
    let effective = if content.ends_with('\n') && !lines.is_empty() {
        &lines[..lines.len() - 1]
    } else {
        &lines[..]
    };
    let count = effective.len() as u64;
    let mut out = format!("diff --git a/{path} b/{path}\nnew file mode 100644\n");
    if count == 0 {
        return (out, 0);
    }
    out.push_str(&format!(
        "--- /dev/null\n+++ b/{path}\n@@ -0,0 +1,{count} @@\n"
    ));
    for line in effective {
        out.push('+');
        out.push_str(line);
        out.push('\n');
    }
    (out, count)
}

pub struct GitHistoryData {
    pub is_git_repo: bool,
    pub branch: Option<String>,
    pub working_files: Vec<GitChangedFile>,
    pub working_diff: String,
    pub commits: Vec<GitCommitSummary>,
    pub has_more_commits: bool,
}

pub async fn git_diff(workspace_root: &Path) -> Result<String> {
    let out = git_command(workspace_root)
        .args(["diff", "--no-ext-diff", "--no-textconv"])
        .output()
        .await?;
    if !out.status.success() {
        return Err(anyhow!(
            "git diff failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    Ok(format_diff_output(&out.stdout))
}

async fn git_has_head(workspace_root: &Path) -> bool {
    git_command(workspace_root)
        .args(["rev-parse", "--verify", "--quiet", "HEAD"])
        .output()
        .await
        .map(|o| o.status.success())
        .unwrap_or(false)
}

pub async fn git_history(workspace_root: &Path, limit: u32, offset: u32) -> Result<GitHistoryData> {
    let inside = git_command(workspace_root)
        .args(["rev-parse", "--is-inside-work-tree"])
        .output()
        .await;
    let Ok(inside_out) = inside else {
        return Ok(GitHistoryData {
            is_git_repo: false,
            branch: None,
            working_files: Vec::new(),
            working_diff: String::new(),
            commits: Vec::new(),
            has_more_commits: false,
        });
    };
    if !inside_out.status.success() || String::from_utf8_lossy(&inside_out.stdout).trim() != "true"
    {
        return Ok(GitHistoryData {
            is_git_repo: false,
            branch: None,
            working_files: Vec::new(),
            working_diff: String::new(),
            commits: Vec::new(),
            has_more_commits: false,
        });
    }

    let branch = {
        let sym = git_command(workspace_root)
            .args(["symbolic-ref", "--short", "HEAD"])
            .output()
            .await
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|s| !s.is_empty());
        if sym.is_some() {
            sym
        } else {
            git_command(workspace_root)
                .args(["rev-parse", "--short", "HEAD"])
                .output()
                .await
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty())
        }
    };

    let has_head = git_has_head(workspace_root).await;
    let mut working_files: Vec<GitChangedFile> = Vec::new();
    let mut working_diff_buf = Vec::<u8>::new();

    if offset == 0 {
        let diff_target = if has_head { Some("HEAD") } else { None };
        let mut stat_args = vec![
            "diff".to_string(),
            "--no-ext-diff".to_string(),
            "--no-textconv".to_string(),
            "-M".to_string(),
            "-z".to_string(),
            "--raw".to_string(),
            "--numstat".to_string(),
        ];
        let mut patch_args = vec![
            "diff".to_string(),
            "--no-ext-diff".to_string(),
            "--no-textconv".to_string(),
            "-M".to_string(),
        ];
        if let Some(target) = diff_target {
            stat_args.push(target.to_string());
            patch_args.push(target.to_string());
        }

        if let Ok(stat_out) = git_command(workspace_root).args(&stat_args).output().await {
            if stat_out.status.success() {
                let tokens: Vec<&[u8]> = stat_out.stdout.split(|b| *b == 0).collect();
                working_files.extend(parse_raw_and_numstat(&tokens));
            }
        }
        if let Ok(patch_out) = git_command(workspace_root).args(&patch_args).output().await {
            if patch_out.status.success() {
                working_diff_buf.extend_from_slice(&patch_out.stdout);
            }
        }

        if !has_head {
            if let Ok(cached_stat) = git_command(workspace_root)
                .args([
                    "diff",
                    "--cached",
                    "--no-ext-diff",
                    "--no-textconv",
                    "-M",
                    "-z",
                    "--raw",
                    "--numstat",
                ])
                .output()
                .await
            {
                if cached_stat.status.success() {
                    let tokens: Vec<&[u8]> = cached_stat.stdout.split(|b| *b == 0).collect();
                    for f in parse_raw_and_numstat(&tokens) {
                        if !working_files.iter().any(|existing| existing.path == f.path) {
                            working_files.push(f);
                        }
                    }
                }
            }
            if let Ok(cached_patch) = git_command(workspace_root)
                .args(["diff", "--cached", "--no-ext-diff", "--no-textconv", "-M"])
                .output()
                .await
            {
                if cached_patch.status.success() {
                    if !working_diff_buf.is_empty() && !cached_patch.stdout.is_empty() {
                        working_diff_buf.push(b'\n');
                    }
                    working_diff_buf.extend_from_slice(&cached_patch.stdout);
                }
            }
        }

        if let Ok(untracked_out) = git_command(workspace_root)
            .args(["ls-files", "--others", "--exclude-standard", "-z"])
            .output()
            .await
        {
            if untracked_out.status.success() {
                for raw_path in untracked_out
                    .stdout
                    .split(|b| *b == 0)
                    .filter(|s| !s.is_empty())
                    .take(MAX_UNTRACKED_DIFF_FILES)
                {
                    let rel = String::from_utf8_lossy(raw_path).into_owned();
                    if working_files.iter().any(|f| f.path == rel) {
                        continue;
                    }
                    let root = workspace_root.to_path_buf();
                    let rel_clone = rel.clone();
                    let file_res = tokio::task::spawn_blocking(move || {
                        let target = resolve_jailed_path(&root, &rel_clone, true)?;
                        let meta = fs::symlink_metadata(&target)
                            .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
                        if !meta.is_file() || meta.len() as usize > MAX_UNTRACKED_DIFF_BYTES {
                            return Ok((None, true));
                        }
                        let (content, _, _) = read_file_checked(&root, &rel_clone)?;
                        Ok::<_, WorkspaceError>((Some(content), false))
                    })
                    .await;

                    match file_res {
                        Ok(Ok((Some(content), false))) => {
                            let (syn_diff, count) = synthesize_untracked_diff(&rel, &content);
                            working_files.push(GitChangedFile {
                                path: rel,
                                old_path: None,
                                status: "U".to_string(),
                                additions: count,
                                deletions: 0,
                                is_binary: false,
                            });
                            if working_diff_buf.len() < MAX_DIFF_BYTES {
                                if !working_diff_buf.is_empty()
                                    && !working_diff_buf.ends_with(b"\n")
                                {
                                    working_diff_buf.push(b'\n');
                                }
                                working_diff_buf.extend_from_slice(syn_diff.as_bytes());
                            }
                        }
                        _ => {
                            working_files.push(GitChangedFile {
                                path: rel,
                                old_path: None,
                                status: "U".to_string(),
                                additions: 0,
                                deletions: 0,
                                is_binary: true,
                            });
                        }
                    }
                }
            }
        }
    }

    let working_diff = format_diff_output(&working_diff_buf);
    let clamped_limit = limit.clamp(1, 50);
    let mut commits: Vec<GitCommitSummary> = Vec::new();
    let mut has_more_commits = false;

    if has_head {
        let log_out = git_command(workspace_root)
            .args([
                "log",
                "-n",
                &(clamped_limit + 1).to_string(),
                "--skip",
                &offset.to_string(),
                "-m",
                "--first-parent",
                "-z",
                "--date=iso-strict",
                "--raw",
                "--numstat",
                "-M",
                "--format=%x1e%H%x1f%h%x1f%an%x1f%aI%x1f%s%x1f",
            ])
            .output()
            .await?;
        if log_out.status.success() {
            for record in log_out
                .stdout
                .split(|b| *b == 0x1e)
                .filter(|r| !r.is_empty())
            {
                let fields: Vec<&[u8]> = record.splitn(6, |b| *b == 0x1f).collect();
                if fields.len() < 5 {
                    continue;
                }
                let hash = String::from_utf8_lossy(fields[0]).trim().to_string();
                let short_hash = String::from_utf8_lossy(fields[1]).trim().to_string();
                let author = String::from_utf8_lossy(fields[2]).trim().to_string();
                let authored_at = String::from_utf8_lossy(fields[3]).trim().to_string();
                let subject = String::from_utf8_lossy(fields[4]).trim().to_string();
                let files = if fields.len() == 6 {
                    let tokens: Vec<&[u8]> = fields[5].split(|b| *b == 0).collect();
                    parse_raw_and_numstat(&tokens)
                } else {
                    Vec::new()
                };
                let total_additions = files.iter().map(|f| f.additions).sum();
                let total_deletions = files.iter().map(|f| f.deletions).sum();
                commits.push(GitCommitSummary {
                    hash,
                    short_hash,
                    subject,
                    author,
                    authored_at,
                    files,
                    total_additions,
                    total_deletions,
                });
            }
            if commits.len() > clamped_limit as usize {
                commits.truncate(clamped_limit as usize);
                has_more_commits = true;
            }
        }
    }

    Ok(GitHistoryData {
        is_git_repo: true,
        branch,
        working_files,
        working_diff,
        commits,
        has_more_commits,
    })
}

pub async fn git_commit_file_diff(
    workspace_root: &Path,
    commit_hash: &str,
    rel_path: &str,
    old_path: Option<&str>,
) -> std::result::Result<(String, Option<String>, bool), WorkspaceError> {
    validate_git_commit_hash(commit_hash)?;
    validate_git_rel_path(rel_path)?;
    if let Some(op) = old_path {
        validate_git_rel_path(op)?;
    }

    let mut patch_cmd = git_command(workspace_root);
    patch_cmd.args([
        "show",
        "-m",
        "--first-parent",
        "--format=",
        "--patch",
        "--no-ext-diff",
        "--no-textconv",
        "-M",
        commit_hash,
        "--",
        rel_path,
    ]);
    if let Some(op) = old_path {
        if op != rel_path {
            patch_cmd.arg(op);
        }
    }

    let patch_out = patch_cmd
        .output()
        .await
        .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
    if !patch_out.status.success() {
        return Err(WorkspaceError::new(
            ErrorCode::NotFound,
            format!(
                "git show failed: {}",
                String::from_utf8_lossy(&patch_out.stderr).trim()
            ),
        ));
    }
    let diff = format_diff_output(&patch_out.stdout);

    let spec = format!("{commit_hash}:{rel_path}");
    let blob_out = git_command(workspace_root)
        .args(["show", &spec])
        .output()
        .await;
    let (file_content, truncated) = match blob_out {
        Ok(out) if out.status.success() => decode_file_preview(&out.stdout),
        _ => {
            // Deleted file: try parent commit's blob so full-file diff view can render deleted lines.
            let parent_path = old_path.unwrap_or(rel_path);
            let parent_spec = format!("{commit_hash}^:{parent_path}");
            match git_command(workspace_root)
                .args(["show", &parent_spec])
                .output()
                .await
            {
                Ok(pout) if pout.status.success() => decode_file_preview(&pout.stdout),
                _ => (None, false),
            }
        }
    };

    Ok((diff, file_content, truncated))
}

pub async fn git_working_file_diff(
    workspace_root: &Path,
    rel_path: &str,
) -> std::result::Result<(String, Option<String>, bool), WorkspaceError> {
    validate_git_rel_path(rel_path)?;

    let root = workspace_root.to_path_buf();
    let p_clone = rel_path.to_string();
    let disk_content = tokio::task::spawn_blocking(move || read_file_checked(&root, &p_clone))
        .await
        .ok()
        .and_then(|r| r.ok());

    let has_head = git_has_head(workspace_root).await;
    let mut diff_bytes = Vec::<u8>::new();
    if has_head {
        if let Ok(out) = git_command(workspace_root)
            .args([
                "diff",
                "HEAD",
                "--no-ext-diff",
                "--no-textconv",
                "-M",
                "--",
                rel_path,
            ])
            .output()
            .await
        {
            if out.status.success() {
                diff_bytes = out.stdout;
            }
        }
    } else {
        if let Ok(out) = git_command(workspace_root)
            .args([
                "diff",
                "--cached",
                "--no-ext-diff",
                "--no-textconv",
                "-M",
                "--",
                rel_path,
            ])
            .output()
            .await
        {
            if out.status.success() {
                diff_bytes.extend_from_slice(&out.stdout);
            }
        }
        if let Ok(out) = git_command(workspace_root)
            .args([
                "diff",
                "--no-ext-diff",
                "--no-textconv",
                "-M",
                "--",
                rel_path,
            ])
            .output()
            .await
        {
            if out.status.success() {
                if !diff_bytes.is_empty() && !out.stdout.is_empty() {
                    diff_bytes.push(b'\n');
                }
                diff_bytes.extend_from_slice(&out.stdout);
            }
        }
    }

    let mut diff = format_diff_output(&diff_bytes);
    if diff.trim().is_empty() {
        if let Some((content, _, _)) = &disk_content {
            let is_untracked = git_command(workspace_root)
                .args(["ls-files", "--others", "--exclude-standard", "--", rel_path])
                .output()
                .await
                .map(|o| o.status.success() && !o.stdout.is_empty())
                .unwrap_or(false);
            if is_untracked {
                diff = synthesize_untracked_diff(rel_path, content).0;
            }
        }
    }

    let (file_content, truncated) = match disk_content {
        Some((content, _, trunc)) => (Some(content), trunc),
        None if has_head => {
            let spec = format!("HEAD:{rel_path}");
            match git_command(workspace_root)
                .args(["show", &spec])
                .output()
                .await
            {
                Ok(out) if out.status.success() => decode_file_preview(&out.stdout),
                _ => (None, false),
            }
        }
        None => (None, false),
    };

    Ok((diff, file_content, truncated))
}

fn open_regular_readonly(path: &Path) -> std::io::Result<fs::File> {
    let mut opts = fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW);
    }
    opts.open(path)
}

fn stream_sha256(file: &mut fs::File) -> std::io::Result<String> {
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(format!("{:x}", hasher.finalize()))
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    format!("{:x}", hasher.finalize())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_path_traversal_and_hash_mismatch() {
        let dir = tempfile::tempdir().unwrap();
        let file_path = dir.path().join("hello.txt");
        fs::write(&file_path, "v1").unwrap();

        assert!(matches!(
            resolve_jailed_path(dir.path(), "../etc/passwd", false),
            Err(WorkspaceError {
                code: ErrorCode::PathForbidden,
                ..
            })
        ));

        let (_, sha, _) = read_file_checked(dir.path(), "hello.txt").unwrap();
        let err = write_file_optimistic(dir.path(), "hello.txt", "v2", "wrong-sha", false, false)
            .unwrap_err();
        assert_eq!(err.code, ErrorCode::HashMismatch);

        let dirty_err =
            write_file_optimistic(dir.path(), "hello.txt", "v2", &sha, true, false).unwrap_err();
        assert_eq!(dirty_err.code, ErrorCode::DirtyBufferConflict);

        let new_sha =
            write_file_optimistic(dir.path(), "hello.txt", "v2", &sha, false, false).unwrap();
        assert_ne!(new_sha, sha);
    }

    #[test]
    fn reads_binary_file_chunks_and_mime_types() {
        let dir = tempfile::tempdir().unwrap();
        let bytes: Vec<u8> = (0..5000u32).map(|i| (i % 251) as u8).collect();
        fs::write(dir.path().join("clip.mp4"), &bytes).unwrap();

        let first = read_file_bytes_checked(dir.path(), "clip.mp4", 0, Some(2048)).unwrap();
        assert_eq!(first.total_bytes, 5000);
        assert_eq!(first.offset, 0);
        assert_eq!(first.mime_type, "video/mp4");
        assert!(!first.eof);

        let second = read_file_bytes_checked(dir.path(), "clip.mp4", 2048, Some(2048)).unwrap();
        assert!(!second.eof);

        let third = read_file_bytes_checked(dir.path(), "clip.mp4", 4096, Some(2048)).unwrap();
        assert!(third.eof);

        let mut reassembled = Vec::new();
        for chunk in [&first, &second, &third] {
            reassembled.extend_from_slice(&BASE64_STANDARD.decode(&chunk.data_b64).unwrap());
        }
        assert_eq!(reassembled, bytes);
    }

    #[cfg(unix)]
    #[test]
    fn blocks_dangling_symlink_write_escape() {
        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let outside_target = outside.path().join("pwned.txt");

        let link_path = dir.path().join("dangling");
        std::os::unix::fs::symlink(&outside_target, &link_path).unwrap();

        let err =
            write_file_optimistic(dir.path(), "dangling", "evil", "", false, false).unwrap_err();
        assert_eq!(err.code, ErrorCode::PathForbidden);
        assert!(!outside_target.exists());
    }

    #[tokio::test]
    async fn git_history_and_file_diffs_cover_commits_renames_and_working_tree() {
        let dir = tempfile::tempdir().unwrap();
        let non_git = git_history(dir.path(), 10, 0).await.unwrap();
        assert!(!non_git.is_git_repo);

        let run_git = |args: &[&str]| {
            let out = std::process::Command::new("git")
                .arg("-C")
                .arg(dir.path())
                .args(args)
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };

        run_git(&["init"]);
        run_git(&["config", "user.name", "Hippo Tester"]);
        run_git(&["config", "user.email", "hippo@example.com"]);

        fs::write(
            dir.path().join("alpha.rs"),
            "fn one() {}\nfn two() {}\nfn three() {}\nfn four() {}\nfn main() {\n    println!(\"v1\");\n}\n",
        )
        .unwrap();
        run_git(&["add", "."]);
        run_git(&["commit", "-m", "initial commit"]);
        let c1 = run_git(&["rev-parse", "HEAD"]);

        fs::rename(dir.path().join("alpha.rs"), dir.path().join("beta.rs")).unwrap();
        fs::write(
            dir.path().join("beta.rs"),
            "fn one() {}\nfn two() {}\nfn three() {}\nfn four() {}\nfn main() {\n    println!(\"v2\");\n    println!(\"extra\");\n}\n",
        )
        .unwrap();
        run_git(&["add", "."]);
        run_git(&["commit", "-m", "rename alpha to beta"]);
        let c2 = run_git(&["rev-parse", "HEAD"]);

        // Working tree edits: modify tracked file + add untracked file.
        fs::write(
            dir.path().join("beta.rs"),
            "fn main() {\n    println!(\"v3\");\n    println!(\"extra\");\n}\n",
        )
        .unwrap();
        fs::write(dir.path().join("notes.md"), "# Notes\nHello\n").unwrap();

        let hist = git_history(dir.path(), 10, 0).await.unwrap();
        assert!(hist.is_git_repo);
        assert_eq!(hist.commits.len(), 2);
        assert_eq!(hist.commits[0].hash, c2);
        assert_eq!(hist.commits[0].subject, "rename alpha to beta");
        assert_eq!(hist.commits[0].files[0].status, "R");
        assert_eq!(hist.commits[0].files[0].path, "beta.rs");
        assert_eq!(
            hist.commits[0].files[0].old_path.as_deref(),
            Some("alpha.rs")
        );
        assert_eq!(hist.commits[1].hash, c1);

        assert!(hist
            .working_files
            .iter()
            .any(|f| f.path == "beta.rs" && f.status == "M"));
        assert!(hist
            .working_files
            .iter()
            .any(|f| f.path == "notes.md" && f.status == "U"));
        assert!(hist
            .working_diff
            .contains("diff --git a/notes.md b/notes.md"));

        let (c2_diff, c2_content, trunc) =
            git_commit_file_diff(dir.path(), &c2, "beta.rs", Some("alpha.rs"))
                .await
                .unwrap();
        assert!(!trunc);
        assert!(c2_diff.contains("rename to beta.rs"));
        assert!(c2_content.unwrap().contains("println!(\"v2\")"));

        let (w_diff, w_content, _) = git_working_file_diff(dir.path(), "notes.md").await.unwrap();
        assert!(w_diff.contains("+# Notes"));
        assert_eq!(w_content.as_deref(), Some("# Notes\nHello\n"));

        assert!(
            git_commit_file_diff(dir.path(), "--exec=evil", "beta.rs", None)
                .await
                .is_err()
        );
        assert!(git_commit_file_diff(dir.path(), &c2, "../etc/passwd", None)
            .await
            .is_err());
        assert!(git_working_file_diff(dir.path(), ".git/config")
            .await
            .is_err());
    }

    #[test]
    fn reads_16mb_default_and_honors_increased_max_bytes() {
        assert_eq!(DEFAULT_FILE_READ_LIMIT_BYTES, 16 * 1024 * 1024);

        let dir = tempfile::tempdir().unwrap();
        // Create a 2 MB file — previously truncated at 512 KB, now read in full by default.
        let two_mb = "a".repeat(2 * 1024 * 1024);
        fs::write(dir.path().join("medium.txt"), &two_mb).unwrap();

        let (content, _sha, truncated) =
            read_file_checked_with_limit(dir.path(), "medium.txt", None).unwrap();
        assert!(!truncated);
        assert_eq!(content.len(), 2 * 1024 * 1024);

        // Enforce custom smaller limit, then succeed once raised.
        let err =
            read_file_checked_with_limit(dir.path(), "medium.txt", Some(1024 * 1024)).unwrap_err();
        assert_eq!(err.code, ErrorCode::InvalidRequest);
        assert!(err.message.contains("Settings"));

        // Verify >16 MB reads fail at default 16 MB limit and succeed at 32 MB limit.
        let seventeen_mb = "b".repeat(17 * 1024 * 1024);
        fs::write(dir.path().join("large.txt"), &seventeen_mb).unwrap();
        let default_err = read_file_checked_with_limit(dir.path(), "large.txt", None).unwrap_err();
        assert_eq!(default_err.code, ErrorCode::InvalidRequest);

        let (large_content, _, large_trunc) =
            read_file_checked_with_limit(dir.path(), "large.txt", Some(32 * 1024 * 1024)).unwrap();
        assert!(!large_trunc);
        assert_eq!(large_content.len(), 17 * 1024 * 1024);
    }
}
