use crate::{
    config::{resolve_agy_bin, HostConfig, QuotaBudgetConfig},
    runner::kill_process_tree,
    store::Store,
};
use chrono::{DateTime, Duration, NaiveDate, Utc};
use directories::BaseDirs;
use hippo_proto::{QuotaConfidence, QuotaStatus};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File},
    io::{BufRead, BufReader, Seek, SeekFrom},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::SystemTime,
};
use tokio::{
    io::{AsyncBufReadExt, BufReader as AsyncBufReader},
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
    per_model: HashMap<String, (u64, u64)>,
    exact_used_pct: Option<f32>,
    exact_reset_at: Option<DateTime<Utc>>,
    source_note: Option<String>,
}

struct ClaudeRateWindow {
    id: &'static str,
    display_name: &'static str,
    remaining_percent: f32,
    reset_at: Option<DateTime<Utc>>,
    window_hours: i64,
}

#[derive(Debug, Clone)]
struct ClaudeEntry {
    ts: DateTime<Utc>,
    dedup_id: String,
    tokens: u64,
}

#[derive(Debug, Clone)]
struct CachedClaudeFile {
    modified: SystemTime,
    len: u64,
    offset: u64,
    entries: Vec<ClaudeEntry>,
}

#[derive(Debug, Clone)]
struct CachedCodexFile {
    modified: SystemTime,
    len: u64,
    offset: u64,
    latest_ts: Option<DateTime<Utc>>,
    max_tokens: u64,
    exact_used_pct: Option<f32>,
    exact_reset_at: Option<DateTime<Utc>>,
}

#[derive(Default)]
struct SessionParseCache {
    claude: HashMap<PathBuf, CachedClaudeFile>,
    codex: HashMap<PathBuf, CachedCodexFile>,
}

#[derive(Deserialize)]
struct ClaudeLine<'a> {
    #[serde(default, borrow)]
    timestamp: Option<&'a str>,
    #[serde(default, rename = "requestId", borrow)]
    request_id: Option<&'a str>,
    #[serde(default)]
    message: Option<ClaudeMsg<'a>>,
}

#[derive(Deserialize)]
struct ClaudeMsg<'a> {
    #[serde(default, borrow)]
    id: Option<&'a str>,
    #[serde(default)]
    usage: Option<ClaudeUsage>,
}

#[derive(Deserialize)]
struct ClaudeUsage {
    #[serde(default)]
    input_tokens: u64,
    #[serde(default)]
    output_tokens: u64,
    #[serde(default)]
    cache_creation_input_tokens: u64,
    #[serde(default)]
    cache_read_input_tokens: u64,
}

#[derive(Deserialize)]
struct CodexLine<'a> {
    #[serde(default, borrow)]
    timestamp: Option<&'a str>,
    #[serde(default, rename = "type", borrow)]
    kind: Option<&'a str>,
    #[serde(default)]
    payload: Option<CodexPayload<'a>>,
}

#[derive(Deserialize)]
struct CodexPayload<'a> {
    #[serde(default, rename = "type", borrow)]
    kind: Option<&'a str>,
    #[serde(default)]
    info: Option<CodexInfo>,
    #[serde(default)]
    rate_limits: Option<CodexRateLimits>,
}

#[derive(Deserialize)]
struct CodexInfo {
    #[serde(default)]
    total_token_usage: Option<CodexTokenUsage>,
}

#[derive(Deserialize)]
struct CodexTokenUsage {
    #[serde(default)]
    total_tokens: u64,
}

#[derive(Deserialize)]
struct CodexRateLimits {
    #[serde(default)]
    primary: Option<CodexPrimaryLimit>,
}

#[derive(Deserialize)]
struct CodexPrimaryLimit {
    #[serde(default)]
    used_percent: Option<f64>,
    #[serde(default)]
    resets_at: Option<i64>,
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
        id: "claude-desktop",
        display_name: "Claude Desktop",
        default_window_hours: 5,
    },
    ProviderMeta {
        id: "codex",
        display_name: "OpenAI Codex",
        default_window_hours: 5,
    },
    ProviderMeta {
        id: "opencode",
        display_name: "OpenCode",
        default_window_hours: 5,
    },
];

#[derive(Clone)]
pub struct QuotaManager {
    store: Store,
    home_override: Option<PathBuf>,
    observed: Arc<Mutex<HashMap<String, ObservedLimit>>>,
    agy_cache: Arc<Mutex<AgyUsageCache>>,
    session_cache: Arc<Mutex<SessionParseCache>>,
    active_workspace_root: Arc<Mutex<Option<PathBuf>>>,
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
            session_cache: Arc::new(Mutex::new(SessionParseCache::default())),
            active_workspace_root: Arc::new(Mutex::new(None)),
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
            session_cache: Arc::new(Mutex::new(SessionParseCache::default())),
            active_workspace_root: Arc::new(Mutex::new(None)),
            quota_tx,
        }
    }

    pub fn set_active_workspace(&self, root: Option<PathBuf>) {
        let mut guard = self
            .active_workspace_root
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        *guard = root;
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Vec<QuotaStatus>> {
        self.quota_tx.subscribe()
    }

    /// Auto-configures Claude Code's official `statusLine` hook in `~/.claude/settings.json`
    /// if `~/.claude` exists and no custom `statusLine` is already configured.
    pub fn ensure_claude_statusline_hook(&self) {
        let Some(home) = self.home_dir() else {
            return;
        };
        if let Err(e) = install_claude_statusline_hook(&home) {
            tracing::debug!("skipped Claude statusLine hook auto-setup: {e}");
        }
    }

    /// Kicks off an async `agy -p "/usage" --output-format json` fetch if the cached data
    /// is missing or older than ~5 minutes, broadcasting an updated `QuotasSnapshot` when ready.
    pub fn trigger_agy_refresh_if_stale(&self, cfg: HostConfig) {
        if self.home_override.is_some() {
            return;
        }
        let now = Utc::now();
        {
            let mut cache = self.agy_cache.lock().unwrap_or_else(|e| e.into_inner());
            if cache.refreshing {
                return;
            }
            if let Some(ts) = cache.fetched_at {
                // Leave a 15s margin under 5m so 5-minute client polls aren't skipped due to CLI latency.
                if (now - ts) < Duration::seconds(285) {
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
                let mut cache = mgr.agy_cache.lock().unwrap_or_else(|e| e.into_inner());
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
                let snap_mgr = mgr.clone();
                let snap = tokio::task::spawn_blocking(move || snap_mgr.snapshot(&cfg))
                    .await
                    .ok();
                if let Some(s) = snap {
                    let _ = mgr.quota_tx.send(s);
                }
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
        if let Err(e) = self
            .store
            .record_quota_usage(provider, model, 1, total_tokens)
        {
            tracing::warn!("failed to record quota usage for {provider}: {e}");
        }
    }

    pub fn observe_rate_limit(&self, key: &str, reset_at: Option<DateTime<Utc>>, note: String) {
        let base_provider = key.split(':').next().unwrap_or(key);
        let window_hours = PROVIDERS
            .iter()
            .find(|p| p.id == base_provider)
            .map(|p| p.default_window_hours)
            .unwrap_or(5);
        let now = Utc::now();
        let live_reset = reset_at.or_else(|| self.find_live_reset_at(base_provider, key, now));
        let fallback_reset = live_reset.unwrap_or_else(|| now + Duration::hours(window_hours));
        self.observed
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(
                key.to_string(),
                ObservedLimit {
                    remaining_percent: Some(0.0),
                    reset_at: Some(fallback_reset),
                    confidence: QuotaConfidence::Observed,
                    note,
                },
            );
    }

    fn find_live_reset_at(
        &self,
        adapter: &str,
        key: &str,
        now: DateTime<Utc>,
    ) -> Option<DateTime<Utc>> {
        let model_lower = key
            .split_once(':')
            .map(|(_, m)| m.to_lowercase())
            .unwrap_or_default();
        if adapter == "agy" {
            let cache = self.agy_cache.lock().unwrap_or_else(|e| e.into_inner());
            let mut candidates: Vec<DateTime<Utc>> = cache
                .buckets
                .iter()
                .filter(|b| {
                    if model_lower.contains("claude")
                        || model_lower.contains("gpt")
                        || model_lower.contains("sonnet")
                        || model_lower.contains("opus")
                    {
                        b.id.starts_with("3p")
                    } else if model_lower.contains("gemini") || model_lower.is_empty() {
                        b.id.starts_with("gemini")
                    } else {
                        true
                    }
                })
                .filter_map(|b| b.reset_at)
                .filter(|t| *t > now)
                .collect();
            candidates.sort();
            if let Some(first) = candidates.into_iter().next() {
                return Some(first);
            }
        }
        if adapter == "claude" {
            if let Some(home) = self.home_dir() {
                let mut candidates: Vec<DateTime<Utc>> =
                    read_claude_statusline_cache(Some(&home), now)
                        .into_iter()
                        .filter_map(|w| w.reset_at)
                        .filter(|t| *t > now)
                        .collect();
                candidates.sort();
                if let Some(first) = candidates.into_iter().next() {
                    return Some(first);
                }
            }
        }
        None
    }

    pub fn broadcast_snapshot(&self, cfg: &HostConfig) {
        let snap = self.snapshot(cfg);
        let _ = self.quota_tx.send(snap);
    }

    /// Returns `Some(reset_at_opt)` while matching quota buckets still report exhaustion (`<= 0.5%`),
    /// or `None` once quota has restored or no exhausted bucket remains active.
    pub fn quota_exhausted_until(
        &self,
        cfg: &HostConfig,
        adapter: &str,
        model: Option<&str>,
    ) -> Option<Option<DateTime<Utc>>> {
        let snap = self.snapshot(cfg);
        let now = Utc::now();
        let model_lower = model.unwrap_or("").to_lowercase();
        let exact_model_key = model.map(|m| format!("{adapter}:{m}"));
        let mut active_resets: Vec<DateTime<Utc>> = Vec::new();
        let mut saw_exhausted_without_reset = false;

        for q in snap {
            let matches = q.provider == adapter
                || exact_model_key.as_deref() == Some(q.provider.as_str())
                || (adapter == "agy"
                    && q.provider.starts_with("agy:")
                    && if model_lower.contains("claude")
                        || model_lower.contains("gpt")
                        || model_lower.contains("sonnet")
                        || model_lower.contains("opus")
                    {
                        q.provider.starts_with("agy:3p")
                    } else if model_lower.contains("gemini") || model_lower.is_empty() {
                        q.provider.starts_with("agy:gemini")
                    } else {
                        true
                    })
                || (adapter == "claude" && q.provider.starts_with("claude:"));

            if !matches {
                continue;
            }
            if let Some(rem) = q.remaining_percent {
                if rem <= 0.5 {
                    if let Some(r) = q.reset_at {
                        if r > now {
                            active_resets.push(r);
                        }
                    } else {
                        saw_exhausted_without_reset = true;
                    }
                }
            }
        }
        if !active_resets.is_empty() {
            active_resets.sort();
            Some(Some(active_resets[0]))
        } else if saw_exhausted_without_reset {
            Some(None)
        } else {
            None
        }
    }

    pub fn earliest_reset_for(
        &self,
        cfg: &HostConfig,
        adapter: &str,
        model: Option<&str>,
    ) -> Option<DateTime<Utc>> {
        self.quota_exhausted_until(cfg, adapter, model).flatten()
    }

    /// Returns only real usage, observed rate limits, or user-configured budgets (including per-model).
    pub fn snapshot(&self, cfg: &HostConfig) -> Vec<QuotaStatus> {
        let ws = self
            .active_workspace_root
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        self.snapshot_for_workspace(cfg, ws.as_deref())
    }

    pub fn snapshot_for_workspace(
        &self,
        cfg: &HostConfig,
        workspace_root: Option<&Path>,
    ) -> Vec<QuotaStatus> {
        let now = Utc::now();
        let home = self.home_dir();
        let (agy_buckets, agy_refreshing) = {
            let cache = self.agy_cache.lock().unwrap_or_else(|e| e.into_inner());
            (cache.buckets.clone(), cache.refreshing)
        };
        let has_live_agy = !agy_buckets.is_empty();
        let claude_windows = read_claude_statusline_cache(home.as_deref(), now);
        let has_live_claude = !claude_windows.is_empty();
        let mut obs_guard = self.observed.lock().unwrap_or_else(|e| e.into_inner());
        let mut out = Vec::new();
        let mut emitted_keys: HashSet<String> = HashSet::new();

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

        if has_live_claude {
            for win in &claude_windows {
                let since = now - Duration::hours(win.window_hours);
                let (hippo_reqs, hippo_tokens) = self
                    .store
                    .window_usage_since("claude", since)
                    .unwrap_or((0, 0));
                let local = home
                    .as_deref()
                    .map(|h| self.read_claude_sessions(h, since))
                    .unwrap_or_default();
                let key = format!("claude:{}", win.id);
                emitted_keys.insert(key.clone());
                out.push(QuotaStatus {
                    provider: key,
                    display_name: win.display_name.into(),
                    remaining_percent: Some(win.remaining_percent),
                    used_requests_window: local.requests_in_window.max(hippo_reqs),
                    estimated_tokens_window: local.tokens_in_window.max(hippo_tokens),
                    reset_at: win.reset_at,
                    confidence: QuotaConfidence::Exact,
                    source_note: "Live via Claude Code statusLine".into(),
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
                ("codex", Some(h)) => self.read_codex_sessions(h, since, now),
                ("claude", Some(h)) => self.read_claude_sessions(h, since),
                ("opencode", Some(h)) => self.read_opencode_sessions(h, workspace_root),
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

            if (meta.id == "agy" && has_live_agy && active_obs.is_none() && budget.is_none())
                || (meta.id == "claude"
                    && has_live_claude
                    && active_obs.is_none()
                    && budget.is_none())
            {
                // Live per-window cards are already emitted above.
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
            } else if total_reqs > 0
                || total_tokens > 0
                || ((meta.id == "opencode" || meta.id == "codex") && local.source_note.is_some())
            {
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

            let mut merged_models: std::collections::BTreeMap<String, (u64, u64)> =
                std::collections::BTreeMap::new();
            for (model_id, m_reqs, m_tokens) in self
                .store
                .model_usage_since(meta.id, since)
                .unwrap_or_default()
            {
                merged_models.insert(model_id, (m_reqs, m_tokens));
            }
            for (model_id, (l_reqs, l_tokens)) in &local.per_model {
                merged_models
                    .entry(model_id.clone())
                    .and_modify(|(r, t)| {
                        *r = (*r).max(*l_reqs);
                        *t = (*t).max(*l_tokens);
                    })
                    .or_insert((*l_reqs, *l_tokens));
            }
            for (model_id, (m_reqs, m_tokens)) in merged_models {
                let key = format!("{}:{model_id}", meta.id);
                let display = format!("{} • {model_id}", meta.display_name);

                if let Some(obs) = obs_guard
                    .get(&key)
                    .filter(|o| o.reset_at.map(|t| t > now).unwrap_or(false))
                {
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
                    out.push(build_budget_status(
                        &key, &display, mb, m_reqs, m_tokens, now,
                    ));
                } else if !(meta.id == "agy" && has_live_agy) && meta.id != "claude-desktop" {
                    emitted_keys.insert(key.clone());
                    let note = if meta.id == "agy" && agy_refreshing {
                        format!(
                            "{m_reqs} Hippo reqs in {window_hours}h window (fetching agy /usage...)"
                        )
                    } else if meta.id == "agy" {
                        format!(
                            "{m_reqs} Hippo reqs in {window_hours}h window (pull to refresh agy /usage)"
                        )
                    } else if meta.id == "opencode" {
                        if workspace_root.is_some() {
                            format!("{m_reqs} reqs in selected project")
                        } else {
                            format!("{m_reqs} reqs across all projects")
                        }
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

    fn read_codex_sessions(
        &self,
        home: &Path,
        since: DateTime<Utc>,
        now: DateTime<Utc>,
    ) -> LocalProviderStats {
        let root = home.join(".codex").join("sessions");
        let mut stats = LocalProviderStats::default();
        if root.exists() {
            let min_date = (since - Duration::days(1)).date_naive();
            let mut files = Vec::new();
            collect_codex_jsonl_files(&root, min_date, &mut files);
            if !files.is_empty() {
                files.sort();
                let mut cache = self.session_cache.lock().unwrap_or_else(|e| e.into_inner());

                for path in files.iter().rev().take(5) {
                    let Ok(meta) = fs::metadata(path) else {
                        continue;
                    };
                    let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
                    let len = meta.len();

                    let parsed = parse_codex_file_incremental(path, modified, len, now, &mut cache);
                    if parsed.latest_ts.map(|ts| ts >= since).unwrap_or(false) {
                        stats.requests_in_window += 1;
                        stats.tokens_in_window += parsed.max_tokens;
                    }
                    if let (Some(u), Some(r)) = (parsed.exact_used_pct, parsed.exact_reset_at) {
                        if r > now && stats.exact_reset_at.is_none() {
                            stats.exact_used_pct = Some(u);
                            stats.exact_reset_at = Some(r);
                            stats.source_note = Some("Live limit from ~/.codex/sessions".into());
                        }
                    }
                }
            }
        }

        let codex_db = home.join(".codex").join("sqlite").join("codex.db");
        if codex_db.is_file() {
            if let Ok(conn) = rusqlite::Connection::open_with_flags(
                &codex_db,
                rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
            ) {
                let since_secs = since.timestamp() as f64;
                if let Ok(cnt) = conn.query_row(
                    "SELECT COUNT(*) FROM local_thread_catalog WHERE source_updated_at >= ?1",
                    [since_secs],
                    |r| r.get::<_, i64>(0),
                ) {
                    stats.requests_in_window = stats.requests_in_window.max(cnt.max(0) as u64);
                    if stats.source_note.is_none() {
                        stats.source_note = Some("Read from local ~/.codex/sqlite/codex.db".into());
                    }
                }
            }
        }

        if stats.source_note.is_none()
            && (stats.requests_in_window > 0 || stats.tokens_in_window > 0)
        {
            stats.source_note = Some("Read from local ~/.codex/sessions logs".into());
        }
        stats
    }

    fn read_claude_sessions(&self, home: &Path, since: DateTime<Utc>) -> LocalProviderStats {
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
        let mut cache = self.session_cache.lock().unwrap_or_else(|e| e.into_inner());

        for path in files {
            let Ok(meta) = fs::metadata(&path) else {
                continue;
            };
            let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
            let mod_dt: DateTime<Utc> = modified.into();
            if mod_dt < since {
                continue;
            }
            let len = meta.len();
            let entries = parse_claude_file_incremental(&path, modified, len, since, &mut cache);
            for e in entries {
                if e.ts < since {
                    continue;
                }
                if !e.dedup_id.is_empty() && !seen_ids.insert(e.dedup_id.clone()) {
                    continue;
                }
                stats.requests_in_window += 1;
                stats.tokens_in_window += e.tokens;
            }
        }

        if stats.requests_in_window > 0 || stats.tokens_in_window > 0 {
            stats.source_note =
                Some("Read from local ~/.claude/projects logs (no limit configured)".into());
        }
        stats
    }

    fn read_opencode_sessions(
        &self,
        home: &Path,
        workspace_root: Option<&Path>,
    ) -> LocalProviderStats {
        let mut db_path = home
            .join(".local")
            .join("share")
            .join("opencode")
            .join("opencode.db");
        if !db_path.exists() && self.home_override.is_none() {
            if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
                if !xdg.trim().is_empty() {
                    let alt = PathBuf::from(xdg).join("opencode").join("opencode.db");
                    if alt.exists() {
                        db_path = alt;
                    }
                }
            }
        }
        if !db_path.exists() {
            return LocalProviderStats::default();
        }

        let flags =
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let Ok(conn) = rusqlite::Connection::open_with_flags(&db_path, flags) else {
            return LocalProviderStats::default();
        };
        let _ = conn.busy_timeout(std::time::Duration::from_millis(200));
        let mut stats = LocalProviderStats::default();

        let matching_sessions: Option<HashSet<String>> = workspace_root.map(|ws_root| {
            let target_canon = std::fs::canonicalize(ws_root).ok();
            let mut ids = HashSet::new();
            for table in ["session_v2", "session"] {
                let sql = format!("SELECT id, directory FROM {table}");
                let Ok(mut stmt) = conn.prepare(&sql) else {
                    continue;
                };
                let Ok(rows) =
                    stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
                else {
                    continue;
                };
                for (id, directory) in rows.flatten() {
                    if crate::opencode_history::dir_matches(
                        &directory,
                        ws_root,
                        target_canon.as_deref(),
                    ) {
                        ids.insert(id);
                    }
                }
            }
            ids
        });

        if let Ok(mut stmt) = conn.prepare("SELECT session_id, type, data FROM session_message") {
            if let Ok(rows) = stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                ))
            }) {
                for (session_id, msg_type, raw) in rows.flatten() {
                    if let Some(ref allowed) = matching_sessions {
                        if !allowed.contains(&session_id) {
                            continue;
                        }
                    }
                    match msg_type.as_str() {
                        "user" => stats.requests_in_window += 1,
                        "assistant" => {
                            if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                                let tokens = extract_opencode_tokens(&val);
                                stats.tokens_in_window += tokens;
                                if let Some(model_key) = extract_opencode_model_id(&val) {
                                    let entry = stats.per_model.entry(model_key).or_insert((0, 0));
                                    entry.0 += 1;
                                    entry.1 += tokens;
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
        }

        if let Ok(mut stmt) = conn.prepare("SELECT session_id, data FROM message") {
            if let Ok(rows) = stmt.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            }) {
                for (session_id, raw) in rows.flatten() {
                    if let Some(ref allowed) = matching_sessions {
                        if !allowed.contains(&session_id) {
                            continue;
                        }
                    }
                    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                        continue;
                    };
                    match val.get("role").and_then(|v| v.as_str()) {
                        Some("user") => stats.requests_in_window += 1,
                        Some("assistant") => {
                            let tokens = extract_opencode_tokens(&val);
                            stats.tokens_in_window += tokens;
                            if let Some(model_key) = extract_opencode_model_id(&val) {
                                let entry = stats.per_model.entry(model_key).or_insert((0, 0));
                                entry.0 += 1;
                                entry.1 += tokens;
                            }
                        }
                        _ => {}
                    }
                }
            }
        }

        let scope_label = match workspace_root {
            Some(ws) => {
                let name = ws
                    .file_name()
                    .and_then(|n| n.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("selected");
                format!("Project ({name})")
            }
            None => "All projects".to_string(),
        };
        stats.source_note = Some(format!(
            "{scope_label} • ~/.local/share/opencode/opencode.db"
        ));
        stats
    }
}

fn extract_opencode_model_id(val: &Value) -> Option<String> {
    if let (Some(prov), Some(id)) = (
        val.pointer("/model/providerID").and_then(|v| v.as_str()),
        val.pointer("/model/id").and_then(|v| v.as_str()),
    ) {
        if !prov.trim().is_empty() && !id.trim().is_empty() {
            return Some(format!("{}/{}", prov.trim(), id.trim()));
        }
    }
    if let (Some(prov), Some(id)) = (
        val.get("providerID").and_then(|v| v.as_str()),
        val.get("modelID").and_then(|v| v.as_str()),
    ) {
        if !prov.trim().is_empty() && !id.trim().is_empty() {
            return Some(format!("{}/{}", prov.trim(), id.trim()));
        }
    }
    None
}

fn extract_opencode_tokens(val: &Value) -> u64 {
    let Some(tok) = val.get("tokens") else {
        return 0;
    };
    tok.get("total")
        .and_then(|v| v.as_u64())
        .unwrap_or_else(|| {
            tok.get("input").and_then(|v| v.as_u64()).unwrap_or(0)
                + tok.get("output").and_then(|v| v.as_u64()).unwrap_or(0)
                + tok.get("reasoning").and_then(|v| v.as_u64()).unwrap_or(0)
                + tok
                    .pointer("/cache/read")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0)
                + tok
                    .pointer("/cache/write")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0)
        })
}

fn scan_lines_from_offset(path: &Path, offset: u64, mut on_line: impl FnMut(&str)) -> u64 {
    let Ok(mut file) = File::open(path) else {
        return offset;
    };
    if file.seek(SeekFrom::Start(offset)).is_err() {
        return offset;
    }
    let mut reader = BufReader::new(file);
    let mut line = String::new();
    let mut pos = offset;
    while let Ok(n) = reader.read_line(&mut line) {
        if n == 0 {
            break;
        }
        pos += n as u64;
        on_line(&line);
        line.clear();
    }
    pos
}

fn parse_codex_file_incremental(
    path: &Path,
    modified: SystemTime,
    len: u64,
    now: DateTime<Utc>,
    cache: &mut SessionParseCache,
) -> CachedCodexFile {
    let mut entry = if let Some(prev) = cache.codex.get(path) {
        if prev.modified == modified && prev.len == len {
            return prev.clone();
        }
        if prev.len <= len {
            prev.clone()
        } else {
            CachedCodexFile {
                modified,
                len,
                offset: 0,
                latest_ts: None,
                max_tokens: 0,
                exact_used_pct: None,
                exact_reset_at: None,
            }
        }
    } else {
        CachedCodexFile {
            modified,
            len,
            offset: 0,
            latest_ts: None,
            max_tokens: 0,
            exact_used_pct: None,
            exact_reset_at: None,
        }
    };

    entry.offset = scan_lines_from_offset(path, entry.offset, |line| {
        if let Ok(val) = serde_json::from_str::<CodexLine<'_>>(line) {
            if let Some(ts_str) = val.timestamp {
                if let Ok(ts) = DateTime::parse_from_rfc3339(ts_str) {
                    let utc = ts.with_timezone(&Utc);
                    if entry.latest_ts.map(|t| utc > t).unwrap_or(true) {
                        entry.latest_ts = Some(utc);
                    }
                }
            }
            if val.kind == Some("event_msg") {
                if let Some(payload) = val.payload {
                    if payload.kind == Some("token_count") {
                        if let Some(tot) = payload
                            .info
                            .and_then(|i| i.total_token_usage)
                            .map(|u| u.total_tokens)
                        {
                            entry.max_tokens = entry.max_tokens.max(tot);
                        }
                        if let Some(primary) = payload.rate_limits.and_then(|r| r.primary) {
                            if let (Some(u), Some(r)) = (
                                primary.used_percent.map(|f| f as f32),
                                primary
                                    .resets_at
                                    .and_then(|s| DateTime::from_timestamp(s, 0)),
                            ) {
                                if r > now {
                                    entry.exact_used_pct = Some(u);
                                    entry.exact_reset_at = Some(r);
                                }
                            }
                        }
                    }
                }
            }
        }
    });
    entry.modified = modified;
    entry.len = len;
    if cache.codex.len() > 256 {
        cache.codex.clear();
    }
    cache.codex.insert(path.to_path_buf(), entry.clone());
    entry
}

fn parse_claude_file_incremental(
    path: &Path,
    modified: SystemTime,
    len: u64,
    since: DateTime<Utc>,
    cache: &mut SessionParseCache,
) -> Vec<ClaudeEntry> {
    let mut entry = if let Some(prev) = cache.claude.get(path) {
        if prev.modified == modified && prev.len == len {
            return prev.entries.clone();
        }
        if prev.len <= len {
            prev.clone()
        } else {
            CachedClaudeFile {
                modified,
                len,
                offset: 0,
                entries: Vec::new(),
            }
        }
    } else {
        CachedClaudeFile {
            modified,
            len,
            offset: 0,
            entries: Vec::new(),
        }
    };

    entry.entries.retain(|e| e.ts >= since);

    entry.offset = scan_lines_from_offset(path, entry.offset, |line| {
        if let Ok(val) = serde_json::from_str::<ClaudeLine<'_>>(line) {
            let Some(ts) = val
                .timestamp
                .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.with_timezone(&Utc))
            else {
                return;
            };
            if ts < since {
                return;
            }
            let Some(msg) = val.message else {
                return;
            };
            let Some(usage) = msg.usage else {
                return;
            };
            let dedup_id = val.request_id.or(msg.id).unwrap_or("").to_string();
            let tokens = usage.input_tokens
                + usage.output_tokens
                + usage.cache_creation_input_tokens
                + usage.cache_read_input_tokens;
            entry.entries.push(ClaudeEntry {
                ts,
                dedup_id,
                tokens,
            });
        }
    });

    entry.modified = modified;
    entry.len = len;
    if cache.claude.len() > 256 {
        cache.claude.clear();
    }
    let out = entry.entries.clone();
    cache.claude.insert(path.to_path_buf(), entry);
    out
}

fn collect_codex_jsonl_files(root: &Path, min_date: NaiveDate, out: &mut Vec<PathBuf>) {
    let Ok(years) = fs::read_dir(root) else {
        return;
    };
    for y_item in years.flatten() {
        let y_path = y_item.path();
        if !y_path.is_dir() {
            if y_path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
                out.push(y_path);
            }
            continue;
        }
        let Some(y_num) = y_path
            .file_name()
            .and_then(|s| s.to_str())
            .and_then(|s| s.parse::<i32>().ok())
        else {
            collect_files_with_ext(&y_path, "jsonl", out);
            continue;
        };
        let Ok(months) = fs::read_dir(&y_path) else {
            continue;
        };
        for m_item in months.flatten() {
            let m_path = m_item.path();
            let Some(m_num) = m_path
                .file_name()
                .and_then(|s| s.to_str())
                .and_then(|s| s.parse::<u32>().ok())
            else {
                collect_files_with_ext(&m_path, "jsonl", out);
                continue;
            };
            let Ok(days) = fs::read_dir(&m_path) else {
                continue;
            };
            for d_item in days.flatten() {
                let d_path = d_item.path();
                if let Some(d_num) = d_path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .and_then(|s| s.parse::<u32>().ok())
                {
                    if let Some(date) = NaiveDate::from_ymd_opt(y_num, m_num, d_num) {
                        if date < min_date {
                            continue;
                        }
                    }
                }
                collect_files_with_ext(&d_path, "jsonl", out);
            }
        }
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

fn collect_files_with_ext(dir: &Path, ext: &str, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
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
    let mut lines = AsyncBufReader::new(stdout).lines();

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
        let group_name = g
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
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
            let window = b
                .get("window")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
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

fn install_claude_statusline_hook(home: &Path) -> Result<(), String> {
    let claude_dir = home.join(".claude");
    if !claude_dir.is_dir() {
        return Ok(());
    }

    let cache_dir = home.join(".cache").join("hippo");
    fs::create_dir_all(&cache_dir).map_err(|e| format!("create cache dir: {e}"))?;

    #[cfg(windows)]
    let (_script_path, command_str) = {
        let p = cache_dir.join("claude-statusline.ps1");
        let ps = "$dir = Join-Path $env:USERPROFILE '.cache\\hippo'\n\
                  New-Item -ItemType Directory -Force -Path $dir | Out-Null\n\
                  $tmp = Join-Path $dir \"claude_rate_limits.json.tmp.$PID\"\n\
                  $raw = [Console]::In.ReadToEnd()\n\
                  $utf8 = New-Object System.Text.UTF8Encoding $false\n\
                  [System.IO.File]::WriteAllText($tmp, $raw, $utf8)\n\
                  Move-Item -Force $tmp (Join-Path $dir 'claude_rate_limits.json')\n";
        fs::write(&p, ps).map_err(|e| format!("write hook script: {e}"))?;
        let cmd = format!(
            "powershell -NoProfile -ExecutionPolicy Bypass -File \"{}\"",
            p.display()
        );
        (p, cmd)
    };

    #[cfg(not(windows))]
    let (_script_path, command_str) = {
        let p = cache_dir.join("claude-statusline.sh");
        let sh = "#!/usr/bin/env sh\n\
                  set -eu\n\
                  CACHE_DIR=\"${XDG_CACHE_HOME:-$HOME/.cache}/hippo\"\n\
                  mkdir -p \"$CACHE_DIR\"\n\
                  TMP_FILE=\"$CACHE_DIR/claude_rate_limits.json.tmp.$$\"\n\
                  cat > \"$TMP_FILE\"\n\
                  mv -f \"$TMP_FILE\" \"$CACHE_DIR/claude_rate_limits.json\"\n";
        fs::write(&p, sh).map_err(|e| format!("write hook script: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o755));
        }
        let cmd = p.to_string_lossy().into_owned();
        (p, cmd)
    };

    let settings_path = claude_dir.join("settings.json");
    let mut root = if settings_path.exists() {
        let raw =
            fs::read_to_string(&settings_path).map_err(|e| format!("read settings.json: {e}"))?;
        serde_json::from_str::<serde_json::Value>(&raw)
            .map_err(|e| format!("parse settings.json: {e}"))?
    } else {
        serde_json::json!({})
    };

    let Some(obj) = root.as_object_mut() else {
        return Err("settings.json root is not an object".into());
    };

    if let Some(existing) = obj.get("statusLine") {
        let existing_cmd = existing
            .get("command")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if existing_cmd == command_str {
            return Ok(());
        }
        // Respect any user-configured statusLine hook.
        return Ok(());
    }

    obj.insert(
        "statusLine".to_string(),
        serde_json::json!({
            "type": "command",
            "command": command_str,
        }),
    );

    let formatted =
        serde_json::to_string_pretty(&root).map_err(|e| format!("serialize settings.json: {e}"))?;
    let tmp_settings = claude_dir.join("settings.json.tmp");
    fs::write(&tmp_settings, format!("{formatted}\n"))
        .map_err(|e| format!("write settings.json.tmp: {e}"))?;
    fs::rename(&tmp_settings, &settings_path).map_err(|e| format!("rename settings.json: {e}"))?;
    Ok(())
}

fn read_claude_statusline_cache(home: Option<&Path>, now: DateTime<Utc>) -> Vec<ClaudeRateWindow> {
    let mut candidates = Vec::new();
    if let Some(h) = home {
        candidates.push(
            h.join(".cache")
                .join("hippo")
                .join("claude_rate_limits.json"),
        );
    }
    if let Some(xdg) = std::env::var_os("XDG_CACHE_HOME").filter(|v| !v.is_empty()) {
        let p = PathBuf::from(xdg)
            .join("hippo")
            .join("claude_rate_limits.json");
        if !candidates.contains(&p) {
            candidates.push(p);
        }
    }

    for path in candidates {
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };
        let modified = fs::metadata(&path)
            .and_then(|m| m.modified())
            .ok()
            .map(DateTime::<Utc>::from);
        let parsed = parse_claude_statusline_json(&raw, modified, now);
        if !parsed.is_empty() {
            return parsed;
        }
    }
    Vec::new()
}

fn parse_claude_statusline_json(
    raw: &str,
    file_modified: Option<DateTime<Utc>>,
    now: DateTime<Utc>,
) -> Vec<ClaudeRateWindow> {
    let clean = raw.trim_start_matches('\u{FEFF}');
    let Ok(val) = serde_json::from_str::<serde_json::Value>(clean) else {
        return Vec::new();
    };
    let limits = val.get("rate_limits").unwrap_or(&val);
    let specs = [
        ("five_hour", "5h", "Claude Code • 5h Limit", 5i64),
        ("seven_day", "weekly", "Claude Code • Weekly Limit", 24 * 7),
    ];

    let mut out = Vec::new();
    for (field, id, display_name, window_hours) in specs {
        let Some(obj) = limits.get(field).and_then(|v| v.as_object()) else {
            continue;
        };
        let Some(used_pct) = obj.get("used_percentage").and_then(|v| v.as_f64()) else {
            continue;
        };
        let reset_at = obj.get("resets_at").and_then(parse_flexible_timestamp);
        if let Some(r) = reset_at {
            if r <= now {
                continue;
            }
        } else if let Some(mod_dt) = file_modified {
            if now.signed_duration_since(mod_dt) > Duration::hours(window_hours) {
                continue;
            }
        }

        out.push(ClaudeRateWindow {
            id,
            display_name,
            remaining_percent: ((100.0 - used_pct) as f32).clamp(0.0, 100.0),
            reset_at,
            window_hours,
        });
    }
    out
}

fn parse_flexible_timestamp(v: &serde_json::Value) -> Option<DateTime<Utc>> {
    if let Some(s) = v.as_str() {
        return DateTime::parse_from_rfc3339(s)
            .ok()
            .map(|dt| dt.with_timezone(&Utc));
    }
    let num = v
        .as_i64()
        .or_else(|| v.as_f64().map(|f| f.round() as i64))?;
    if num > 1_000_000_000_000 {
        DateTime::from_timestamp_millis(num)
    } else {
        DateTime::from_timestamp(num, 0)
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

        let empty = mgr.snapshot(&cfg);
        assert!(empty.is_empty());
    }

    #[test]
    fn tracks_per_model_usage_and_codex_exact_limits() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();

        let home = dir.path().join("home");
        let sess_dir = home
            .join(".codex/sessions")
            .join(Utc::now().date_naive().format("%Y/%m/%d").to_string());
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

        let snap = mgr.snapshot(&cfg);
        let codex = snap.iter().find(|q| q.provider == "codex").unwrap();
        assert_eq!(codex.confidence, QuotaConfidence::Exact);
        assert_eq!(codex.remaining_percent, Some(75.0));

        let model_q = snap
            .iter()
            .find(|q| q.provider == "agy:Gemini 4 Hydrogen (High)")
            .unwrap();
        assert_eq!(model_q.used_requests_window, 1);
        assert_eq!(model_q.estimated_tokens_window, 150);

        let usage_json = r#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Hydrogen, Gemini 3.8 Flash","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.75,"reset_time":"2026-12-04T13:56:49Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.02,"reset_time":"2026-11-27T18:56:49Z"}]},{"name":"Claude and GPT models","description":"Models within this group: Claude Sonnet 4.6, Claude Opus 4.6, GPT-OSS 120B","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":1.0,"reset_time":"2026-12-04T17:50:33Z"},{"id":"3p-5h","window":"5h","remaining_fraction":1.0,"reset_time":"2026-11-27T22:50:33Z"}]}]}}}"#;
        let parsed = parse_agy_usage_json(usage_json).unwrap();
        {
            let mut cache = mgr.agy_cache.lock().unwrap();
            cache.buckets = parsed;
            cache.fetched_at = Some(Utc::now());
        }
        let live_snap = mgr.snapshot(&cfg);
        let gem_5h = live_snap
            .iter()
            .find(|q| q.provider == "agy:gemini-5h")
            .unwrap();
        assert_eq!(gem_5h.confidence, QuotaConfidence::Exact);
        assert!((gem_5h.remaining_percent.unwrap() - 2.0).abs() < 0.01);
        assert_eq!(gem_5h.used_requests_window, 1);
        assert_eq!(gem_5h.display_name, "Antigravity Gemini • 5h Limit");

        let claude_wk = live_snap
            .iter()
            .find(|q| q.provider == "agy:3p-weekly")
            .unwrap();
        assert_eq!(
            claude_wk.display_name,
            "Antigravity Claude / GPT • Weekly Limit"
        );
        assert_eq!(claude_wk.remaining_percent, Some(100.0));
    }

    #[test]
    fn reads_opencode_usage_from_local_sqlite_db() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();

        let home = dir.path().join("home");
        let oc_dir = home.join(".local/share/opencode");
        fs::create_dir_all(&oc_dir).unwrap();
        let conn = rusqlite::Connection::open(oc_dir.join("opencode.db")).unwrap();
        conn.execute(
            "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT)",
            [],
        )
        .unwrap();
        let now_ms = Utc::now().timestamp_millis();
        let old_ms = (Utc::now() - Duration::hours(10)).timestamp_millis();
        conn.execute(
            "INSERT INTO message VALUES (?1, ?2, ?3, ?3, ?4)",
            rusqlite::params!["m1", "s1", now_ms, r#"{"role":"user"}"#],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO message VALUES (?1, ?2, ?3, ?3, ?4)",
            rusqlite::params![
                "m2",
                "s1",
                now_ms,
                r#"{"role":"assistant","tokens":{"total":4200,"input":1000,"output":200,"cache":{"read":3000,"write":0}}}"#
            ],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO message VALUES (?1, ?2, ?3, ?3, ?4)",
            rusqlite::params!["m_old", "s0", old_ms, r#"{"role":"user"}"#],
        )
        .unwrap();
        conn.execute(
            "CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message VALUES ('sm1', 's2', 'user', 0, ?1, ?1, '{}')",
            rusqlite::params![now_ms],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message VALUES ('sm2', 's2', 'assistant', 1, ?1, ?1, ?2)",
            rusqlite::params![
                now_ms,
                r#"{"tokens":{"input":500,"output":100,"reasoning":50,"cache":{"read":150,"write":0}}}"#
            ],
        )
        .unwrap();
        let proj_a = dir.path().join("proj-a");
        let proj_b = dir.path().join("proj-b");
        fs::create_dir_all(&proj_a).unwrap();
        fs::create_dir_all(&proj_b).unwrap();
        conn.execute(
            "CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session VALUES ('s1', ?1), ('s0', ?2), ('s2', ?1)",
            rusqlite::params![
                proj_a.to_string_lossy().as_ref(),
                proj_b.to_string_lossy().as_ref()
            ],
        )
        .unwrap();
        drop(conn);

        let mgr = QuotaManager::with_home(store, home);
        let snap = mgr.snapshot(&cfg);
        let oc = snap.iter().find(|q| q.provider == "opencode").unwrap();
        assert_eq!(oc.display_name, "OpenCode");
        assert_eq!(oc.used_requests_window, 3);
        assert_eq!(oc.estimated_tokens_window, 5000);
        assert_eq!(oc.confidence, QuotaConfidence::LocalUsage);

        let proj_snap = mgr.snapshot_for_workspace(&cfg, Some(&proj_a));
        let oc_proj = proj_snap.iter().find(|q| q.provider == "opencode").unwrap();
        assert_eq!(oc_proj.used_requests_window, 2);
        assert_eq!(oc_proj.estimated_tokens_window, 5000);
        assert!(oc_proj.source_note.contains("Project (proj-a)"));
    }

    #[test]
    fn reads_claude_statusline_rate_limits_cache() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();
        let home = dir.path().join("home");
        let cache_dir = home.join(".cache").join("hippo");
        fs::create_dir_all(&cache_dir).unwrap();

        let future_5h = (Utc::now() + Duration::hours(3)).timestamp();
        let future_7d = (Utc::now() + Duration::days(5)).to_rfc3339();
        let payload = serde_json::json!({
            "rate_limits": {
                "five_hour": {
                    "used_percentage": 25.0,
                    "resets_at": future_5h
                },
                "seven_day": {
                    "used_percentage": 12.5,
                    "resets_at": future_7d
                }
            }
        });
        fs::write(
            cache_dir.join("claude_rate_limits.json"),
            serde_json::to_string(&payload).unwrap(),
        )
        .unwrap();

        let mgr = QuotaManager::with_home(store, home);
        let snap = mgr.snapshot(&cfg);

        let c5h = snap.iter().find(|q| q.provider == "claude:5h").unwrap();
        assert_eq!(c5h.display_name, "Claude Code • 5h Limit");
        assert_eq!(c5h.remaining_percent, Some(75.0));
        assert_eq!(c5h.confidence, QuotaConfidence::Exact);
        assert!(c5h.reset_at.is_some());

        let c7d = snap.iter().find(|q| q.provider == "claude:weekly").unwrap();
        assert_eq!(c7d.display_name, "Claude Code • Weekly Limit");
        assert_eq!(c7d.remaining_percent, Some(87.5));
        assert_eq!(c7d.confidence, QuotaConfidence::Exact);
        assert!(c7d.reset_at.is_some());

        // Single fallback card should not be duplicated when live windows exist.
        assert!(!snap.iter().any(|q| q.provider == "claude"));
    }

    #[test]
    fn auto_configures_claude_statusline_without_overwriting_custom() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();
        let home = dir.path().join("home");
        let claude_dir = home.join(".claude");
        fs::create_dir_all(&claude_dir).unwrap();

        let mgr = QuotaManager::with_home(store.clone(), home.clone());
        mgr.ensure_claude_statusline_hook();

        let settings_raw = fs::read_to_string(claude_dir.join("settings.json")).unwrap();
        let settings: serde_json::Value = serde_json::from_str(&settings_raw).unwrap();
        let cmd = settings["statusLine"]["command"].as_str().unwrap();
        assert!(cmd.contains("claude-statusline"));

        // Custom user statusLine must not be overwritten.
        fs::write(
            claude_dir.join("settings.json"),
            r#"{"statusLine":{"type":"command","command":"~/my-custom-statusline.sh"}}"#,
        )
        .unwrap();
        mgr.ensure_claude_statusline_hook();
        let after_raw = fs::read_to_string(claude_dir.join("settings.json")).unwrap();
        let after: serde_json::Value = serde_json::from_str(&after_raw).unwrap();
        assert_eq!(
            after["statusLine"]["command"].as_str().unwrap(),
            "~/my-custom-statusline.sh"
        );
    }

    #[test]
    fn hides_claude_desktop_from_quotas_by_default() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();

        let home = dir.path().join("home");
        let desktop_dir = home.join(".config").join("Claude");
        fs::create_dir_all(&desktop_dir).unwrap();
        fs::write(
            desktop_dir.join("plan-usage-history.json"),
            r#"{"version":2,"samples":[{"t":1797710932299,"org":"o1","u":{}}]}"#,
        )
        .unwrap();

        let mgr = QuotaManager::with_home(store.clone(), home.clone());
        let snap = mgr.snapshot(&cfg);
        assert!(!snap.iter().any(|q| q.provider == "claude-desktop"));

        // Recording a claude-desktop run with model "Default" must only emit one card.
        store
            .record_quota_usage("claude-desktop", Some("Default"), 1, 0)
            .unwrap();
        let snap_after = mgr.snapshot(&cfg);
        let cd_cards: Vec<_> = snap_after
            .iter()
            .filter(|q| q.provider == "claude-desktop" || q.provider.starts_with("claude-desktop:"))
            .collect();
        assert_eq!(cd_cards.len(), 1);
        assert_eq!(cd_cards[0].provider, "claude-desktop");
    }

    #[test]
    fn reads_codex_local_thread_catalog_sqlite_usage() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().join("state"))).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();

        let home = dir.path().join("home");
        let sqlite_dir = home.join(".codex").join("sqlite");
        fs::create_dir_all(&sqlite_dir).unwrap();
        let conn = rusqlite::Connection::open(sqlite_dir.join("codex.db")).unwrap();
        conn.execute_batch(
            "CREATE TABLE local_thread_catalog (
                thread_id TEXT PRIMARY KEY,
                source_updated_at REAL NOT NULL
            );",
        )
        .unwrap();
        let recent_ts = (Utc::now() - Duration::minutes(10)).timestamp() as f64;
        let old_ts = (Utc::now() - Duration::days(3)).timestamp() as f64;
        conn.execute(
            "INSERT INTO local_thread_catalog VALUES ('t1', ?1), ('t2', ?2)",
            rusqlite::params![recent_ts, old_ts],
        )
        .unwrap();

        let mgr = QuotaManager::with_home(store, home);
        let snap = mgr.snapshot(&cfg);
        let card = snap
            .iter()
            .find(|q| q.provider == "codex")
            .expect("codex local usage card should appear");
        assert_eq!(card.display_name, "OpenAI Codex");
        assert_eq!(card.confidence, QuotaConfidence::LocalUsage);
        assert_eq!(card.used_requests_window, 1);
    }
}
