use chrono::{DateTime, Utc};
use directories::BaseDirs;
use hippo_proto::{ConversationTurn, JobStatus};
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
};
use uuid::Uuid;

pub const OPENCODE_SYS_CONV_PREFIX: &str = "opencode-sys:";

#[derive(Debug, Clone)]
pub struct OpenCodeSessionSummary {
    pub session_id: String,
    pub title: String,
    pub updated_at: DateTime<Utc>,
    pub message_count: u64,
    pub active_status: Option<String>,
}

pub fn default_opencode_db_path() -> Option<PathBuf> {
    let base = BaseDirs::new()?;
    let default_path = base
        .home_dir()
        .join(".local")
        .join("share")
        .join("opencode")
        .join("opencode.db");
    if default_path.exists() {
        return Some(default_path);
    }
    if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
        if !xdg.trim().is_empty() {
            let alt = PathBuf::from(xdg).join("opencode").join("opencode.db");
            if alt.exists() {
                return Some(alt);
            }
        }
    }
    Some(default_path)
}

pub fn list_workspace_opencode_sessions(
    workspace_root: &Path,
    known_external_ids: &HashSet<String>,
) -> Vec<OpenCodeSessionSummary> {
    let Some(db_path) = default_opencode_db_path() else {
        return Vec::new();
    };
    list_workspace_opencode_sessions_at(&db_path, workspace_root, known_external_ids)
}

pub fn find_workspace_opencode_session(
    workspace_root: &Path,
    session_id: &str,
) -> Option<OpenCodeSessionSummary> {
    let db_path = default_opencode_db_path()?;
    find_workspace_opencode_session_at(&db_path, workspace_root, session_id)
}

pub fn load_opencode_session_turns(
    workspace_root: &Path,
    session_id: &str,
) -> Option<Vec<ConversationTurn>> {
    let db_path = default_opencode_db_path()?;
    load_opencode_session_turns_at(&db_path, workspace_root, session_id)
}

pub fn running_opencode_session_ids() -> HashSet<String> {
    let Some(db_path) = default_opencode_db_path() else {
        return HashSet::new();
    };
    running_opencode_session_ids_at(&db_path)
}

pub fn running_opencode_session_ids_at(db_path: &Path) -> HashSet<String> {
    let Some(conn) = open_readonly_db(db_path) else {
        return HashSet::new();
    };
    let Ok(mut stmt) = conn.prepare(
        "SELECT id
         FROM session_v2
         WHERE COALESCE(time_busy, 0) > COALESCE(time_idle, 0)
         ORDER BY time_busy DESC
         LIMIT 60",
    ) else {
        return HashSet::new();
    };
    let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(0)) else {
        return HashSet::new();
    };
    rows.flatten().collect()
}

pub fn list_workspace_opencode_sessions_at(
    db_path: &Path,
    workspace_root: &Path,
    known_external_ids: &HashSet<String>,
) -> Vec<OpenCodeSessionSummary> {
    let Some(conn) = open_readonly_db(db_path) else {
        return Vec::new();
    };
    let target_canon = std::fs::canonicalize(workspace_root).ok();
    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut out = Vec::new();

    for table in ["session_v2", "session"] {
        let sql = if table == "session_v2" {
            "SELECT id, COALESCE(title, ''), directory, time_updated, time_archived,
                    COALESCE(time_busy, 0), COALESCE(time_idle, 0)
             FROM session_v2
             ORDER BY time_updated DESC
             LIMIT 120"
        } else {
            "SELECT id, COALESCE(title, ''), directory, time_updated, time_archived, 0, 0
             FROM session
             ORDER BY time_updated DESC
             LIMIT 120"
        };
        let Ok(mut stmt) = conn.prepare(sql) else {
            continue;
        };
        let Ok(rows) = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, Option<i64>>(4)?,
                r.get::<_, i64>(5).unwrap_or(0),
                r.get::<_, i64>(6).unwrap_or(0),
            ))
        }) else {
            continue;
        };

        for row in rows.flatten() {
            let (id, raw_title, directory, updated_ms, archived, time_busy, time_idle) = row;
            if archived.unwrap_or(0) != 0
                || known_external_ids.contains(&id)
                || !seen_ids.insert(id.clone())
            {
                continue;
            }
            if !dir_matches(&directory, workspace_root, target_canon.as_deref()) {
                continue;
            }
            let msg_count = count_session_user_turns(&conn, &id);
            if msg_count == 0 {
                continue;
            }
            let title = raw_title.trim();
            let active_status = (time_busy > time_idle).then(|| "running".to_string());
            out.push(OpenCodeSessionSummary {
                session_id: id,
                title: if title.is_empty() {
                    "OpenCode session".to_string()
                } else {
                    title.chars().take(120).collect()
                },
                updated_at: DateTime::from_timestamp_millis(updated_ms).unwrap_or_else(Utc::now),
                message_count: msg_count,
                active_status,
            });
            if out.len() >= 30 {
                return out;
            }
        }
    }
    out
}

pub fn find_workspace_opencode_session_at(
    db_path: &Path,
    workspace_root: &Path,
    session_id: &str,
) -> Option<OpenCodeSessionSummary> {
    let conn = open_readonly_db(db_path)?;
    let target_canon = std::fs::canonicalize(workspace_root).ok();

    for table in ["session_v2", "session"] {
        let sql = if table == "session_v2" {
            "SELECT COALESCE(title, ''), directory, time_updated,
                    COALESCE(time_busy, 0), COALESCE(time_idle, 0)
             FROM session_v2
             WHERE id = ?1"
        } else {
            "SELECT COALESCE(title, ''), directory, time_updated, 0, 0
             FROM session
             WHERE id = ?1"
        };
        let Ok(mut stmt) = conn.prepare(sql) else {
            continue;
        };
        if let Ok((raw_title, directory, updated_ms, time_busy, time_idle)) =
            stmt.query_row([session_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3).unwrap_or(0),
                    r.get::<_, i64>(4).unwrap_or(0),
                ))
            })
        {
            if !dir_matches(&directory, workspace_root, target_canon.as_deref()) {
                return None;
            }
            let msg_count = count_session_user_turns(&conn, session_id).max(1);
            let title = raw_title.trim();
            let active_status = (time_busy > time_idle).then(|| "running".to_string());
            return Some(OpenCodeSessionSummary {
                session_id: session_id.to_string(),
                title: if title.is_empty() {
                    "OpenCode session".to_string()
                } else {
                    title.chars().take(120).collect()
                },
                updated_at: DateTime::from_timestamp_millis(updated_ms).unwrap_or_else(Utc::now),
                message_count: msg_count,
                active_status,
            });
        }
    }
    None
}

pub fn load_opencode_session_turns_at(
    db_path: &Path,
    workspace_root: &Path,
    session_id: &str,
) -> Option<Vec<ConversationTurn>> {
    let _summary = find_workspace_opencode_session_at(db_path, workspace_root, session_id)?;
    let conn = open_readonly_db(db_path)?;

    let v2_turns = load_v2_turns(&conn, session_id);
    if !v2_turns.is_empty() {
        return Some(v2_turns);
    }
    Some(load_v1_turns(&conn, session_id))
}

fn load_v2_turns(conn: &Connection, session_id: &str) -> Vec<ConversationTurn> {
    let mut parts_by_msg: HashMap<String, (Vec<String>, Vec<String>)> = HashMap::new();
    if let Ok(mut p_stmt) = conn.prepare(
        "SELECT message_id, type, data
         FROM session_part
         WHERE session_id = ?1
         ORDER BY ordinal ASC",
    ) {
        if let Ok(rows) = p_stmt.query_map([session_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        }) {
            for (msg_id, part_type, raw) in rows.flatten() {
                let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                    continue;
                };
                let entry = parts_by_msg.entry(msg_id).or_default();
                match part_type.as_str() {
                    "text" => {
                        if let Some(txt) = val.get("text").and_then(|v| v.as_str()) {
                            if !txt.trim().is_empty() {
                                entry.0.push(txt.to_string());
                            }
                        }
                    }
                    "tool" => {
                        if let Some(name) = val
                            .get("tool")
                            .or_else(|| val.get("name"))
                            .and_then(|v| v.as_str())
                        {
                            entry.1.push(name.to_string());
                        }
                    }
                    _ => {}
                }
            }
        }
    }

    let Ok(mut m_stmt) = conn.prepare(
        "SELECT id, type, time_created, data
         FROM session_message
         WHERE session_id = ?1
         ORDER BY seq ASC, time_created ASC",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = m_stmt.query_map([session_id], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, String>(3)?,
        ))
    }) else {
        return Vec::new();
    };

    let mut turns: Vec<ConversationTurn> = Vec::new();
    for (msg_id, msg_type, created_ms, raw) in rows.flatten() {
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let ts = DateTime::from_timestamp_millis(created_ms);
        match msg_type.as_str() {
            "user" => {
                let prompt = val
                    .get("text")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_string();
                if prompt.is_empty() {
                    continue;
                }
                turns.push(ConversationTurn {
                    job_id: Uuid::new_v4(),
                    adapter: "opencode".to_string(),
                    prompt,
                    output: String::new(),
                    tools: Vec::new(),
                    status: JobStatus::Completed,
                    started_at: ts,
                    completed_at: ts,
                });
            }
            "assistant" => {
                if let Some(last) = turns.last_mut() {
                    if let Some((texts, tools)) = parts_by_msg.remove(&msg_id) {
                        if !texts.is_empty() {
                            if !last.output.is_empty() && !last.output.ends_with('\n') {
                                last.output.push('\n');
                            }
                            last.output.push_str(&texts.join("\n"));
                        }
                        last.tools.extend(tools);
                    }
                    if let Some(done_ts) = ts {
                        last.completed_at = Some(done_ts);
                    }
                }
            }
            _ => {}
        }
    }
    turns
}

fn load_v1_turns(conn: &Connection, session_id: &str) -> Vec<ConversationTurn> {
    let mut parts_by_msg: HashMap<String, (Vec<String>, Vec<String>)> = HashMap::new();
    if let Ok(mut p_stmt) = conn.prepare(
        "SELECT message_id, data
         FROM part
         WHERE session_id = ?1
         ORDER BY time_created ASC",
    ) {
        if let Ok(rows) = p_stmt.query_map([session_id], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        }) {
            for (msg_id, raw) in rows.flatten() {
                let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                    continue;
                };
                let entry = parts_by_msg.entry(msg_id).or_default();
                match val.get("type").and_then(|v| v.as_str()) {
                    Some("text") => {
                        if let Some(txt) = val.get("text").and_then(|v| v.as_str()) {
                            if !txt.trim().is_empty() {
                                entry.0.push(txt.to_string());
                            }
                        }
                    }
                    Some("tool") => {
                        if let Some(name) = val.get("tool").and_then(|v| v.as_str()) {
                            entry.1.push(name.to_string());
                        }
                    }
                    _ => {}
                }
            }
        }
    }

    let Ok(mut m_stmt) = conn.prepare(
        "SELECT id, time_created, data
         FROM message
         WHERE session_id = ?1
         ORDER BY time_created ASC",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = m_stmt.query_map([session_id], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, String>(2)?,
        ))
    }) else {
        return Vec::new();
    };

    let mut turns: Vec<ConversationTurn> = Vec::new();
    for (msg_id, created_ms, raw) in rows.flatten() {
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let ts = DateTime::from_timestamp_millis(created_ms);
        match val.get("role").and_then(|v| v.as_str()) {
            Some("user") => {
                let prompt = parts_by_msg
                    .remove(&msg_id)
                    .map(|(texts, _)| texts.join("\n"))
                    .unwrap_or_default()
                    .trim()
                    .to_string();
                if prompt.is_empty() {
                    continue;
                }
                turns.push(ConversationTurn {
                    job_id: Uuid::new_v4(),
                    adapter: "opencode".to_string(),
                    prompt,
                    output: String::new(),
                    tools: Vec::new(),
                    status: JobStatus::Completed,
                    started_at: ts,
                    completed_at: ts,
                });
            }
            Some("assistant") => {
                if let Some(last) = turns.last_mut() {
                    if let Some((texts, tools)) = parts_by_msg.remove(&msg_id) {
                        if !texts.is_empty() {
                            if !last.output.is_empty() && !last.output.ends_with('\n') {
                                last.output.push('\n');
                            }
                            last.output.push_str(&texts.join("\n"));
                        }
                        last.tools.extend(tools);
                    }
                    if let Some(done_ts) = ts {
                        last.completed_at = Some(done_ts);
                    }
                }
            }
            _ => {}
        }
    }
    turns
}

fn count_session_user_turns(conn: &Connection, session_id: &str) -> u64 {
    if let Ok(cnt) = conn.query_row(
        "SELECT COUNT(*) FROM session_message WHERE session_id = ?1 AND type = 'user'",
        [session_id],
        |r| r.get::<_, i64>(0),
    ) {
        if cnt > 0 {
            return cnt as u64;
        }
    }
    conn.query_row(
        "SELECT COUNT(*) FROM message WHERE session_id = ?1 AND json_extract(data, '$.role') = 'user'",
        [session_id],
        |r| r.get::<_, i64>(0),
    )
    .unwrap_or(0)
    .max(0) as u64
}

fn open_readonly_db(db_path: &Path) -> Option<Connection> {
    if !db_path.exists() {
        return None;
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(db_path, flags).ok()?;
    let _ = conn.busy_timeout(std::time::Duration::from_millis(200));
    Some(conn)
}

pub fn dir_matches(directory: &str, workspace_root: &Path, target_canon: Option<&Path>) -> bool {
    let p = Path::new(directory);
    if p == workspace_root {
        return true;
    }
    if let Some(canon) = target_canon {
        if std::fs::canonicalize(p).ok().as_deref() == Some(canon) {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn imports_workspace_opencode_sessions_and_loads_turns() {
        let dir = tempfile::tempdir().unwrap();
        let ws_root = dir.path().join("hippo");
        std::fs::create_dir_all(&ws_root).unwrap();

        let db_path = dir.path().join("opencode.db");
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE session_v2 (
                id TEXT PRIMARY KEY,
                title TEXT,
                directory TEXT NOT NULL,
                time_updated INTEGER NOT NULL,
                time_archived INTEGER,
                time_busy INTEGER,
                time_idle INTEGER
            );
            CREATE TABLE session_message (
                id TEXT PRIMARY KEY,
                session_id TEXT NOT NULL,
                type TEXT NOT NULL,
                seq INTEGER NOT NULL,
                time_created INTEGER NOT NULL,
                data TEXT NOT NULL
            );
            CREATE TABLE session_part (
                message_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                type TEXT NOT NULL,
                data TEXT NOT NULL
            );",
        )
        .unwrap();

        let ws_str = ws_root.to_string_lossy().to_string();
        conn.execute(
            "INSERT INTO session_v2 VALUES ('ses_1', 'Fix login', ?1, 1796114871449, NULL, 1796114871500, 1796114871000)",
            [&ws_str],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_v2 VALUES ('ses_known', 'Already in Hippo', ?1, 1796114871500, NULL, 1796114871600, 1796114871000)",
            [&ws_str],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_v2 VALUES ('ses_other', 'Other repo', '/tmp/other', 1796114871600, NULL, 1796114871000, 1796114871500)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message VALUES ('m1', 'ses_1', 'user', 1, 1796114783428, '{\"text\":\"hi\"}')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message VALUES ('m2', 'ses_1', 'assistant', 2, 1796114791122, '{}')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_part VALUES ('m2', 'ses_1', 0, 'text', '{\"type\":\"text\",\"text\":\"Hello!\"}')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message VALUES ('m3', 'ses_known', 'user', 1, 1796114783428, '{\"text\":\"yo\"}')",
            [],
        )
        .unwrap();

        let mut known = HashSet::new();
        known.insert("ses_known".to_string());

        let listed = list_workspace_opencode_sessions_at(&db_path, &ws_root, &known);
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].session_id, "ses_1");
        assert_eq!(listed[0].title, "Fix login");
        assert_eq!(listed[0].message_count, 1);
        assert_eq!(listed[0].active_status.as_deref(), Some("running"));

        let running_ids = running_opencode_session_ids_at(&db_path);
        assert!(running_ids.contains("ses_1"));
        assert!(running_ids.contains("ses_known"));
        assert!(!running_ids.contains("ses_other"));

        let turns = load_opencode_session_turns_at(&db_path, &ws_root, "ses_1").unwrap();
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0].prompt, "hi");
        assert_eq!(turns[0].output, "Hello!");
    }
}
