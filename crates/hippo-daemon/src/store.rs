use anyhow::{anyhow, Result};
use chrono::{DateTime, Utc};
use hippo_proto::{
    ApprovalMode, ConversationSummary, ConversationTurn, JobEvent, JobEventEnvelope, JobStatus,
    PendingQuotaResumeInfo,
};
use rusqlite::{params, Connection, OptionalExtension};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
};
use uuid::Uuid;

#[derive(Clone)]
pub struct Store {
    conn: Arc<Mutex<Connection>>,
    seq_counters: Arc<Mutex<HashMap<Uuid, u64>>>,
}

impl Store {
    fn lock_conn(&self) -> Result<MutexGuard<'_, Connection>> {
        self.conn
            .lock()
            .map_err(|_| anyhow!("store connection mutex poisoned"))
    }

    fn lock_seq(&self) -> Result<MutexGuard<'_, HashMap<Uuid, u64>>> {
        self.seq_counters
            .lock()
            .map_err(|_| anyhow!("store sequence mutex poisoned"))
    }

    pub fn open(path: &Path) -> Result<Self> {
        let conn = Connection::open(path)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
        }
        migrate_schema(&conn)?;
        Ok(Self {
            conn: Arc::new(Mutex::new(conn)),
            seq_counters: Arc::new(Mutex::new(HashMap::new())),
        })
    }

    pub fn create_conversation(
        &self,
        workspace_id: &str,
        adapter: &str,
        first_prompt: &str,
    ) -> Result<String> {
        let id = Uuid::new_v4().to_string();
        let title = make_chat_title(first_prompt);
        let now = Utc::now().to_rfc3339();
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "INSERT INTO conversations (id, workspace_id, adapter, title, external_session_id, updated_at)
             VALUES (?1, ?2, ?3, ?4, NULL, ?5)",
        )?;
        stmt.execute(params![id, workspace_id, adapter, title, now])?;
        Ok(id)
    }

    pub fn touch_conversation(&self, conversation_id: &str) -> Result<()> {
        let conn = self.lock_conn()?;
        let mut stmt =
            conn.prepare_cached("UPDATE conversations SET updated_at = ?1 WHERE id = ?2")?;
        stmt.execute(params![Utc::now().to_rfc3339(), conversation_id])?;
        Ok(())
    }

    pub fn get_conversation_meta(
        &self,
        conversation_id: &str,
    ) -> Result<Option<(String, String, Option<String>)>> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "SELECT workspace_id, adapter, external_session_id FROM conversations WHERE id = ?1",
        )?;
        let res = stmt
            .query_row(params![conversation_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, Option<String>>(2)?,
                ))
            })
            .optional()?;
        Ok(res)
    }

    pub fn import_external_conversation(
        &self,
        id: &str,
        workspace_id: &str,
        adapter: &str,
        title: &str,
        external_session_id: &str,
    ) -> Result<()> {
        let now = Utc::now().to_rfc3339();
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "INSERT OR IGNORE INTO conversations (id, workspace_id, adapter, title, external_session_id, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        )?;
        stmt.execute(params![
            id,
            workspace_id,
            adapter,
            make_chat_title(title),
            external_session_id,
            now
        ])?;
        Ok(())
    }

    pub fn was_external_session_active_recently(
        &self,
        external_session_id: &str,
        within_secs: i64,
    ) -> bool {
        let Ok(conn) = self.lock_conn() else {
            return false;
        };
        let Ok(mut stmt) = conn.prepare_cached(
            "SELECT updated_at FROM conversations WHERE external_session_id = ?1 LIMIT 1",
        ) else {
            return false;
        };
        let Ok(Some(ts_raw)) = stmt
            .query_row(params![external_session_id], |r| r.get::<_, String>(0))
            .optional()
        else {
            return false;
        };
        let Ok(dt) = DateTime::parse_from_rfc3339(&ts_raw) else {
            return false;
        };
        (Utc::now() - dt.with_timezone(&Utc)).num_seconds().abs() <= within_secs
    }

    pub fn list_external_session_id_map(
        &self,
        workspace_id: &str,
    ) -> Result<std::collections::HashMap<String, String>> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "SELECT id, external_session_id FROM conversations
             WHERE workspace_id = ?1 AND external_session_id IS NOT NULL",
        )?;
        let rows = stmt.query_map(params![workspace_id], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })?;
        let mut out = std::collections::HashMap::new();
        for (conv_id, ext_id) in rows.flatten() {
            if !ext_id.trim().is_empty() {
                out.insert(conv_id, ext_id);
            }
        }
        Ok(out)
    }

    pub fn set_conversation_external_id(
        &self,
        conversation_id: &str,
        external_session_id: &str,
    ) -> Result<()> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "UPDATE conversations SET external_session_id = ?1, updated_at = ?2 WHERE id = ?3",
        )?;
        stmt.execute(params![
            external_session_id,
            Utc::now().to_rfc3339(),
            conversation_id
        ])?;
        Ok(())
    }

    pub fn list_conversations(&self, workspace_id: &str) -> Result<Vec<ConversationSummary>> {
        let running_json = serde_json::to_string(&JobStatus::Running)?;
        let approval_json = serde_json::to_string(&JobStatus::WaitingApproval)?;
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "SELECT c.id, c.workspace_id, c.adapter, c.title, c.updated_at, COUNT(j.job_id) AS msg_count,
                    MAX(CASE WHEN j.status = ?2 THEN 2 WHEN j.status = ?3 THEN 1 ELSE 0 END) AS active_rank
             FROM conversations c
             LEFT JOIN jobs j ON j.conversation_id = c.id
             WHERE c.workspace_id = ?1
             GROUP BY c.id
             ORDER BY c.updated_at DESC
             LIMIT 30",
        )?;
        let rows = stmt.query_map(params![workspace_id, running_json, approval_json], |r| {
            let id: String = r.get(0)?;
            let ws: String = r.get(1)?;
            let adapter: String = r.get(2)?;
            let title: String = r.get(3)?;
            let ts_raw: String = r.get(4)?;
            let count: i64 = r.get(5)?;
            let active_rank: i64 = r.get(6)?;
            Ok((id, ws, adapter, title, ts_raw, count, active_rank))
        })?;

        let mut out = Vec::new();
        for row in rows {
            let (id, ws, adapter, title, ts_raw, count, active_rank) = row?;
            let updated_at = DateTime::parse_from_rfc3339(&ts_raw)?.with_timezone(&Utc);
            let active_status = match active_rank {
                2 => Some("running".to_string()),
                1 => Some("waiting_approval".to_string()),
                _ => None,
            };
            out.push(ConversationSummary {
                id,
                workspace_id: ws,
                adapter,
                title,
                updated_at,
                message_count: count.max(0) as u64,
                active_status,
            });
        }
        Ok(out)
    }

    pub fn load_conversation(
        &self,
        conversation_id: &str,
    ) -> Result<Option<(String, String, Vec<ConversationTurn>)>> {
        let conn = self.lock_conn()?;
        let mut meta_stmt =
            conn.prepare_cached("SELECT workspace_id, adapter FROM conversations WHERE id = ?1")?;
        let meta: Option<(String, String)> = meta_stmt
            .query_row(params![conversation_id], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional()?;
        let Some((workspace_id, conv_adapter)) = meta else {
            return Ok(None);
        };

        let mut stmt = conn.prepare_cached(
            "SELECT j.job_id, j.adapter, j.prompt, j.status, j.created_at, e.timestamp, e.event_json
             FROM jobs j
             LEFT JOIN job_events e ON e.job_id = j.job_id
             WHERE j.conversation_id = ?1
             ORDER BY j.created_at ASC, e.seq ASC",
        )?;
        let rows = stmt.query_map(params![conversation_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, Option<String>>(5)?,
                r.get::<_, Option<String>>(6)?,
            ))
        })?;

        let mut turns: Vec<ConversationTurn> = Vec::new();
        let mut current_id: Option<String> = None;

        for row in rows {
            let (id_str, adapter, prompt, status_raw, created_raw, ev_ts_raw, ev_json) = row?;
            if current_id.as_deref() != Some(&id_str) {
                let job_id = Uuid::parse_str(&id_str)?;
                let status: JobStatus =
                    serde_json::from_str(&status_raw).unwrap_or(JobStatus::Completed);
                let started_at = DateTime::parse_from_rfc3339(&created_raw)
                    .ok()
                    .map(|dt| dt.with_timezone(&Utc));
                turns.push(ConversationTurn {
                    job_id,
                    adapter,
                    prompt,
                    output: String::new(),
                    tools: Vec::new(),
                    status,
                    started_at,
                    completed_at: None,
                });
                current_id = Some(id_str);
            }
            if let Some(turn) = turns.last_mut() {
                fold_event_into_turn(turn, ev_ts_raw.as_deref(), ev_json.as_deref());
            }
        }

        Ok(Some((workspace_id, conv_adapter, turns)))
    }

    pub fn rename_conversation(
        &self,
        conversation_id: &str,
        title: &str,
    ) -> Result<Option<String>> {
        let conn = self.lock_conn()?;
        let Some(ws) = fetch_conversation_workspace(&conn, conversation_id)? else {
            return Ok(None);
        };
        let cleaned = make_chat_title(title);
        let mut upd = conn
            .prepare_cached("UPDATE conversations SET title = ?1, updated_at = ?2 WHERE id = ?3")?;
        upd.execute(params![cleaned, Utc::now().to_rfc3339(), conversation_id])?;
        Ok(Some(ws))
    }

    pub fn delete_conversation(&self, conversation_id: &str) -> Result<Option<String>> {
        let mut conn = self.lock_conn()?;
        let Some(ws) = fetch_conversation_workspace(&conn, conversation_id)? else {
            return Ok(None);
        };
        let tx = conn.transaction()?;
        tx.prepare_cached(
            "DELETE FROM job_events WHERE job_id IN (SELECT job_id FROM jobs WHERE conversation_id = ?1)",
        )?
        .execute(params![conversation_id])?;
        tx.prepare_cached("DELETE FROM jobs WHERE conversation_id = ?1")?
            .execute(params![conversation_id])?;
        tx.prepare_cached("DELETE FROM conversations WHERE id = ?1")?
            .execute(params![conversation_id])?;
        tx.commit()?;
        Ok(Some(ws))
    }

    pub fn create_job(
        &self,
        job_id: Uuid,
        workspace_id: &str,
        adapter: &str,
        conversation_id: &str,
        prompt: &str,
    ) -> Result<()> {
        self.lock_seq()?.insert(job_id, 0);
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "INSERT INTO jobs (job_id, workspace_id, adapter, conversation_id, prompt, status, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        )?;
        stmt.execute(params![
            job_id.to_string(),
            workspace_id,
            adapter,
            conversation_id,
            prompt,
            serde_json::to_string(&JobStatus::Running)?,
            Utc::now().to_rfc3339()
        ])?;
        Ok(())
    }

    pub fn update_job_status(&self, job_id: Uuid, status: JobStatus) -> Result<()> {
        if matches!(
            status,
            JobStatus::Completed | JobStatus::Cancelled | JobStatus::Failed
        ) {
            self.lock_seq()?.remove(&job_id);
        }
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached("UPDATE jobs SET status = ?1 WHERE job_id = ?2")?;
        stmt.execute(params![serde_json::to_string(&status)?, job_id.to_string()])?;
        Ok(())
    }

    pub fn append_event(&self, job_id: Uuid, event: &JobEvent) -> Result<JobEventEnvelope> {
        let mut out = self.append_events_batch(job_id, std::slice::from_ref(event))?;
        Ok(out.remove(0))
    }

    pub fn append_events_batch(
        &self,
        job_id: Uuid,
        events: &[JobEvent],
    ) -> Result<Vec<JobEventEnvelope>> {
        if events.is_empty() {
            return Ok(Vec::new());
        }
        let job_str = job_id.to_string();
        let serialized: Vec<(DateTime<Utc>, String, String)> = events
            .iter()
            .map(|ev| {
                let ts = Utc::now();
                let json = serde_json::to_string(ev)?;
                Ok((ts, ts.to_rfc3339(), json))
            })
            .collect::<Result<Vec<_>>>()?;

        let mut conn = self.lock_conn()?;
        let mut base_seq = {
            let cached = self.lock_seq()?.get(&job_id).copied();
            match cached {
                Some(s) => s,
                None => {
                    let s: i64 = conn
                        .prepare_cached(
                            "SELECT COALESCE(MAX(seq), 0) FROM job_events WHERE job_id = ?1",
                        )?
                        .query_row(params![&job_str], |row| row.get(0))?;
                    s.max(0) as u64
                }
            }
        };

        let mut envelopes = Vec::with_capacity(events.len());
        let tx = conn.transaction()?;
        {
            let mut stmt = tx.prepare_cached(
                "INSERT INTO job_events (job_id, seq, timestamp, event_json) VALUES (?1, ?2, ?3, ?4)",
            )?;
            for (ev, (ts, ts_iso, ev_json)) in events.iter().zip(serialized) {
                base_seq += 1;
                stmt.execute(params![&job_str, base_seq as i64, ts_iso, ev_json])?;
                envelopes.push(JobEventEnvelope {
                    job_id,
                    seq: base_seq,
                    timestamp: ts,
                    event: ev.clone(),
                });
            }
        }
        tx.commit()?;

        self.lock_seq()?.insert(job_id, base_seq);
        Ok(envelopes)
    }

    pub fn events_since(&self, job_id: Uuid, last_seen_seq: u64) -> Result<Vec<JobEventEnvelope>> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "SELECT seq, timestamp, event_json FROM job_events
             WHERE job_id = ?1 AND seq > ?2 ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![job_id.to_string(), last_seen_seq as i64], |row| {
            let seq: i64 = row.get(0)?;
            let ts_raw: String = row.get(1)?;
            let event_raw: String = row.get(2)?;
            Ok((seq, ts_raw, event_raw))
        })?;

        let mut out = Vec::new();
        for item in rows {
            let (seq, ts_raw, event_raw) = item?;
            let timestamp = DateTime::parse_from_rfc3339(&ts_raw)?.with_timezone(&Utc);
            let event: JobEvent = serde_json::from_str(&event_raw)?;
            out.push(JobEventEnvelope {
                job_id,
                seq: seq as u64,
                timestamp,
                event,
            });
        }
        Ok(out)
    }

    pub fn record_quota_usage(
        &self,
        provider: &str,
        model: Option<&str>,
        requests: u64,
        tokens: u64,
    ) -> Result<()> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "INSERT INTO quota_usage (provider, model, requests, tokens, recorded_at)
             VALUES (?1, ?2, ?3, ?4, ?5)",
        )?;
        stmt.execute(params![
            provider,
            model.unwrap_or(""),
            requests as i64,
            tokens as i64,
            Utc::now().to_rfc3339()
        ])?;
        Ok(())
    }

    pub fn window_usage_since(&self, provider: &str, since: DateTime<Utc>) -> Result<(u64, u64)> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "SELECT COALESCE(SUM(requests), 0), COALESCE(SUM(tokens), 0)
             FROM quota_usage WHERE provider = ?1 AND recorded_at >= ?2",
        )?;
        let row: (i64, i64) = stmt.query_row(params![provider, since.to_rfc3339()], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })?;
        Ok((row.0 as u64, row.1 as u64))
    }

    pub fn model_usage_since(
        &self,
        provider: &str,
        since: DateTime<Utc>,
    ) -> Result<Vec<(String, u64, u64)>> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "SELECT model, COALESCE(SUM(requests), 0), COALESCE(SUM(tokens), 0)
             FROM quota_usage
             WHERE provider = ?1 AND model != '' AND recorded_at >= ?2
             GROUP BY model
             ORDER BY model ASC",
        )?;
        let rows = stmt.query_map(params![provider, since.to_rfc3339()], |r| {
            let m: String = r.get(0)?;
            let reqs: i64 = r.get(1)?;
            let toks: i64 = r.get(2)?;
            Ok((m, reqs as u64, toks as u64))
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
}

fn migrate_schema(conn: &Connection) -> Result<()> {
    conn.execute_batch(
        "
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA temp_store = MEMORY;
        PRAGMA cache_size = -8000;
        PRAGMA busy_timeout = 3000;
        CREATE TABLE IF NOT EXISTS conversations (
            id TEXT PRIMARY KEY,
            workspace_id TEXT NOT NULL,
            adapter TEXT NOT NULL,
            title TEXT NOT NULL,
            external_session_id TEXT,
            updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS jobs (
            job_id TEXT PRIMARY KEY,
            workspace_id TEXT NOT NULL,
            adapter TEXT NOT NULL,
            conversation_id TEXT NOT NULL DEFAULT '',
            prompt TEXT NOT NULL,
            status TEXT NOT NULL,
            created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS job_events (
            job_id TEXT NOT NULL,
            seq INTEGER NOT NULL,
            timestamp TEXT NOT NULL,
            event_json TEXT NOT NULL,
            PRIMARY KEY (job_id, seq)
        );
        CREATE TABLE IF NOT EXISTS quota_usage (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            provider TEXT NOT NULL,
            model TEXT NOT NULL DEFAULT '',
            requests INTEGER NOT NULL,
            tokens INTEGER NOT NULL,
            recorded_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS workspace_sessions (
            workspace_id TEXT NOT NULL,
            adapter TEXT NOT NULL,
            conversation_id TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            PRIMARY KEY (workspace_id, adapter)
        );
        CREATE TABLE IF NOT EXISTS pending_quota_resumes (
            id TEXT PRIMARY KEY,
            workspace_id TEXT NOT NULL,
            workspace_root TEXT NOT NULL,
            conversation_id TEXT NOT NULL UNIQUE,
            adapter TEXT NOT NULL,
            model TEXT,
            prompt TEXT NOT NULL,
            mode TEXT NOT NULL,
            resume_at TEXT,
            attempts INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL
        );
        ",
    )?;
    add_column_if_missing(
        conn,
        "ALTER TABLE quota_usage ADD COLUMN model TEXT NOT NULL DEFAULT ''",
    )?;
    add_column_if_missing(
        conn,
        "ALTER TABLE jobs ADD COLUMN conversation_id TEXT NOT NULL DEFAULT ''",
    )?;
    conn.execute_batch(
        "
        CREATE INDEX IF NOT EXISTS idx_conversations_ws_updated
            ON conversations(workspace_id, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_conversations_external
            ON conversations(external_session_id);
        CREATE INDEX IF NOT EXISTS idx_conversations_ws_external
            ON conversations(workspace_id, external_session_id);
        CREATE INDEX IF NOT EXISTS idx_jobs_conv_created
            ON jobs(conversation_id, created_at ASC);
        CREATE INDEX IF NOT EXISTS idx_jobs_conv_status
            ON jobs(conversation_id, status);
        CREATE INDEX IF NOT EXISTS idx_quota_provider_time
            ON quota_usage(provider, recorded_at);
        ",
    )?;
    Ok(())
}

fn add_column_if_missing(conn: &Connection, sql: &str) -> Result<()> {
    match conn.execute(sql, []) {
        Ok(_) => Ok(()),
        Err(rusqlite::Error::SqliteFailure(_, Some(msg)))
            if msg.contains("duplicate column name") =>
        {
            Ok(())
        }
        Err(e) => Err(e.into()),
    }
}

fn fetch_conversation_workspace(
    conn: &Connection,
    conversation_id: &str,
) -> Result<Option<String>> {
    conn.prepare_cached("SELECT workspace_id FROM conversations WHERE id = ?1")?
        .query_row(params![conversation_id], |r| r.get(0))
        .optional()
        .map_err(Into::into)
}

#[derive(Debug, Clone)]
pub struct PendingQuotaResumeRow {
    pub id: String,
    pub workspace_id: String,
    pub workspace_root: PathBuf,
    pub conversation_id: String,
    pub adapter: String,
    pub model: Option<String>,
    pub prompt: String,
    pub mode: ApprovalMode,
    pub resume_at: Option<DateTime<Utc>>,
    pub attempts: u32,
}

impl PendingQuotaResumeRow {
    pub fn to_proto(&self) -> PendingQuotaResumeInfo {
        PendingQuotaResumeInfo {
            id: self.id.clone(),
            workspace_id: self.workspace_id.clone(),
            conversation_id: self.conversation_id.clone(),
            adapter: self.adapter.clone(),
            model: self.model.clone(),
            prompt_preview: make_chat_title(&self.prompt),
            resume_at: self.resume_at,
        }
    }
}

pub struct NewPendingQuotaResume<'a> {
    pub workspace_id: &'a str,
    pub workspace_root: &'a Path,
    pub conversation_id: &'a str,
    pub adapter: &'a str,
    pub model: Option<&'a str>,
    pub prompt: &'a str,
    pub mode: ApprovalMode,
    pub resume_at: Option<DateTime<Utc>>,
    pub attempts: u32,
}

impl Store {
    pub fn upsert_pending_quota_resume(&self, item: NewPendingQuotaResume<'_>) -> Result<String> {
        let id = Uuid::new_v4().to_string();
        let now = Utc::now().to_rfc3339();
        let mode_raw = serde_json::to_string(&item.mode)?;
        let resume_raw = item.resume_at.map(|dt| dt.to_rfc3339());
        let root_str = item.workspace_root.to_string_lossy().into_owned();
        let conn = self.lock_conn()?;
        conn.execute(
            "INSERT INTO pending_quota_resumes
             (id, workspace_id, workspace_root, conversation_id, adapter, model, prompt, mode, resume_at, attempts, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
             ON CONFLICT(conversation_id) DO UPDATE SET
               workspace_id = excluded.workspace_id,
               workspace_root = excluded.workspace_root,
               adapter = excluded.adapter,
               model = excluded.model,
               prompt = excluded.prompt,
               mode = excluded.mode,
               resume_at = excluded.resume_at,
               attempts = excluded.attempts",
            params![
                id,
                item.workspace_id,
                root_str,
                item.conversation_id,
                item.adapter,
                item.model,
                item.prompt,
                mode_raw,
                resume_raw,
                item.attempts as i64,
                now,
            ],
        )?;
        let stored_id: String = conn.query_row(
            "SELECT id FROM pending_quota_resumes WHERE conversation_id = ?1",
            params![item.conversation_id],
            |r| r.get(0),
        )?;
        Ok(stored_id)
    }

    pub fn list_pending_quota_resumes(&self) -> Result<Vec<PendingQuotaResumeRow>> {
        let conn = self.lock_conn()?;
        let mut stmt = conn.prepare_cached(
            "SELECT id, workspace_id, workspace_root, conversation_id, adapter, model, prompt, mode, resume_at, attempts
             FROM pending_quota_resumes
             ORDER BY created_at ASC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                let mode_raw: String = r.get(7)?;
                let mode: ApprovalMode =
                    serde_json::from_str(&mode_raw).unwrap_or(ApprovalMode::AutoSafe);
                let resume_raw: Option<String> = r.get(8)?;
                let resume_at = resume_raw.and_then(|s| {
                    DateTime::parse_from_rfc3339(&s)
                        .ok()
                        .map(|dt| dt.with_timezone(&Utc))
                });
                let attempts: i64 = r.get(9)?;
                Ok(PendingQuotaResumeRow {
                    id: r.get(0)?,
                    workspace_id: r.get(1)?,
                    workspace_root: PathBuf::from(r.get::<_, String>(2)?),
                    conversation_id: r.get(3)?,
                    adapter: r.get(4)?,
                    model: r.get(5)?,
                    prompt: r.get(6)?,
                    mode,
                    resume_at,
                    attempts: attempts.max(0) as u32,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn delete_pending_quota_resume(&self, id: &str) -> Result<bool> {
        let conn = self.lock_conn()?;
        let changed = conn.execute(
            "DELETE FROM pending_quota_resumes WHERE id = ?1",
            params![id],
        )?;
        Ok(changed > 0)
    }

    pub fn delete_pending_quota_resume_for_conversation(
        &self,
        conversation_id: &str,
    ) -> Result<bool> {
        let conn = self.lock_conn()?;
        let changed = conn.execute(
            "DELETE FROM pending_quota_resumes WHERE conversation_id = ?1",
            params![conversation_id],
        )?;
        Ok(changed > 0)
    }

    pub fn has_active_job_in_conversation(&self, conversation_id: &str) -> Result<bool> {
        let running = serde_json::to_string(&JobStatus::Running)?;
        let waiting = serde_json::to_string(&JobStatus::WaitingApproval)?;
        let conn = self.lock_conn()?;
        let count: i64 = conn.query_row(
            "SELECT COUNT(*) FROM jobs WHERE conversation_id = ?1 AND (status = ?2 OR status = ?3)",
            params![conversation_id, running, waiting],
            |r| r.get(0),
        )?;
        Ok(count > 0)
    }
}

fn fold_event_into_turn(
    turn: &mut ConversationTurn,
    ev_ts_raw: Option<&str>,
    ev_json: Option<&str>,
) {
    if let Some(raw_ts) = ev_ts_raw {
        if let Ok(dt) = DateTime::parse_from_rfc3339(raw_ts) {
            if matches!(
                turn.status,
                JobStatus::Completed | JobStatus::Cancelled | JobStatus::Failed
            ) {
                turn.completed_at = Some(dt.with_timezone(&Utc));
            }
        }
    }
    if let Some(raw_ev) = ev_json {
        if let Ok(ev) = serde_json::from_str::<JobEvent>(raw_ev) {
            match ev {
                JobEvent::OutputChunk { text, .. } => turn.output.push_str(&text),
                JobEvent::ToolUse { tool_name, .. } => turn.tools.push(tool_name),
                JobEvent::Error { message } => {
                    turn.output.push_str(&format!("\n[Error] {message}\n"));
                }
                _ => {}
            }
        }
    }
}

fn make_chat_title(prompt: &str) -> String {
    let single_line = prompt.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut chars = single_line.chars();
    let short: String = chars.by_ref().take(48).collect();
    if chars.next().is_some() {
        format!("{short}…")
    } else if short.is_empty() {
        "New chat".into()
    } else {
        short
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conversations_and_turns_persist_and_reload() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("test.db")).unwrap();
        let cid = store
            .create_conversation("ws1", "agy", "Refactor transport layer cleanly")
            .unwrap();
        store
            .set_conversation_external_id(&cid, "ext-conv-42")
            .unwrap();

        let job_id = Uuid::new_v4();
        store
            .create_job(
                job_id,
                "ws1",
                "agy",
                &cid,
                "Refactor transport layer cleanly",
            )
            .unwrap();
        store
            .append_event(
                job_id,
                &JobEvent::OutputChunk {
                    text: "Done refactoring.".into(),
                    is_stderr: false,
                },
            )
            .unwrap();
        let active_list = store.list_conversations("ws1").unwrap();
        assert_eq!(active_list.len(), 1);
        assert_eq!(active_list[0].active_status.as_deref(), Some("running"));

        store
            .update_job_status(job_id, JobStatus::Completed)
            .unwrap();

        let list = store.list_conversations("ws1").unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, cid);
        assert_eq!(list[0].message_count, 1);
        assert_eq!(list[0].active_status, None);

        let (ws, adapter, turns) = store.load_conversation(&cid).unwrap().unwrap();
        assert_eq!(ws, "ws1");
        assert_eq!(adapter, "agy");
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0].output, "Done refactoring.");
        assert!(turns[0].started_at.is_some());
        assert!(turns[0].completed_at.is_some());
        assert_eq!(
            store
                .get_conversation_meta(&cid)
                .unwrap()
                .and_then(|(_, _, ext)| ext)
                .as_deref(),
            Some("ext-conv-42")
        );

        assert_eq!(
            store
                .rename_conversation(&cid, "Renamed chat title")
                .unwrap()
                .as_deref(),
            Some("ws1")
        );
        let renamed_list = store.list_conversations("ws1").unwrap();
        assert_eq!(renamed_list[0].title, "Renamed chat title");

        assert_eq!(
            store.delete_conversation(&cid).unwrap().as_deref(),
            Some("ws1")
        );
        assert!(store.list_conversations("ws1").unwrap().is_empty());
        assert!(store.load_conversation(&cid).unwrap().is_none());
    }
}
