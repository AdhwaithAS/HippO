use anyhow::{anyhow, Result};
use hippo_proto::{ErrorCode, TreeEntry};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{Read, Write},
    path::{Component, Path, PathBuf},
};
use uuid::Uuid;

const MAX_READ_BYTES: usize = 512 * 1024;
const MAX_HASH_BYTES: u64 = 16 * 1024 * 1024;
const MAX_WRITE_BYTES: usize = 2 * 1024 * 1024;
const MAX_DIFF_BYTES: usize = 1024 * 1024;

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

pub fn read_file_checked(
    workspace_root: &Path,
    rel_path: &str,
) -> std::result::Result<(String, String, bool), WorkspaceError> {
    let target = resolve_jailed_path(workspace_root, rel_path, true)?;
    let meta = fs::symlink_metadata(&target)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
    if !meta.is_file() {
        return Err(WorkspaceError::new(
            ErrorCode::InvalidRequest,
            "target is not a regular file",
        ));
    }
    if meta.len() > MAX_HASH_BYTES {
        return Err(WorkspaceError::new(
            ErrorCode::InvalidRequest,
            format!(
                "file exceeds {} MB mobile read limit",
                MAX_HASH_BYTES / (1024 * 1024)
            ),
        ));
    }

    let mut file = open_regular_readonly(&target)
        .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
    let mut hasher = Sha256::new();
    let mut preview = Vec::with_capacity((meta.len() as usize).min(MAX_READ_BYTES));
    let mut buf = [0u8; 64 * 1024];
    let mut total_read = 0usize;
    let mut truncated = false;

    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
        if n == 0 {
            break;
        }
        total_read += n;
        if total_read as u64 > MAX_HASH_BYTES {
            return Err(WorkspaceError::new(
                ErrorCode::InvalidRequest,
                "file exceeds maximum read limit",
            ));
        }
        hasher.update(&buf[..n]);
        if preview.len() < MAX_READ_BYTES {
            let take = (MAX_READ_BYTES - preview.len()).min(n);
            preview.extend_from_slice(&buf[..take]);
            if take < n {
                truncated = true;
            }
        } else {
            truncated = true;
        }
    }

    let sha = format!("{:x}", hasher.finalize());

    // Trim back to a valid UTF-8 codepoint boundary when truncated mid-character.
    if truncated {
        while !preview.is_empty()
            && std::str::from_utf8(&preview).is_err()
            && preview.len() > MAX_READ_BYTES.saturating_sub(4)
        {
            preview.pop();
        }
    }

    let content = String::from_utf8(preview).map_err(|_| {
        WorkspaceError::new(ErrorCode::InvalidRequest, "file is not valid UTF-8 text")
    })?;
    Ok((content, sha, truncated))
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

pub async fn git_diff(workspace_root: &Path) -> Result<String> {
    let out = tokio::process::Command::new("git")
        .arg("-C")
        .arg(workspace_root)
        .args(["-c", "diff.external=", "diff", "--no-ext-diff"])
        .output()
        .await?;
    if !out.status.success() {
        return Err(anyhow!(
            "git diff failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    if out.stdout.len() > MAX_DIFF_BYTES {
        let mut end = MAX_DIFF_BYTES;
        while end > 0 && std::str::from_utf8(&out.stdout[..end]).is_err() {
            end -= 1;
        }
        let mut s = String::from_utf8_lossy(&out.stdout[..end]).into_owned();
        s.push_str("\n\n... [diff truncated at 1 MB] ...");
        return Ok(s);
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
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
}
