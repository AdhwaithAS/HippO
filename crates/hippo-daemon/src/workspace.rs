use anyhow::{anyhow, Result};
use hippo_proto::{ErrorCode, TreeEntry};
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Component, Path, PathBuf},
    process::Command,
};

const MAX_READ_BYTES: usize = 512 * 1024;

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

/// Resolve `rel_path` strictly inside `workspace_root`, rejecting `..` and symlink escapes.
pub fn resolve_jailed_path(
    workspace_root: &Path,
    rel_path: &str,
    must_exist: bool,
) -> std::result::Result<PathBuf, WorkspaceError> {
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

    let joined = root_canon.join(rel);
    if must_exist || joined.exists() {
        let target_canon = fs::canonicalize(&joined)
            .map_err(|e| WorkspaceError::new(ErrorCode::NotFound, format!("not found: {e}")))?;
        if !target_canon.starts_with(&root_canon) {
            return Err(WorkspaceError::new(
                ErrorCode::PathForbidden,
                "symlink escapes workspace jail",
            ));
        }
        return Ok(target_canon);
    }

    // For creating a new file, verify its nearest existing ancestor is inside root_canon.
    let mut ancestor = joined.parent();
    while let Some(dir) = ancestor {
        if dir.exists() {
            let dir_canon = fs::canonicalize(dir).map_err(|e| {
                WorkspaceError::new(ErrorCode::NotFound, format!("parent error: {e}"))
            })?;
            if !dir_canon.starts_with(&root_canon) {
                return Err(WorkspaceError::new(
                    ErrorCode::PathForbidden,
                    "parent symlink escapes workspace jail",
                ));
            }
            break;
        }
        ancestor = dir.parent();
    }
    Ok(joined)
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
        let meta = match item.metadata() {
            Ok(m) => m,
            Err(_) => continue,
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
    let bytes =
        fs::read(&target).map_err(|e| WorkspaceError::new(ErrorCode::NotFound, e.to_string()))?;
    let sha = sha256_hex(&bytes);
    let truncated = bytes.len() > MAX_READ_BYTES;
    let slice = if truncated {
        &bytes[..MAX_READ_BYTES]
    } else {
        &bytes[..]
    };
    let content = String::from_utf8(slice.to_vec()).map_err(|_| {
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
    if dirty_in_ide && !force_dirty {
        return Err(WorkspaceError::new(
            ErrorCode::DirtyBufferConflict,
            "file has unsaved edits in the open IDE; save in IDE or pass force_dirty",
        ));
    }

    let target = resolve_jailed_path(workspace_root, rel_path, false)?;
    if target.exists() {
        let current = fs::read(&target)
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
        let current_sha = sha256_hex(&current);
        if current_sha != base_sha256 {
            return Err(WorkspaceError::new(
                ErrorCode::HashMismatch,
                format!("file modified on disk (expected {base_sha256}, found {current_sha})"),
            ));
        }
    } else if !base_sha256.is_empty() {
        return Err(WorkspaceError::new(
            ErrorCode::HashMismatch,
            "target file does not exist but non-empty base_sha256 was provided",
        ));
    }

    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;
    }
    fs::write(&target, content.as_bytes())
        .map_err(|e| WorkspaceError::new(ErrorCode::Internal, e.to_string()))?;

    Ok(sha256_hex(content.as_bytes()))
}

pub fn git_diff(workspace_root: &Path) -> Result<String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(workspace_root)
        .arg("diff")
        .output()?;
    if !out.status.success() {
        return Err(anyhow!(
            "git diff failed: {}",
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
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
}
