use crate::{agy_history, opencode_history, store::Store};
use hippo_proto::HostMessage;
use rusqlite::{Connection, OpenFlags};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::sync::broadcast;

#[derive(Debug, Default)]
pub struct DesktopActivityTracker {
    agy_initialized: bool,
    agy_running: HashMap<String, String>,
    oc_initialized: bool,
    oc_last_idle_ms: i64,
}

impl DesktopActivityTracker {
    pub fn poll_once(
        &mut self,
        store: &Store,
        agy_db_path: Option<&Path>,
        oc_db_path: Option<&Path>,
    ) -> Vec<HostMessage> {
        let mut events = Vec::new();
        if let Some(p) = agy_db_path {
            events.extend(self.poll_agy(store, p));
        }
        if let Some(p) = oc_db_path {
            events.extend(self.poll_opencode(store, p));
        }
        events
    }

    fn poll_agy(&mut self, store: &Store, db_path: &Path) -> Vec<HostMessage> {
        let Some(conn) = open_readonly(db_path) else {
            return Vec::new();
        };
        let Ok(mut stmt) = conn.prepare(
            "SELECT conversation_id, title, preview, status, not_fully_idle
             FROM conversation_summaries
             ORDER BY last_modified_time DESC
             LIMIT 30",
        ) else {
            return Vec::new();
        };
        let Ok(rows) = stmt.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, i64>(4)?,
            ))
        }) else {
            return Vec::new();
        };

        let mut now_running = HashMap::new();
        let mut latest_titles = HashMap::new();
        for (cid, raw_title, preview, status, not_idle) in rows.flatten() {
            let title = pick_title(&raw_title, &preview, "Antigravity task");
            latest_titles.insert(cid.clone(), title.clone());
            let is_running = not_idle != 0 || status == "CASCADE_RUN_STATUS_RUNNING";
            if is_running {
                now_running.insert(cid, title);
            }
        }

        if !self.agy_initialized {
            self.agy_initialized = true;
            self.agy_running = now_running;
            return Vec::new();
        }

        let mut finished = Vec::new();
        for (cid, old_title) in &self.agy_running {
            if !now_running.contains_key(cid) {
                if store.was_external_session_active_recently(cid, 15) {
                    continue;
                }
                let title = latest_titles
                    .get(cid)
                    .cloned()
                    .unwrap_or_else(|| old_title.clone());
                finished.push(HostMessage::DesktopTaskFinished {
                    adapter: "agy".to_string(),
                    conversation_id: format!("{}{}", agy_history::AGY_IDE_CONV_PREFIX, cid),
                    title,
                    outcome: "completed".to_string(),
                });
            }
        }
        self.agy_running = now_running;
        finished
    }

    fn poll_opencode(&mut self, store: &Store, db_path: &Path) -> Vec<HostMessage> {
        let Some(conn) = open_readonly(db_path) else {
            return Vec::new();
        };

        if !self.oc_initialized {
            let max_idle: i64 = conn
                .query_row(
                    "SELECT COALESCE(MAX(time_idle), 0) FROM session_v2",
                    [],
                    |r| r.get(0),
                )
                .unwrap_or(0);
            self.oc_initialized = true;
            self.oc_last_idle_ms = max_idle;
            return Vec::new();
        }

        let Ok(mut stmt) = conn.prepare(
            "SELECT id, COALESCE(title, ''), COALESCE(time_busy, 0), COALESCE(time_idle, 0), COALESCE(idle_outcome, 'succeeded')
             FROM session_v2
             WHERE time_idle > ?1 AND time_idle >= COALESCE(time_busy, 0)
             ORDER BY time_idle ASC
             LIMIT 20",
        ) else {
            return Vec::new();
        };
        let Ok(rows) = stmt.query_map([self.oc_last_idle_ms], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, String>(4)?,
            ))
        }) else {
            return Vec::new();
        };

        let mut finished = Vec::new();
        for (sid, raw_title, _busy_ms, idle_ms, outcome) in rows.flatten() {
            if idle_ms > self.oc_last_idle_ms {
                self.oc_last_idle_ms = idle_ms;
            }
            if store.was_external_session_active_recently(&sid, 15) {
                continue;
            }
            let title = {
                let t = raw_title.trim();
                if t.is_empty() {
                    "OpenCode task".to_string()
                } else {
                    t.chars().take(120).collect()
                }
            };
            finished.push(HostMessage::DesktopTaskFinished {
                adapter: "opencode".to_string(),
                conversation_id: format!("{}{}", opencode_history::OPENCODE_SYS_CONV_PREFIX, sid),
                title,
                outcome,
            });
        }
        finished
    }
}

pub fn spawn_desktop_task_watcher(
    store: Store,
    tx: broadcast::Sender<HostMessage>,
) -> tokio::task::JoinHandle<()> {
    let agy_db: Option<PathBuf> = agy_history::default_summaries_db_path();
    let oc_db: Option<PathBuf> = opencode_history::default_opencode_db_path();

    tokio::spawn(async move {
        let mut tracker = DesktopActivityTracker::default();
        let mut interval = tokio::time::interval(Duration::from_secs(4));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

        loop {
            interval.tick().await;
            if tx.receiver_count() == 0 {
                continue;
            }
            let store_clone = store.clone();
            let agy_clone = agy_db.clone();
            let oc_clone = oc_db.clone();
            let (next_tracker, events) = tokio::task::spawn_blocking(move || {
                let mut t = tracker;
                let evs = t.poll_once(&store_clone, agy_clone.as_deref(), oc_clone.as_deref());
                (t, evs)
            })
            .await
            .unwrap_or_default();
            tracker = next_tracker;
            for ev in events {
                let _ = tx.send(ev);
            }
        }
    })
}

fn open_readonly(db_path: &Path) -> Option<Connection> {
    if !db_path.exists() {
        return None;
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(db_path, flags).ok()?;
    let _ = conn.busy_timeout(Duration::from_millis(200));
    Some(conn)
}

fn pick_title(raw_title: &str, preview: &str, fallback: &str) -> String {
    let t = raw_title.trim();
    if !t.is_empty() {
        return t.chars().take(120).collect();
    }
    let p = preview.trim();
    if !p.is_empty() {
        return p
            .lines()
            .next()
            .unwrap_or("")
            .trim()
            .chars()
            .take(120)
            .collect();
    }
    fallback.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::HippoPaths;

    #[test]
    fn detects_desktop_agy_and_opencode_task_completions() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();

        let agy_db = dir.path().join("conversation_summaries.db");
        let agy_conn = Connection::open(&agy_db).unwrap();
        agy_conn
            .execute_batch(
                "CREATE TABLE conversation_summaries (
                    conversation_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL DEFAULT '',
                    preview TEXT NOT NULL DEFAULT '',
                    status TEXT NOT NULL DEFAULT '',
                    not_fully_idle INTEGER NOT NULL DEFAULT 0,
                    last_modified_time DATETIME NOT NULL
                );",
            )
            .unwrap();
        agy_conn
            .execute(
                "INSERT INTO conversation_summaries VALUES ('c1', 'Build feature', 'Build feature', 'CASCADE_RUN_STATUS_RUNNING', 1, '2026-12-01 09:00:00')",
                [],
            )
            .unwrap();

        let oc_db = dir.path().join("opencode.db");
        let oc_conn = Connection::open(&oc_db).unwrap();
        oc_conn
            .execute_batch(
                "CREATE TABLE session_v2 (
                    id TEXT PRIMARY KEY,
                    title TEXT,
                    time_busy INTEGER,
                    time_idle INTEGER,
                    idle_outcome TEXT
                );",
            )
            .unwrap();
        oc_conn
            .execute(
                "INSERT INTO session_v2 VALUES ('s1', 'Old task', 1000, 1005, 'succeeded')",
                [],
            )
            .unwrap();

        let mut tracker = DesktopActivityTracker::default();
        // Initial baseline poll emits nothing.
        assert!(tracker
            .poll_once(&store, Some(&agy_db), Some(&oc_db))
            .is_empty());

        // Antigravity finishes + OpenCode completes a new turn.
        agy_conn
            .execute(
                "UPDATE conversation_summaries SET status = 'CASCADE_RUN_STATUS_IDLE', not_fully_idle = 0 WHERE conversation_id = 'c1'",
                [],
            )
            .unwrap();
        oc_conn
            .execute(
                "INSERT INTO session_v2 VALUES ('s2', 'Fix auth', 2000, 2050, 'succeeded')",
                [],
            )
            .unwrap();

        let events = tracker.poll_once(&store, Some(&agy_db), Some(&oc_db));
        assert_eq!(events.len(), 2);
        assert!(matches!(
            &events[0],
            HostMessage::DesktopTaskFinished { adapter, title, .. }
            if adapter == "agy" && title == "Build feature"
        ));
        assert!(matches!(
            &events[1],
            HostMessage::DesktopTaskFinished { adapter, title, outcome, .. }
            if adapter == "opencode" && title == "Fix auth" && outcome == "succeeded"
        ));
    }
}
