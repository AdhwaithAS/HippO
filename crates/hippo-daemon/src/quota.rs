use crate::{
    config::{resolve_agy_bin, HostConfig, QuotaBudgetConfig},
    runner::kill_process_tree,
    store::Store,
};
use chrono::{DateTime, Duration, Utc};
use directories::BaseDirs;
use hippo_proto::{QuotaConfidence, QuotaStatus};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    process::Command,
    sync::broadcast,
};
use tracing::debug;

#[derive(Debug, Clone, PartialEq)]
pub struct AgyUsageBucket {
    pub id: String,
    pub group_name: String,
    pub models_summary: String,
    pub window: String,
    pub remaining_percent: f32,
    pub reset_at: Option<DateTime<Utc>>,
    pub bucket_description: Option<String>,
}

#[derive(Debug, Default)]
struct AgyUsageCache {
    buckets: Vec<AgyUsageBucket>,
    fetched_at: Option<DateTime<Utc>>,
    refreshing: bool,
}

#[derive(Debug, Clone)]
struct ObservedLimit {
    remaining_percent: Option<f32>,
    reset_at: Option<DateTime<Utc>>,
    confidence: QuotaConfidence,
    note: String,
}

#[derive(Debug, Default)]
struct LocalProviderStats {
    requests_in_window: u64,
    tokens_in_window: u64,
    exact_used_pct: Option<f32>,
    exact_reset_at: Option<DateTime<Utc>>,
    source_note: Option<String>,
}

struct ProviderMeta {
    id: &'static str,
    display_name: &'static str,
    default_window_hours: i64,
}

const PROVIDERS: &[ProviderMeta] = &[
    ProviderMeta {
        id: "agy",
        display_name: "Antigravity CLI",
        default_window_hours: 5,
    },
    ProviderMeta {
        id: "claude",
        display_name: "Claude Code",
        default_window_hours: 5,
    },
    ProviderMeta {
        id: "codex",
        display_name: "OpenAI Codex",
        default_window_hours: 5,
    },
];

#[derive(Clone)]
pub struct QuotaManager {
    store: Store,
    home_override: Option<PathBuf>,
    observed: Arc<Mutex<HashMap<String, ObservedLimit>>>,
    agy_cache: Arc<Mutex<AgyUsageCache>>,
    quota_tx: broadcast::Sender<Vec<QuotaStatus>>,
}

impl QuotaManager {
    pub fn new(store: Store) -> Self {
        let (quota_tx, _) = broadcast::channel(32);
        Self {
            store,
            home_override: None,
            observed: Arc::new(Mutex::new(HashMap::new())),
            agy_cache: Arc::new(Mutex::new(AgyUsageCache::default())),
            quota_tx,
        }
    }

    #[cfg(test)]
    pub fn with_home(store: Store, home_dir: PathBuf) -> Self {
        let (quota_tx, _) = broadcast::channel(32);
        Self {
            store,
            home_override: Some(home_dir),
            observed: Arc::new(Mutex::new(HashMap::new())),
            agy_cache: Arc::new(Mutex::new(AgyUsageCache::default())),
            quota_tx,
        }
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Vec<QuotaStatus>> {
        self.quota_tx.subscribe()
    }

    /// Kicks off an async `agy -p "/usage" --output-format json` fetch if the cached data
    /// is missing or older than 30s, broadcasting an updated `QuotasSnapshot` when ready.
    pub fn trigger_agy_refresh_if_stale(&self, cfg: HostConfig) {
        if self.home_override.is_some() {
            return;
        }
        let now = Utc::now();
        {
            let mut cache = self.agy_cache.lock().unwrap();
            if cache.refreshing {
                return;
            }
            if let Some(ts) = cache.fetched_at {
                if (now - ts) < Duration::seconds(30) {
                    return;
                }
            }
            cache.refreshing = true;
        }

        let mgr = self.clone();
        tokio::spawn(async move {
            let bin = resolve_agy_bin(cfg.agy_bin.as_deref());
            let fetched = fetch_agy_usage_once(&bin).await;
            let updated = {
                let mut cache = mgr.agy_cache.lock().unwrap();
                cache.refreshing = false;
                if let Some(buckets) = fetched {
                    cache.buckets = buckets;
                    cache.fetched_at = Some(Utc::now());
                    true
                } else {
                    false
                }
            };
            if updated {
                let snap = mgr.snapshot(&cfg, &HashMap::new());
                let _ = mgr.quota_tx.send(snap);
            }
        });
    }

    fn home_dir(&self) -> Option<PathBuf> {
        self.home_override
            .clone()
            .or_else(|| BaseDirs::new().map(|b| b.home_dir().to_path_buf()))
    }

    pub fn record_completion(
        &self,
        provider: &str,
        model: Option<&str>,
        input_tokens: Option<u64>,
        output_tokens: Option<u64>,
    ) {
        let total_tokens = input_tokens.unwrap_or(0) + output_tokens.unwrap_or(0);
        let _ = self
            .store
            .record_quota_usage(provider, model, 1, total_tokens);
    }

    pub fn observe_rate_limit(&self, key: &str, reset_at: Option<DateTime<Utc>>, note: String) {
        let window_hours = PROVIDERS
            .iter()
            .find(|p| p.id == key)
            .map(|p| p.default_window_hours)
            .unwrap_or(5);
        let fallback_reset = reset_at.unwrap_or_else(|| Utc::now() + Duration::hours(window_hours));
        self.observed.lock().unwrap().insert(
            key.to_string(),
            ObservedLimit {
                remaining_percent: Some(0.0),
                reset_at: Some(fallback_reset),
                confidence: QuotaConfidence::Observed,
                note,
            },
        );
    }

    /// Returns only real usage, observed rate limits, or user-configured budgets (including per-model).
    pub fn snapshot(
        &self,
        cfg: &HostConfig,
        _installed_clis: &HashMap<String, bool>,
    ) -> Vec<QuotaStatus> {
        let now = Utc::now();
        let home = self.home_dir();
        let (agy_buckets, agy_refreshing) = {
            let cache = self.agy_cache.lock().unwrap();
            (cache.buckets.clone(), cache.refreshing)
        };
        let has_live_agy = !agy_buckets.is_empty();
        let mut obs_guard = self.observed.lock().unwrap();
        let mut out = Vec::new();
        let mut emitted_keys: HashSet<String> = HashSet::new();

        // Emit exact Antigravity group + window quotas (Gemini 5h/weekly & Claude/GPT 5h/weekly).
        if has_live_agy {
            let usage_5h = self
                .store
                .model_usage_since("agy", now - Duration::hours(5))
                .unwrap_or_default();
            let usage_weekly = self
                .store
                .model_usage_since("agy", now - Duration::days(7))
                .unwrap_or_default();

            for bucket in &agy_buckets {
                let is_gemini_group = bucket.id.starts_with("gemini")
                    || bucket.group_name.to_lowercase().contains("gemini");
                let usage_list = if bucket.window == "weekly" {
                    &usage_weekly
                } else {
                    &usage_5h
                };
                let (grp_reqs, grp_tokens) = usage_list
                    .iter()
                    .filter(|(m, _, _)| m.to_lowercase().contains("gemini") == is_gemini_group)
                    .fold((0u64, 0u64), |(r_acc, t_acc), (_, r, t)| {
                        (r_acc + r, t_acc + t)
                    });

                let key = format!("agy:{}", bucket.id);
                emitted_keys.insert(key.clone());

                let group_label = if is_gemini_group {
                    "Antigravity Gemini"
                } else if bucket.group_name.to_lowercase().contains("claude") {
                    "Antigravity Claude / GPT"
                } else {
                    bucket.group_name.as_str()
                };
                let window_label = match bucket.window.as_str() {
                    "5h" => "5h Limit",
                    "weekly" => "Weekly Limit",
                    other if !other.is_empty() => other,
                    _ => "Quota",
                };
                let display_name = format!("{group_label} • {window_label}");
                let note = if !bucket.models_summary.is_empty() {
                    format!("{} • Live via agy /usage", bucket.models_summary)
                } else if let Some(desc) = &bucket.bucket_description {
                    desc.clone()
                } else {
                    "Live via agy /usage".into()
                };

                out.push(QuotaStatus {
                    provider: key,
                    display_name,
                    remaining_percent: Some(bucket.remaining_percent),
                    used_requests_window: grp_reqs,
                    estimated_tokens_window: grp_tokens,
                    reset_at: bucket.reset_at,
                    confidence: QuotaConfidence::Exact,
                    source_note: note,
                });
            }
        }

        for meta in PROVIDERS {
            let budget: Option<&QuotaBudgetConfig> = cfg.quota_budgets.get(meta.id);
            let window_hours = budget
                .map(|b| b.window_hours.max(1))
                .unwrap_or(meta.default_window_hours);
            let since = now - Duration::hours(window_hours);

            let (hippo_reqs, hippo_tokens) = self
                .store
                .window_usage_since(meta.id, since)
                .unwrap_or((0, 0));

            let local = match (meta.id, home.as_deref()) {
                ("codex", Some(h)) => read_codex_sessions(h, since, now),
                ("claude", Some(h)) => read_claude_sessions(h, since),
                _ => LocalProviderStats::default(),
            };

            let active_obs = obs_guard.get(meta.id).and_then(|obs| {
                if obs.reset_at.map(|t| t > now).unwrap_or(false) {
                    Some(obs.clone())
                } else {
                    None
                }
            });
            if active_obs.is_none() {
                obs_guard.remove(meta.id);
            }

            let total_reqs = local.requests_in_window.max(hippo_reqs);
            let total_tokens = local.tokens_in_window.max(hippo_tokens);

            if meta.id == "agy" && has_live_agy && active_obs.is_none() && budget.is_none() {
                // Live per-group 5h/weekly Antigravity cards are already emitted above.
            } else if let Some(obs) = active_obs {
                emitted_keys.insert(meta.id.into());
                out.push(QuotaStatus {
                    provider: meta.id.into(),
                    display_name: meta.display_name.into(),
                    remaining_percent: obs.remaining_percent,
                    used_requests_window: total_reqs,
                    estimated_tokens_window: total_tokens,
                    reset_at: obs.reset_at,
                    confidence: obs.confidence,
                    source_note: obs.note,
                });
            } else if let (Some(used_pct), Some(reset_at)) =
                (local.exact_used_pct, local.exact_reset_at)
            {
                emitted_keys.insert(meta.id.into());
                out.push(QuotaStatus {
                    provider: meta.id.into(),
                    display_name: meta.display_name.into(),
                    remaining_percent: Some((100.0 - used_pct).clamp(0.0, 100.0)),
                    used_requests_window: total_reqs,
                    estimated_tokens_window: total_tokens,
                    reset_at: Some(reset_at),
                    confidence: QuotaConfidence::Exact,
                    source_note: local
                        .source_note
                        .unwrap_or_else(|| "Live limit from local session".into()),
                });
            } else if let Some(b) = budget {
                emitted_keys.insert(meta.id.into());
                out.push(build_budget_status(
                    meta.id,
                    meta.display_name,
                    b,
                    total_reqs,
                    total_tokens,
                    now,
                ));
            } else if total_reqs > 0 || total_tokens > 0 {
                emitted_keys.insert(meta.id.into());
                let note = local.source_note.unwrap_or_else(|| {
                    format!("{total_reqs} Hippo reqs in {window_hours}h window")
                });
                out.push(QuotaStatus {
                    provider: meta.id.into(),
                    display_name: meta.display_name.into(),
                    remaining_percent: None,
                    used_requests_window: total_reqs,
                    estimated_tokens_window: total_tokens,
                    reset_at: None,
                    confidence: QuotaConfidence::LocalUsage,
                    source_note: note,
                });
            }

            // Emit per-model breakdown (observed limits, custom budgets, or fallback local usage when /usage isn't loaded).
            let per_model = self
                .store
                .model_usage_since(meta.id, since)
                .unwrap_or_default();
            for (model_id, m_reqs, m_tokens) in per_model {
                let key = format!("{}:{model_id}", meta.id);
                let display = format!("{} • {model_id}", meta.display_name);

                if let Some(obs) = obs_guard.get(&key).filter(|o| o.reset_at.map(|t| t > now).unwrap_or(false)) {
                    emitted_keys.insert(key.clone());
                    out.push(QuotaStatus {
                        provider: key,
                        display_name: display,
                        remaining_percent: obs.remaining_percent,
                        used_requests_window: m_reqs,
                        estimated_tokens_window: m_tokens,
                        reset_at: obs.reset_at,
                        confidence: obs.confidence,
                        source_note: obs.note.clone(),
                    });
                } else if let Some(mb) = cfg.quota_budgets.get(&key) {
                    emitted_keys.insert(key.clone());
                    out.push(build_budget_status(&key, &display, mb, m_reqs, m_tokens, now));
                } else if !(meta.id == "agy" && has_live_agy) {
                    emitted_keys.insert(key.clone());
                    let note = if meta.id == "agy" && agy_refreshing {
                        format!("{m_reqs} Hippo reqs in {window_hours}h window (fetching agy /usage...)")
                    } else if meta.id == "agy" {
                        format!("{m_reqs} Hippo reqs in {window_hours}h window (pull to refresh agy /usage)")
                    } else {
                        format!("{m_reqs} Hippo reqs in {window_hours}h window")
                    };
                    out.push(QuotaStatus {
                        provider: key,
                        display_name: display,
                        remaining_percent: None,
                        used_requests_window: m_reqs,
                        estimated_tokens_window: m_tokens,
                        reset_at: None,
                        confidence: QuotaConfidence::LocalUsage,
                        source_note: note,
                    });
                }
            }
        }

        // Emit any user-configured per-model budgets that haven't been used yet in this window.
        for (key, b) in &cfg.quota_budgets {
            if emitted_keys.contains(key) {
                continue;
            }
            if let Some((prov, model_id)) = key.split_once(':') {
                let prov_name = PROVIDERS
                    .iter()
                    .find(|p| p.id == prov)
                    .map(|p| p.display_name)
                    .unwrap_or(prov);
                let display = format!("{prov_name} • {model_id}");
                out.push(build_budget_status(key, &display, b, 0, 0, now));
            }
        }

        out
    }
}

fn build_budget_status(
    provider_key: &str,
    display_name: &str,
    b: &QuotaBudgetConfig,
    used_reqs: u64,
    used_tokens: u64,
    now: DateTime<Utc>,
) -> QuotaStatus {
    let max_reqs = b.max_requests.max(1);
    let used_pct = (used_reqs as f32 / max_reqs as f32) * 100.0;
    let rem = (100.0 - used_pct).clamp(0.0, 100.0);
    let reset_at = if b.window_hours == 1 {
        next_hour_boundary(now)
    } else {
        now + Duration::hours(b.window_hours)
    };
    QuotaStatus {
        provider: provider_key.into(),
        display_name: display_name.into(),
        remaining_percent: Some(rem),
        used_requests_window: used_reqs,
        estimated_tokens_window: used_tokens,
        reset_at: Some(reset_at),
        confidence: QuotaConfidence::Configured,
        source_note: format!(
            "User limit: {}/{} requests in {}h window",
            used_reqs, max_reqs, b.window_hours
        ),
    }
}

fn read_codex_sessions(home: &Path, since: DateTime<Utc>, now: DateTime<Utc>) -> LocalProviderStats {
    let root = home.join(".codex").join("sessions");
    if !root.exists() {
        return LocalProviderStats::default();
    }
    let mut files = Vec::new();
    collect_files_with_ext(&root, "jsonl", &mut files);
    if files.is_empty() {
        return LocalProviderStats::default();
    }
    files.sort();

    let mut stats = LocalProviderStats::default();

    for path in files.iter().rev().take(5) {
        let Ok(raw) = fs::read_to_string(path) else {
            continue;
        };
        let mut file_recent = false;
        let mut file_tokens: u64 = 0;

        for line in raw.lines() {
            let Ok(val) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            if let Some(ts_str) = val.get("timestamp").and_then(|v| v.as_str()) {
                if let Ok(ts) = DateTime::parse_from_rfc3339(ts_str) {
                    if ts.with_timezone(&Utc) >= since {
                        file_recent = true;
                    }
                }
            }

            if val.get("type").and_then(|v| v.as_str()) == Some("event_msg") {
                if let Some(payload) = val.get("payload") {
                    if payload.get("type").and_then(|v| v.as_str()) == Some("token_count") {
                        if let Some(tot) = payload
                            .pointer("/info/total_token_usage/total_tokens")
                            .and_then(|v| v.as_u64())
                        {
                            file_tokens = file_tokens.max(tot);
                        }
                        if let Some(primary) = payload.pointer("/rate_limits/primary") {
                            let used_pct = primary
                                .get("used_percent")
                                .and_then(|v| v.as_f64())
                                .map(|f| f as f32);
                            let resets_at = primary
                                .get("resets_at")
                                .and_then(|v| v.as_i64())
                                .and_then(|s| DateTime::from_timestamp(s, 0));
                            if let (Some(u), Some(r)) = (used_pct, resets_at) {
                                if r > now && stats.exact_reset_at.is_none() {
                                    stats.exact_used_pct = Some(u);
                                    stats.exact_reset_at = Some(r);
                                    stats.source_note =
                                        Some("Live limit from ~/.codex/sessions".into());
                                }
                            }
                        }
                    }
                }
            }
        }

        if file_recent {
            stats.requests_in_window += 1;
            stats.tokens_in_window += file_tokens;
        }
    }

    if stats.source_note.is_none() && (stats.requests_in_window > 0 || stats.tokens_in_window > 0) {
        stats.source_note = Some("Read from local ~/.codex/sessions logs".into());
    }
    stats
}

fn read_claude_sessions(home: &Path, since: DateTime<Utc>) -> LocalProviderStats {
    let root = home.join(".claude").join("projects");
    if !root.exists() {
        return LocalProviderStats::default();
    }
    let mut files = Vec::new();
    collect_files_with_ext(&root, "jsonl", &mut files);
    if files.is_empty() {
        return LocalProviderStats::default();
    }

    let mut stats = LocalProviderStats::default();
    let mut seen_ids: HashSet<String> = HashSet::new();

    for path in files {
        let Ok(meta) = fs::metadata(&path) else { continue };
        if let Ok(modified) = meta.modified() {
            let mod_dt: DateTime<Utc> = modified.into();
            if mod_dt < since {
                continue;
            }
        }
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };

        for line in raw.lines() {
            let Ok(val) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            let ts_ok = val
                .get("timestamp")
                .and_then(|v| v.as_str())
                .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.with_timezone(&Utc) >= since)
                .unwrap_or(false);
            if !ts_ok {
                continue;
            }

            let Some(usage) = val.pointer("/message/usage") else {
                continue;
            };
            let msg_id = val
                .get("requestId")
                .or_else(|| val.pointer("/message/id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if !msg_id.is_empty() && !seen_ids.insert(msg_id.to_string()) {
                continue;
            }

            let input_t = usage.get("input_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
            let output_t = usage.get("output_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
            let cache_c = usage
                .get("cache_creation_input_tokens")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            let cache_r = usage
                .get("cache_read_input_tokens")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);

            stats.requests_in_window += 1;
            stats.tokens_in_window += input_t + output_t + cache_c + cache_r;
        }
    }

    if stats.requests_in_window > 0 || stats.tokens_in_window > 0 {
        stats.source_note =
            Some("Read from local ~/.claude/projects logs (no limit configured)".into());
    }
    stats
}

fn collect_files_with_ext(dir: &Path, ext: &str, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    for item in entries.flatten() {
        let p = item.path();
        if p.is_dir() {
            collect_files_with_ext(&p, ext, out);
        } else if p.extension().and_then(|e| e.to_str()) == Some(ext) {
            out.push(p);
        }
    }
}

fn next_hour_boundary(now: DateTime<Utc>) -> DateTime<Utc> {
    let ts = now.timestamp();
    let next = ((ts / 3600) + 1) * 3600;
    DateTime::from_timestamp(next, 0).unwrap_or(now + Duration::hours(1))
}

/// Executes `agy -p "/usage" --output-format json` and returns once the usage JSON line arrives.
async fn fetch_agy_usage_once(agy_bin: &str) -> Option<Vec<AgyUsageBucket>> {
    let mut cmd = Command::new(agy_bin);
    cmd.args(["-p", "/usage", "--output-format", "json"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    #[cfg(unix)]
    cmd.process_group(0);

    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            debug!("unable to run '{}' for /usage: {}", agy_bin, e);
            return None;
        }
    };
    let pid = child.id();
    let stdout = child.stdout.take()?;
    let mut lines = BufReader::new(stdout).lines();

    let res = tokio::time::timeout(std::time::Duration::from_secs(20), async {
        while let Ok(Some(line)) = lines.next_line().await {
            if let Some(buckets) = parse_agy_usage_json(&line) {
                return Some(buckets);
            }
        }
        None
    })
    .await
    .ok()
    .flatten();

    kill_process_tree(pid);
    let _ = child.kill().await;
    res
}

pub fn parse_agy_usage_json(raw: &str) -> Option<Vec<AgyUsageBucket>> {
    let trimmed = raw.trim();
    let json_start = trimmed.find('{')?;
    let val: Value = serde_json::from_str(&trimmed[json_start..]).ok()?;
    if val.pointer("/command/name").and_then(|v| v.as_str()) != Some("usage") {
        return None;
    }
    let groups = val.pointer("/command/data/groups")?.as_array()?;
    let mut out = Vec::new();
    for g in groups {
        let group_name = g.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let raw_desc = g.get("description").and_then(|v| v.as_str()).unwrap_or("");
        let models_summary = raw_desc
            .strip_prefix("Models within this group: ")
            .unwrap_or(raw_desc)
            .to_string();
        let Some(buckets) = g.get("buckets").and_then(|v| v.as_array()) else {
            continue;
        };
        for b in buckets {
            let Some(id) = b.get("id").and_then(|v| v.as_str()) else {
                continue;
            };
            let Some(frac) = b.get("remaining_fraction").and_then(|v| v.as_f64()) else {
                continue;
            };
            let window = b.get("window").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let reset_at = b
                .get("reset_time")
                .and_then(|v| v.as_str())
                .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.with_timezone(&Utc));
            let bucket_description = b
                .get("description")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .map(ToString::to_string);
            out.push(AgyUsageBucket {
                id: id.to_string(),
                group_name: group_name.clone(),
                models_summary: models_summary.clone(),
                window,
                remaining_percent: ((frac * 100.0) as f32).clamp(0.0, 100.0),
                reset_at,
                bucket_description,
            });
        }
    }
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{load_or_init_host_config, HippoPaths};

    #[test]
    fn hides_unconfigured_providers_even_when_installed() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();
        let mgr = QuotaManager::with_home(store, dir.path().join("empty_home"));

        let mut installed = HashMap::new();
        installed.insert("agy".into(), true);
        let empty = mgr.snapshot(&cfg, &installed);
        assert!(empty.is_empty());
    }

    #[test]
    fn tracks_per_model_usage_and_codex_exact_limits() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();

        let home = dir.path().join("home");
        let sess_dir = home.join(".codex/sessions/2026/11/27");
        fs::create_dir_all(&sess_dir).unwrap();
        let future_reset = (Utc::now() + Duration::hours(2)).timestamp();
        let now_iso = Utc::now().to_rfc3339();
        let line = serde_json::json!({
            "timestamp": now_iso,
            "type": "event_msg",
            "payload": {
                "type": "token_count",
                "info": { "total_token_usage": { "total_tokens": 1234 } },
                "rate_limits": {
                    "primary": { "used_percent": 25.0, "resets_at": future_reset }
                }
            }
        });
        fs::write(sess_dir.join("rollout-1.jsonl"), format!("{line}\n")).unwrap();

        let mgr = QuotaManager::with_home(store, home);
        mgr.record_completion("agy", Some("Gemini 4 Hydrogen (High)"), Some(100), Some(50));

        let snap = mgr.snapshot(&cfg, &HashMap::new());
        let codex = snap.iter().find(|q| q.provider == "codex").unwrap();
        assert_eq!(codex.confidence, QuotaConfidence::Exact);
        assert_eq!(codex.remaining_percent, Some(75.0));

        let model_q = snap
            .iter()
            .find(|q| q.provider == "agy:Gemini 4 Hydrogen (High)")
            .unwrap();
        assert_eq!(model_q.used_requests_window, 1);
        assert_eq!(model_q.estimated_tokens_window, 150);

        // Once live agy /usage buckets arrive, Antigravity displays group 5h + weekly quotas.
        let usage_json = r#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Hydrogen, Gemini 3.8 Flash","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.75,"reset_time":"2026-12-04T13:56:49Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.02,"reset_time":"2026-11-27T18:56:49Z"}]},{"name":"Claude and GPT models","description":"Models within this group: Claude Sonnet 4.6, Claude Opus 4.6, GPT-OSS 120B","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":1.0,"reset_time":"2026-12-04T17:50:33Z"},{"id":"3p-5h","window":"5h","remaining_fraction":1.0,"reset_time":"2026-11-27T22:50:33Z"}]}]}}}"#;
        let parsed = parse_agy_usage_json(usage_json).unwrap();
        {
            let mut cache = mgr.agy_cache.lock().unwrap();
            cache.buckets = parsed;
            cache.fetched_at = Some(Utc::now());
        }
        let live_snap = mgr.snapshot(&cfg, &HashMap::new());
        let gem_5h = live_snap.iter().find(|q| q.provider == "agy:gemini-5h").unwrap();
        assert_eq!(gem_5h.confidence, QuotaConfidence::Exact);
        assert!((gem_5h.remaining_percent.unwrap() - 2.0).abs() < 0.01);
        assert_eq!(gem_5h.used_requests_window, 1);
        assert_eq!(gem_5h.display_name, "Antigravity Gemini • 5h Limit");

        let claude_wk = live_snap
            .iter()
            .find(|q| q.provider == "agy:3p-weekly")
            .unwrap();
        assert_eq!(claude_wk.display_name, "Antigravity Claude / GPT • Weekly Limit");
        assert_eq!(claude_wk.remaining_percent, Some(100.0));
    }
}
