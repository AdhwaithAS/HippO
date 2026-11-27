use anyhow::Result;
use chrono::{DateTime, Utc};
use hippo_proto::{
    ConversationSummary, ConversationTurn, JobEvent, JobEventEnvelope, JobStatus,
};
use rusqlite::{params, Connection, OptionalExtension};
use std::{
    path::Path,
    sync::{Arc, Mutex},
};
use uuid::Uuid;

#[derive(Clone)]
pub struct Store {
    conn: Arc<Mutex<Connection>>,
}

impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        let conn = Connection::open(path)?;
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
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
            ",
        )?;
        let _ = conn.execute(
            "ALTER TABLE quota_usage ADD COLUMN model TEXT NOT NULL DEFAULT ''",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE jobs ADD COLUMN conversation_id TEXT NOT NULL DEFAULT ''",
            [],
        );
        Ok(Self {
            conn: Arc::new(Mutex::new(conn)),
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
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO conversations (id, workspace_id, adapter, title, external_session_id, updated_at)
             VALUES (?1, ?2, ?3, ?4, NULL, ?5)",
            params![id, workspace_id, adapter, title, now],
        )?;
        Ok(id)
    }

    pub fn touch_conversation(&self, conversation_id: &str) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE conversations SET updated_at = ?1 WHERE id = ?2",
            params![Utc::now().to_rfc3339(), conversation_id],
        )?;
        Ok(())
    }

    pub fn set_conversation_external_id(
        &self,
        conversation_id: &str,
        external_session_id: &str,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE conversations SET external_session_id = ?1, updated_at = ?2 WHERE id = ?3",
            params![external_session_id, Utc::now().to_rfc3339(), conversation_id],
        )?;
        Ok(())
    }

    pub fn get_conversation_external_id(&self, conversation_id: &str) -> Result<Option<String>> {
        let conn = self.conn.lock().unwrap();
        let res = conn
            .query_row(
                "SELECT external_session_id FROM conversations WHERE id = ?1",
                params![conversation_id],
                |r| r.get::<_, Option<String>>(0),
            )
            .optional()?
            .flatten();
        Ok(res)
    }

    pub fn list_conversations(&self, workspace_id: &str) -> Result<Vec<ConversationSummary>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT c.id, c.workspace_id, c.adapter, c.title, c.updated_at,
                    (SELECT COUNT(*) FROM jobs j WHERE j.conversation_id = c.id) AS msg_count
             FROM conversations c
             WHERE c.workspace_id = ?1
             ORDER BY c.updated_at DESC
             LIMIT 30",
        )?;
        let rows = stmt.query_map(params![workspace_id], |r| {
            let id: String = r.get(0)?;
            let ws: String = r.get(1)?;
            let adapter: String = r.get(2)?;
            let title: String = r.get(3)?;
            let ts_raw: String = r.get(4)?;
            let count: i64 = r.get(5)?;
            Ok((id, ws, adapter, title, ts_raw, count))
        })?;

        let mut out = Vec::new();
        for row in rows {
            let (id, ws, adapter, title, ts_raw, count) = row?;
            let updated_at = DateTime::parse_from_rfc3339(&ts_raw)?.with_timezone(&Utc);
            out.push(ConversationSummary {
                id,
                workspace_id: ws,
                adapter,
                title,
                updated_at,
                message_count: count.max(0) as u64,
            });
        }
        Ok(out)
    }

    pub fn load_conversation(
        &self,
        conversation_id: &str,
    ) -> Result<Option<(String, String, Vec<ConversationTurn>)>> {
        let conn = self.conn.lock().unwrap();
        let meta: Option<(String, String)> = conn
            .query_row(
                "SELECT workspace_id, adapter FROM conversations WHERE id = ?1",
                params![conversation_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((workspace_id, conv_adapter)) = meta else {
            return Ok(None);
        };

        let mut stmt = conn.prepare(
            "SELECT job_id, adapter, prompt, status FROM jobs
             WHERE conversation_id = ?1 ORDER BY created_at ASC",
        )?;
        let jobs = stmt
            .query_map(params![conversation_id], |r| {
                let id_str: String = r.get(0)?;
                let adapter: String = r.get(1)?;
                let prompt: String = r.get(2)?;
                let status_raw: String = r.get(3)?;
                Ok((id_str, adapter, prompt, status_raw))
            })?
            .collect::<std::result::Result<Vec<_>, _>>()?;

        let mut ev_stmt = conn.prepare(
            "SELECT event_json FROM job_events WHERE job_id = ?1 ORDER BY seq ASC",
        )?;

        let mut turns = Vec::with_capacity(jobs.len());
        for (id_str, adapter, prompt, status_raw) in jobs {
            let job_id = Uuid::parse_str(&id_str)?;
            let status: JobStatus =
                serde_json::from_str(&status_raw).unwrap_or(JobStatus::Completed);
            let mut output = String::new();
            let mut tools = Vec::new();

            let ev_rows = ev_stmt.query_map(params![id_str], |r| r.get::<_, String>(0))?;
            for ev_json in ev_rows {
                if let Ok(ev) = serde_json::from_str::<JobEvent>(&ev_json?) {
                    match ev {
                        JobEvent::OutputChunk { text, .. } => output.push_str(&text),
                        JobEvent::ToolUse { tool_name, .. } => tools.push(tool_name),
                        JobEvent::Error { message } => {
                            output.push_str(&format!("\n[Error] {message}\n"));
                        }
                        _ => {}
                    }
                }
            }

            turns.push(ConversationTurn {
                job_id,
                adapter,
                prompt,
                output,
                tools,
                status,
            });
        }

        Ok(Some((workspace_id, conv_adapter, turns)))
    }

    pub fn rename_conversation(
        &self,
        conversation_id: &str,
        title: &str,
    ) -> Result<Option<String>> {
        let conn = self.conn.lock().unwrap();
        let ws_id: Option<String> = conn
            .query_row(
                "SELECT workspace_id FROM conversations WHERE id = ?1",
                params![conversation_id],
                |r| r.get(0),
            )
            .optional()?;
        let Some(ws) = ws_id else {
            return Ok(None);
        };
        let cleaned = make_chat_title(title);
        conn.execute(
            "UPDATE conversations SET title = ?1, updated_at = ?2 WHERE id = ?3",
            params![cleaned, Utc::now().to_rfc3339(), conversation_id],
        )?;
        Ok(Some(ws))
    }

    pub fn delete_conversation(&self, conversation_id: &str) -> Result<Option<String>> {
        let conn = self.conn.lock().unwrap();
        let ws_id: Option<String> = conn
            .query_row(
                "SELECT workspace_id FROM conversations WHERE id = ?1",
                params![conversation_id],
                |r| r.get(0),
            )
            .optional()?;
        let Some(ws) = ws_id else {
            return Ok(None);
        };
        conn.execute(
            "DELETE FROM job_events WHERE job_id IN (SELECT job_id FROM jobs WHERE conversation_id = ?1)",
            params![conversation_id],
        )?;
        conn.execute(
            "DELETE FROM jobs WHERE conversation_id = ?1",
            params![conversation_id],
        )?;
        conn.execute(
            "DELETE FROM conversations WHERE id = ?1",
            params![conversation_id],
        )?;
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
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO jobs (job_id, workspace_id, adapter, conversation_id, prompt, status, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                job_id.to_string(),
                workspace_id,
                adapter,
                conversation_id,
                prompt,
                serde_json::to_string(&JobStatus::Running)?,
                Utc::now().to_rfc3339()
            ],
        )?;
        Ok(())
    }

    pub fn update_job_status(&self, job_id: Uuid, status: JobStatus) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE jobs SET status = ?1 WHERE job_id = ?2",
            params![serde_json::to_string(&status)?, job_id.to_string()],
        )?;
        Ok(())
    }

    pub fn append_event(&self, job_id: Uuid, event: &JobEvent) -> Result<JobEventEnvelope> {
        let conn = self.conn.lock().unwrap();
        let next_seq: i64 = conn.query_row(
            "SELECT COALESCE(MAX(seq), 0) + 1 FROM job_events WHERE job_id = ?1",
            params![job_id.to_string()],
            |row| row.get(0),
        )?;
        let ts = Utc::now();
        let event_json = serde_json::to_string(event)?;
        conn.execute(
            "INSERT INTO job_events (job_id, seq, timestamp, event_json) VALUES (?1, ?2, ?3, ?4)",
            params![job_id.to_string(), next_seq, ts.to_rfc3339(), event_json],
        )?;
        Ok(JobEventEnvelope {
            job_id,
            seq: next_seq as u64,
            timestamp: ts,
            event: event.clone(),
        })
    }

    pub fn events_since(&self, job_id: Uuid, last_seen_seq: u64) -> Result<Vec<JobEventEnvelope>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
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
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO quota_usage (provider, model, requests, tokens, recorded_at)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                provider,
                model.unwrap_or(""),
                requests as i64,
                tokens as i64,
                Utc::now().to_rfc3339()
            ],
        )?;
        Ok(())
    }

    pub fn window_usage_since(&self, provider: &str, since: DateTime<Utc>) -> Result<(u64, u64)> {
        let conn = self.conn.lock().unwrap();
        let row: (i64, i64) = conn.query_row(
            "SELECT COALESCE(SUM(requests), 0), COALESCE(SUM(tokens), 0)
             FROM quota_usage WHERE provider = ?1 AND recorded_at >= ?2",
            params![provider, since.to_rfc3339()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        Ok((row.0 as u64, row.1 as u64))
    }

    pub fn model_usage_since(
        &self,
        provider: &str,
        since: DateTime<Utc>,
    ) -> Result<Vec<(String, u64, u64)>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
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
            .create_job(job_id, "ws1", "agy", &cid, "Refactor transport layer cleanly")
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
        store.update_job_status(job_id, JobStatus::Completed).unwrap();

        let list = store.list_conversations("ws1").unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, cid);
        assert_eq!(list[0].message_count, 1);

        let (ws, adapter, turns) = store.load_conversation(&cid).unwrap().unwrap();
        assert_eq!(ws, "ws1");
        assert_eq!(adapter, "agy");
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0].output, "Done refactoring.");
        assert_eq!(
            store.get_conversation_external_id(&cid).unwrap().as_deref(),
            Some("ext-conv-42")
        );

        assert_eq!(
            store.rename_conversation(&cid, "Renamed chat title").unwrap().as_deref(),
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
