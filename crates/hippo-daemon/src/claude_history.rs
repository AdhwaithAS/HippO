use chrono::{DateTime, Utc};
use directories::BaseDirs;
use hippo_proto::{ConversationTurn, JobStatus};
use serde_json::Value;
use std::{
    collections::HashSet,
    fs::File,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    time::SystemTime,
};
use uuid::Uuid;

pub const CLAUDE_SYS_CONV_PREFIX: &str = "claude-sys:";

#[derive(Debug, Clone)]
pub struct ClaudeSessionSummary {
    pub session_id: String,
    pub title: String,
    pub updated_at: DateTime<Utc>,
    pub message_count: u64,
}

pub fn default_claude_projects_dir() -> Option<PathBuf> {
    if let Ok(cfg) = std::env::var("CLAUDE_CONFIG_DIR") {
        let trimmed = cfg.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed).join("projects"));
        }
    }
    let base = BaseDirs::new()?;
    Some(base.home_dir().join(".claude").join("projects"))
}

pub fn list_workspace_claude_sessions(
    workspace_root: &Path,
    known_external_ids: &HashSet<String>,
) -> Vec<ClaudeSessionSummary> {
    let Some(projects_dir) = default_claude_projects_dir() else {
        return Vec::new();
    };
    list_workspace_claude_sessions_at(&projects_dir, workspace_root, known_external_ids)
}

pub fn find_workspace_claude_session(
    workspace_root: &Path,
    session_id: &str,
) -> Option<ClaudeSessionSummary> {
    let projects_dir = default_claude_projects_dir()?;
    find_workspace_claude_session_at(&projects_dir, workspace_root, session_id)
}

pub fn load_claude_session_turns(
    workspace_root: &Path,
    session_id: &str,
) -> Option<Vec<ConversationTurn>> {
    let projects_dir = default_claude_projects_dir()?;
    load_claude_session_turns_at(&projects_dir, workspace_root, session_id)
}

pub fn list_workspace_claude_sessions_at(
    projects_dir: &Path,
    workspace_root: &Path,
    known_external_ids: &HashSet<String>,
) -> Vec<ClaudeSessionSummary> {
    if !projects_dir.is_dir() {
        return Vec::new();
    }
    let target_canon = std::fs::canonicalize(workspace_root).ok();
    let mut candidates = collect_jsonl_candidates(projects_dir);
    // Scan newest files first so large histories stay fast.
    candidates.sort_by_key(|a| std::cmp::Reverse(a.0));

    let mut seen_ids = HashSet::new();
    let mut out = Vec::new();
    for (mtime, path) in candidates.into_iter().take(400) {
        let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        if stem.starts_with("agent-")
            || known_external_ids.contains(stem)
            || !seen_ids.insert(stem.to_string())
        {
            continue;
        }
        let Some(parsed) =
            parse_claude_jsonl(&path, mtime, workspace_root, target_canon.as_deref(), false)
        else {
            continue;
        };
        if parsed.summary.message_count == 0 {
            continue;
        }
        out.push(parsed.summary);
        if out.len() >= 60 {
            break;
        }
    }
    out.sort_by_key(|s| std::cmp::Reverse(s.updated_at));
    out
}

pub fn find_workspace_claude_session_at(
    projects_dir: &Path,
    workspace_root: &Path,
    session_id: &str,
) -> Option<ClaudeSessionSummary> {
    let path = find_session_jsonl_path(projects_dir, session_id)?;
    let mtime = std::fs::metadata(&path).and_then(|m| m.modified()).ok();
    let target_canon = std::fs::canonicalize(workspace_root).ok();
    let parsed = parse_claude_jsonl(&path, mtime, workspace_root, target_canon.as_deref(), false)?;
    (parsed.summary.message_count > 0).then_some(parsed.summary)
}

pub fn load_claude_session_turns_at(
    projects_dir: &Path,
    workspace_root: &Path,
    session_id: &str,
) -> Option<Vec<ConversationTurn>> {
    let path = find_session_jsonl_path(projects_dir, session_id)?;
    let mtime = std::fs::metadata(&path).and_then(|m| m.modified()).ok();
    let target_canon = std::fs::canonicalize(workspace_root).ok();
    let parsed = parse_claude_jsonl(&path, mtime, workspace_root, target_canon.as_deref(), true)?;
    (!parsed.turns.is_empty()).then_some(parsed.turns)
}

fn collect_jsonl_candidates(projects_dir: &Path) -> Vec<(Option<SystemTime>, PathBuf)> {
    let mut files = Vec::new();
    let Ok(project_entries) = std::fs::read_dir(projects_dir) else {
        return files;
    };
    for proj in project_entries.flatten() {
        let proj_path = proj.path();
        if !proj_path.is_dir() {
            continue;
        }
        let Ok(entries) = std::fs::read_dir(&proj_path) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) == Some("jsonl") && path.is_file() {
                let mtime = entry.metadata().and_then(|m| m.modified()).ok();
                files.push((mtime, path));
            }
        }
    }
    files
}

fn find_session_jsonl_path(projects_dir: &Path, session_id: &str) -> Option<PathBuf> {
    if session_id.contains(['/', '\\']) || session_id.contains("..") {
        return None;
    }
    let target_name = format!("{session_id}.jsonl");
    let project_entries = std::fs::read_dir(projects_dir).ok()?;
    for proj in project_entries.flatten() {
        let candidate = proj.path().join(&target_name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

struct ParsedClaudeSession {
    summary: ClaudeSessionSummary,
    turns: Vec<ConversationTurn>,
}

fn parse_claude_jsonl(
    path: &Path,
    mtime: Option<SystemTime>,
    workspace_root: &Path,
    target_canon: Option<&Path>,
    collect_turns: bool,
) -> Option<ParsedClaudeSession> {
    let file = File::open(path).ok()?;
    let reader = BufReader::new(file);
    let session_id = path.file_stem()?.to_str()?.to_string();

    let mut matched_cwd = false;
    let mut custom_title: Option<String> = None;
    let mut first_prompt: Option<String> = None;
    let mut last_ts: Option<DateTime<Utc>> = None;
    let mut message_count: u64 = 0;
    let mut turns: Vec<ConversationTurn> = Vec::new();

    for line in reader.lines() {
        let Ok(line) = line else {
            continue;
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };

        if let Some(cwd) = val.get("cwd").and_then(|v| v.as_str()) {
            if !crate::opencode_history::dir_matches(cwd, workspace_root, target_canon) {
                return None;
            }
            matched_cwd = true;
        }

        if let Some(ts) = val
            .get("timestamp")
            .and_then(|v| v.as_str())
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|dt| dt.with_timezone(&Utc))
        {
            last_ts = Some(match last_ts {
                Some(prev) => prev.max(ts),
                None => ts,
            });
        }

        let record_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
        match record_type {
            "custom-title" => {
                if let Some(t) = val
                    .get("customTitle")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    custom_title = Some(t.to_string());
                }
            }
            "summary" => {
                if custom_title.is_none() {
                    if let Some(t) = val
                        .get("summary")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        custom_title = Some(t.to_string());
                    }
                }
            }
            "user" => {
                if val.get("isSidechain").and_then(|v| v.as_bool()) == Some(true)
                    || val.get("isMeta").and_then(|v| v.as_bool()) == Some(true)
                {
                    continue;
                }
                let Some(prompt) = extract_user_prompt(&val) else {
                    continue;
                };
                message_count += 1;
                if first_prompt.is_none() {
                    first_prompt = Some(prompt.clone());
                }
                if collect_turns {
                    let ts = val
                        .get("timestamp")
                        .and_then(|v| v.as_str())
                        .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                        .map(|dt| dt.with_timezone(&Utc));
                    turns.push(ConversationTurn {
                        job_id: Uuid::new_v4(),
                        adapter: "claude".to_string(),
                        prompt,
                        output: String::new(),
                        tools: Vec::new(),
                        status: JobStatus::Completed,
                        started_at: ts,
                        completed_at: ts,
                    });
                }
            }
            "assistant" => {
                if !collect_turns || val.get("isSidechain").and_then(|v| v.as_bool()) == Some(true)
                {
                    continue;
                }
                if let Some(last) = turns.last_mut() {
                    append_assistant_content(&val, last);
                    if let Some(ts) = val
                        .get("timestamp")
                        .and_then(|v| v.as_str())
                        .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                        .map(|dt| dt.with_timezone(&Utc))
                    {
                        last.completed_at = Some(ts);
                    }
                }
            }
            _ => {}
        }
    }

    if !matched_cwd || message_count == 0 {
        return None;
    }

    let updated_at = last_ts
        .or_else(|| mtime.map(DateTime::<Utc>::from))
        .unwrap_or_else(Utc::now);
    let title = format_title(custom_title.as_deref(), first_prompt.as_deref());

    Some(ParsedClaudeSession {
        summary: ClaudeSessionSummary {
            session_id,
            title,
            updated_at,
            message_count,
        },
        turns,
    })
}

fn extract_user_prompt(val: &Value) -> Option<String> {
    let content = val.get("message")?.get("content")?;
    let raw = match content {
        Value::String(s) => s.trim().to_string(),
        Value::Array(items) => {
            let mut parts = Vec::new();
            for item in items {
                if item.get("type").and_then(|v| v.as_str()) == Some("text") {
                    if let Some(txt) = item.get("text").and_then(|v| v.as_str()) {
                        let t = txt.trim();
                        if !t.is_empty() {
                            parts.push(t);
                        }
                    }
                }
            }
            parts.join("\n")
        }
        _ => return None,
    };
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.starts_with("<local-command-")
        || trimmed.starts_with("<command-name>")
        || trimmed.starts_with("<task-notification>")
    {
        return None;
    }
    Some(trimmed.to_string())
}

fn append_assistant_content(val: &Value, turn: &mut ConversationTurn) {
    let Some(items) = val
        .get("message")
        .and_then(|m| m.get("content"))
        .and_then(|c| c.as_array())
    else {
        return;
    };
    for item in items {
        match item.get("type").and_then(|v| v.as_str()) {
            Some("text") => {
                if let Some(txt) = item.get("text").and_then(|v| v.as_str()) {
                    let t = txt.trim();
                    if !t.is_empty() {
                        if !turn.output.is_empty() && !turn.output.ends_with('\n') {
                            turn.output.push('\n');
                        }
                        turn.output.push_str(t);
                    }
                }
            }
            Some("tool_use") => {
                if let Some(name) = item.get("name").and_then(|v| v.as_str()) {
                    let n = name.trim();
                    if !n.is_empty() {
                        turn.tools.push(n.to_string());
                    }
                }
            }
            _ => {}
        }
    }
}

fn format_title(custom_title: Option<&str>, first_prompt: Option<&str>) -> String {
    let raw = custom_title
        .or(first_prompt)
        .unwrap_or("Claude Code Session")
        .trim();
    if raw.is_empty() {
        return "Claude Code Session".to_string();
    }
    let first_line = raw.lines().next().unwrap_or(raw).trim();
    let mut chars = first_line.chars();
    let truncated: String = chars.by_ref().take(60).collect();
    if chars.next().is_some() {
        format!("{truncated}...")
    } else {
        truncated
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use tempfile::tempdir;

    #[test]
    fn imports_workspace_claude_sessions_and_loads_turns() {
        let tmp = tempdir().unwrap();
        let ws = tmp.path().join("my-repo");
        let other_ws = tmp.path().join("other-repo");
        std::fs::create_dir_all(&ws).unwrap();
        std::fs::create_dir_all(&other_ws).unwrap();

        let projects_dir = tmp.path().join("claude-projects");
        let proj_a = projects_dir.join("proj-a");
        let proj_b = projects_dir.join("proj-b");
        std::fs::create_dir_all(&proj_a).unwrap();
        std::fs::create_dir_all(&proj_b).unwrap();

        let ws_str = ws.to_string_lossy().to_string();
        let other_str = other_ws.to_string_lossy().to_string();

        let mut f1 = File::create(proj_a.join("sess-1.jsonl")).unwrap();
        writeln!(
            f1,
            "{}",
            serde_json::json!({
                "type": "user",
                "cwd": ws_str,
                "sessionId": "sess-1",
                "timestamp": "2026-12-06T10:00:00Z",
                "message": {"role": "user", "content": "Fix the Windows service"}
            })
        )
        .unwrap();
        writeln!(
            f1,
            "{}",
            serde_json::json!({
                "type": "assistant",
                "cwd": ws_str,
                "sessionId": "sess-1",
                "timestamp": "2026-12-06T10:00:05Z",
                "message": {
                    "role": "assistant",
                    "content": [
                        {"type": "tool_use", "name": "Edit", "id": "t1", "input": {}},
                        {"type": "text", "text": "Updated service.rs to use wscript."}
                    ]
                }
            })
        )
        .unwrap();
        // Tool result user message should NOT count as a second prompt.
        writeln!(
            f1,
            "{}",
            serde_json::json!({
                "type": "user",
                "cwd": ws_str,
                "sessionId": "sess-1",
                "timestamp": "2026-12-06T10:00:06Z",
                "message": {
                    "role": "user",
                    "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]
                }
            })
        )
        .unwrap();
        writeln!(
            f1,
            "{}",
            serde_json::json!({
                "type": "custom-title",
                "sessionId": "sess-1",
                "customTitle": "Windows Service Fix"
            })
        )
        .unwrap();

        let mut f2 = File::create(proj_b.join("sess-other.jsonl")).unwrap();
        writeln!(
            f2,
            "{}",
            serde_json::json!({
                "type": "user",
                "cwd": other_str,
                "sessionId": "sess-other",
                "timestamp": "2026-12-06T10:05:00Z",
                "message": {"role": "user", "content": "Other repo task"}
            })
        )
        .unwrap();

        let known = HashSet::new();
        let list = list_workspace_claude_sessions_at(&projects_dir, &ws, &known);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].session_id, "sess-1");
        assert_eq!(list[0].title, "Windows Service Fix");
        assert_eq!(list[0].message_count, 1);

        let turns = load_claude_session_turns_at(&projects_dir, &ws, "sess-1").unwrap();
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0].adapter, "claude");
        assert_eq!(turns[0].prompt, "Fix the Windows service");
        assert_eq!(turns[0].output, "Updated service.rs to use wscript.");
        assert_eq!(turns[0].tools, vec!["Edit".to_string()]);
    }
}
