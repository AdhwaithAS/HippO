use chrono::{DateTime, NaiveDateTime, Utc};
use directories::BaseDirs;
use hippo_proto::{ConversationTurn, JobStatus};
use rusqlite::{Connection, OpenFlags};
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
};
use uuid::Uuid;

pub const AGY_IDE_CONV_PREFIX: &str = "agy-ide:";

#[derive(Debug, Clone)]
pub struct AgyIdeConversationSummary {
    pub conversation_id: String,
    pub title: String,
    pub updated_at: DateTime<Utc>,
    pub message_count: u64,
    pub active_status: Option<String>,
}

pub fn default_summaries_db_path() -> Option<PathBuf> {
    BaseDirs::new().map(|b| {
        b.home_dir()
            .join(".gemini")
            .join("antigravity")
            .join("conversation_summaries.db")
    })
}

pub fn list_workspace_ide_conversations(
    workspace_root: &Path,
    known_external_ids: &HashSet<String>,
) -> Vec<AgyIdeConversationSummary> {
    let Some(db_path) = default_summaries_db_path() else {
        return Vec::new();
    };
    list_workspace_ide_conversations_at(&db_path, workspace_root, known_external_ids)
}

pub fn find_workspace_ide_conversation(
    workspace_root: &Path,
    agy_conv_id: &str,
) -> Option<AgyIdeConversationSummary> {
    let db_path = default_summaries_db_path()?;
    find_workspace_ide_conversation_at(&db_path, workspace_root, agy_conv_id)
}

pub fn load_ide_conversation_turns(
    workspace_root: &Path,
    agy_conv_id: &str,
) -> Option<Vec<ConversationTurn>> {
    let db_path = default_summaries_db_path()?;
    load_ide_conversation_turns_at(&db_path, workspace_root, agy_conv_id)
}

pub fn running_ide_conversation_ids() -> HashSet<String> {
    let Some(db_path) = default_summaries_db_path() else {
        return HashSet::new();
    };
    running_ide_conversation_ids_at(&db_path)
}

pub fn running_ide_conversation_ids_at(db_path: &Path) -> HashSet<String> {
    let Some(conn) = open_readonly_db(db_path) else {
        return HashSet::new();
    };
    let Ok(mut stmt) = conn.prepare(
        "SELECT conversation_id
         FROM conversation_summaries
         WHERE not_fully_idle != 0 OR status = 'CASCADE_RUN_STATUS_RUNNING'
         ORDER BY last_modified_time DESC
         LIMIT 60",
    ) else {
        return HashSet::new();
    };
    let Ok(rows) = stmt.query_map([], |r| r.get::<_, String>(0)) else {
        return HashSet::new();
    };
    rows.flatten().collect()
}

pub fn list_workspace_ide_conversations_at(
    db_path: &Path,
    workspace_root: &Path,
    known_external_ids: &HashSet<String>,
) -> Vec<AgyIdeConversationSummary> {
    let Some(conn) = open_readonly_db(db_path) else {
        return Vec::new();
    };
    let Ok(mut stmt) = conn.prepare(
        "SELECT conversation_id, title, preview, step_count, last_modified_time, workspace_uris,
                status, not_fully_idle
         FROM conversation_summaries
         ORDER BY last_modified_time DESC
         LIMIT 120",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, String>(1)?,
            r.get::<_, String>(2)?,
            r.get::<_, i64>(3)?,
            r.get::<_, String>(4)?,
            r.get::<_, String>(5)?,
            r.get::<_, String>(6).unwrap_or_default(),
            r.get::<_, i64>(7).unwrap_or(0),
        ))
    }) else {
        return Vec::new();
    };

    let target_canon = std::fs::canonicalize(workspace_root).ok();
    let mut out = Vec::new();
    for row in rows.flatten() {
        let (conv_id, raw_title, preview, step_count, ts_raw, uris_json, status, not_idle) = row;
        if known_external_ids.contains(&conv_id) {
            continue;
        }
        if !workspace_uris_match(&uris_json, workspace_root, target_canon.as_deref()) {
            continue;
        }
        let title = pick_title(&raw_title, &preview);
        if title.is_empty() || step_count <= 0 {
            continue;
        }
        let updated_at = parse_sqlite_timestamp(&ts_raw).unwrap_or_else(Utc::now);
        let active_status = (not_idle != 0 || status == "CASCADE_RUN_STATUS_RUNNING")
            .then(|| "running".to_string());
        out.push(AgyIdeConversationSummary {
            conversation_id: conv_id,
            title,
            updated_at,
            message_count: (step_count.max(1) as u64).min(9999),
            active_status,
        });
        if out.len() >= 30 {
            break;
        }
    }
    out
}

pub fn find_workspace_ide_conversation_at(
    db_path: &Path,
    workspace_root: &Path,
    agy_conv_id: &str,
) -> Option<AgyIdeConversationSummary> {
    let conn = open_readonly_db(db_path)?;
    let mut stmt = conn
        .prepare(
            "SELECT title, preview, step_count, last_modified_time, workspace_uris,
                    status, not_fully_idle
             FROM conversation_summaries
             WHERE conversation_id = ?1",
        )
        .ok()?;
    let row = stmt
        .query_row([agy_conv_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, String>(5).unwrap_or_default(),
                r.get::<_, i64>(6).unwrap_or(0),
            ))
        })
        .ok()?;

    let target_canon = std::fs::canonicalize(workspace_root).ok();
    if !workspace_uris_match(&row.4, workspace_root, target_canon.as_deref()) {
        return None;
    }
    let title = pick_title(&row.0, &row.1);
    let updated_at = parse_sqlite_timestamp(&row.3).unwrap_or_else(Utc::now);
    let active_status =
        (row.6 != 0 || row.5 == "CASCADE_RUN_STATUS_RUNNING").then(|| "running".to_string());
    Some(AgyIdeConversationSummary {
        conversation_id: agy_conv_id.to_string(),
        title: if title.is_empty() {
            "Antigravity IDE chat".to_string()
        } else {
            title
        },
        updated_at,
        message_count: row.2.max(0) as u64,
        active_status,
    })
}

pub fn load_ide_conversation_turns_at(
    db_path: &Path,
    workspace_root: &Path,
    agy_conv_id: &str,
) -> Option<Vec<ConversationTurn>> {
    let summary = find_workspace_ide_conversation_at(db_path, workspace_root, agy_conv_id)?;
    let conn = open_readonly_db(db_path)?;
    let mut stmt = conn
        .prepare(
            "SELECT chunk_index, user_body, agent_body
             FROM conversations_fts
             WHERE conversation_id = ?1 AND chunk_index >= 0
             ORDER BY chunk_index ASC",
        )
        .ok()?;
    let rows = stmt
        .query_map([agy_conv_id], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        })
        .ok()?;

    let mut turns = Vec::new();
    for row in rows.flatten() {
        let (_chunk_idx, user_raw, agent_raw) = row;
        let prompt = clean_ide_prompt(&user_raw);
        let output = agent_raw.trim().to_string();
        if prompt.is_empty() && output.is_empty() {
            continue;
        }
        let job_id = Uuid::new_v4();
        turns.push(ConversationTurn {
            job_id,
            adapter: "agy".to_string(),
            prompt: if prompt.is_empty() {
                summary.title.clone()
            } else {
                prompt
            },
            output,
            tools: Vec::new(),
            status: JobStatus::Completed,
            started_at: Some(summary.updated_at),
            completed_at: Some(summary.updated_at),
        });
    }
    Some(turns)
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

fn workspace_uris_match(
    uris_json: &str,
    workspace_root: &Path,
    target_canon: Option<&Path>,
) -> bool {
    let Ok(uris) = serde_json::from_str::<Vec<String>>(uris_json) else {
        return false;
    };
    for uri in uris {
        let Some(raw_path) = uri.strip_prefix("file://") else {
            continue;
        };
        let decoded = percent_decode(raw_path);
        #[cfg(windows)]
        let decoded = if decoded.starts_with('/') && decoded.as_bytes().get(2) == Some(&b':') {
            decoded[1..].to_string()
        } else {
            decoded
        };
        let p = Path::new(&decoded);
        if p == workspace_root {
            return true;
        }
        if let Some(canon) = target_canon {
            if std::fs::canonicalize(p).ok().as_deref() == Some(canon) {
                return true;
            }
        }
    }
    false
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((h << 4) | l);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn pick_title(raw_title: &str, preview: &str) -> String {
    let t = raw_title.trim();
    if !t.is_empty() {
        return t.chars().take(120).collect();
    }
    let p = clean_ide_prompt(preview);
    let first_line = p.lines().next().unwrap_or("").trim();
    first_line.chars().take(120).collect()
}

fn clean_ide_prompt(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("[IDE Context:") {
        if let Some((_, after)) = rest.split_once("\n\n") {
            return after.trim().to_string();
        }
    }
    trimmed.to_string()
}

fn parse_sqlite_timestamp(raw: &str) -> Option<DateTime<Utc>> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    if let Ok(dt) = DateTime::parse_from_rfc3339(s) {
        return Some(dt.with_timezone(&Utc));
    }
    for fmt in ["%Y-%m-%d %H:%M:%S%.f", "%Y-%m-%d %H:%M:%S"] {
        if let Ok(naive) = NaiveDateTime::parse_from_str(s, fmt) {
            return Some(DateTime::from_naive_utc_and_offset(naive, Utc));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn imports_workspace_ide_conversations_and_dedups_known_ids() {
        let dir = tempfile::tempdir().unwrap();
        let ws_root = dir.path().join("Projects (c)").join("hippo");
        std::fs::create_dir_all(&ws_root).unwrap();

        let db_path = dir.path().join("conversation_summaries.db");
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                preview TEXT NOT NULL DEFAULT '',
                step_count INTEGER NOT NULL DEFAULT 0,
                last_modified_time DATETIME NOT NULL,
                workspace_uris TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'CASCADE_RUN_STATUS_IDLE',
                not_fully_idle INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE conversations_fts (
                conversation_id TEXT,
                chunk_index INTEGER,
                user_body TEXT,
                agent_body TEXT
            );",
        )
        .unwrap();

        let encoded_uri = serde_json::to_string(&vec![format!(
            "file://{}",
            ws_root
                .to_string_lossy()
                .replace('\\', "/")
                .replace(' ', "%20")
                .replace('(', "%28")
                .replace(')', "%29")
        )])
        .unwrap();
        conn.execute(
            "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            rusqlite::params![
                "conv-ide-1",
                "Refactor UI",
                "Refactor UI",
                12,
                "2026-12-01 08:00:00",
                encoded_uri,
                "CASCADE_RUN_STATUS_RUNNING",
                1
            ],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            rusqlite::params![
                "conv-already-in-hippo",
                "Mobile Chat",
                "Mobile Chat",
                4,
                "2026-12-01 09:00:00",
                encoded_uri,
                "CASCADE_RUN_STATUS_RUNNING",
                1
            ],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            rusqlite::params![
                "conv-other-ws",
                "Other Repo",
                "Other Repo",
                5,
                "2026-12-01 10:00:00",
                "[\"file:///tmp/other-repo\"]",
                "CASCADE_RUN_STATUS_IDLE",
                0
            ],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO conversations_fts VALUES ('conv-ide-1', 0, 'Fix layout', 'Done fixing layout.')",
            [],
        )
        .unwrap();

        let mut known = HashSet::new();
        known.insert("conv-already-in-hippo".to_string());

        let listed = list_workspace_ide_conversations_at(&db_path, &ws_root, &known);
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].conversation_id, "conv-ide-1");
        assert_eq!(listed[0].title, "Refactor UI");
        assert_eq!(listed[0].active_status.as_deref(), Some("running"));

        let running_ids = running_ide_conversation_ids_at(&db_path);
        assert!(running_ids.contains("conv-ide-1"));
        assert!(running_ids.contains("conv-already-in-hippo"));
        assert!(!running_ids.contains("conv-other-ws"));

        let turns = load_ide_conversation_turns_at(&db_path, &ws_root, "conv-ide-1").unwrap();
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0].prompt, "Fix layout");
        assert_eq!(turns[0].output, "Done fixing layout.");
    }
}
