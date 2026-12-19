use crate::{
    claude_desktop::{self, UiEvent},
    config::{
        resolve_agy_bin, resolve_claude_bin, resolve_claude_desktop_bin, resolve_codex_bin,
        resolve_opencode_bin, HostConfig,
    },
    quota::QuotaManager,
    store::Store,
};
use anyhow::bail;
use hippo_proto::{
    AdapterInfo, ApprovalMode, IdeContext, JobEvent, JobEventEnvelope, JobStatus, ModelOption,
};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    process::Stdio,
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::{broadcast, oneshot, Mutex},
};
use tracing::{error, info, warn};
use uuid::Uuid;

const INSTALLED_CACHE_TTL: Duration = Duration::from_secs(60);
const CHUNK_FLUSH_INTERVAL: Duration = Duration::from_millis(40);
const CHUNK_FLUSH_BYTES: usize = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AdapterKind {
    Antigravity,
    Claude,
    ClaudeDesktop,
    Codex,
    OpenCode,
}

impl AdapterKind {
    pub fn parse(id: &str) -> Option<Self> {
        match id {
            "agy" | "antigravity" => Some(Self::Antigravity),
            "claude" => Some(Self::Claude),
            "claude-desktop" | "claude_desktop" | "claude-desktop-app" => Some(Self::ClaudeDesktop),
            "codex" => Some(Self::Codex),
            "opencode" | "open-code" | "open_code" => Some(Self::OpenCode),
            _ => None,
        }
    }

    pub fn id(self) -> &'static str {
        match self {
            Self::Antigravity => "agy",
            Self::Claude => "claude",
            Self::ClaudeDesktop => claude_desktop::ADAPTER_ID,
            Self::Codex => "codex",
            Self::OpenCode => "opencode",
        }
    }

    pub fn display_name(self) -> &'static str {
        match self {
            Self::Antigravity => "Antigravity CLI",
            Self::Claude => "Claude Code",
            Self::ClaudeDesktop => claude_desktop::ADAPTER_DISPLAY_NAME,
            Self::Codex => "OpenAI Codex",
            Self::OpenCode => "OpenCode",
        }
    }

    fn build_agy_base_args(
        persistent: bool,
        mode: ExecutionPhase,
        model: Option<&str>,
        conversation_id: Option<&str>,
    ) -> Vec<String> {
        let mut args = Vec::new();
        if persistent {
            args.push("--input-format".into());
            args.push("stream-json".into());
        }
        args.push("--output-format".into());
        args.push("stream-json".into());
        match mode {
            ExecutionPhase::Plan => {
                args.push("--mode".into());
                args.push("plan".into());
            }
            ExecutionPhase::AutoSafe => {
                args.push("--dangerously-skip-permissions".into());
                args.push("--sandbox".into());
            }
            ExecutionPhase::ApprovedFull => {
                args.push("--dangerously-skip-permissions".into());
            }
        }
        if let Some(m) = sanitize_cli_arg_value(model) {
            args.push("--model".into());
            args.push(m);
        }
        if let Some(cid) = sanitize_cli_arg_value(conversation_id) {
            args.push("--conversation".into());
            args.push(cid);
        }
        args
    }

    fn build_persistent_agy_args(
        mode: ExecutionPhase,
        model: Option<&str>,
        conversation_id: Option<&str>,
    ) -> Vec<String> {
        Self::build_agy_base_args(true, mode, model, conversation_id)
    }

    fn build_args(
        self,
        prompt: &str,
        mode: ExecutionPhase,
        model: Option<&str>,
        conversation_id: Option<&str>,
    ) -> Vec<String> {
        if self == Self::Antigravity {
            let mut args = Self::build_agy_base_args(false, mode, model, conversation_id);
            args.push("--print".into());
            args.push(prompt.into());
            return args;
        }

        let mut args = match (self, mode) {
            (Self::Claude, ExecutionPhase::Plan) => vec![
                "--output-format".into(),
                "stream-json".into(),
                "--verbose".into(),
                "--include-partial-messages".into(),
                "--permission-mode".into(),
                "plan".into(),
            ],
            (Self::Claude, ExecutionPhase::AutoSafe) => vec![
                "--output-format".into(),
                "stream-json".into(),
                "--verbose".into(),
                "--include-partial-messages".into(),
                "--permission-mode".into(),
                "acceptEdits".into(),
            ],
            (Self::Claude, ExecutionPhase::ApprovedFull) => vec![
                "--output-format".into(),
                "stream-json".into(),
                "--verbose".into(),
                "--include-partial-messages".into(),
                "--permission-mode".into(),
                "bypassPermissions".into(),
            ],
            (Self::Codex, ExecutionPhase::Plan) => vec![
                "exec".into(),
                "--json".into(),
                "--sandbox".into(),
                "read-only".into(),
            ],
            (Self::Codex, ExecutionPhase::AutoSafe | ExecutionPhase::ApprovedFull) => vec![
                "exec".into(),
                "--json".into(),
                "--sandbox".into(),
                "workspace-write".into(),
            ],
            (Self::OpenCode, ExecutionPhase::Plan) => vec![
                "run".into(),
                "--format".into(),
                "json".into(),
                "--agent".into(),
                "plan".into(),
            ],
            (Self::OpenCode, ExecutionPhase::AutoSafe | ExecutionPhase::ApprovedFull) => vec![
                "run".into(),
                "--format".into(),
                "json".into(),
                "--agent".into(),
                "build".into(),
                "--auto".into(),
            ],
            (Self::Antigravity, _) | (Self::ClaudeDesktop, _) => unreachable!(),
        };

        if let Some(m) = sanitize_cli_arg_value(model) {
            args.push("--model".into());
            args.push(m);
        }

        if let Some(cid) = sanitize_cli_arg_value(conversation_id) {
            match self {
                Self::Claude => {
                    args.push("--resume".into());
                    args.push(cid);
                }
                Self::OpenCode => {
                    args.push("--session".into());
                    args.push(cid);
                }
                Self::Codex | Self::Antigravity | Self::ClaudeDesktop => {}
            }
        }

        match self {
            Self::Claude => {
                args.push("-p".into());
                args.push(prompt.into());
            }
            Self::Codex | Self::OpenCode => {
                args.push("--".into());
                args.push(prompt.into());
            }
            Self::Antigravity | Self::ClaudeDesktop => unreachable!(),
        }

        args
    }
}

fn sanitize_cli_arg_value(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() || trimmed.starts_with('-') || trimmed.chars().any(|c| c.is_control()) {
        return None;
    }
    Some(trimmed.to_string())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ExecutionPhase {
    Plan,
    AutoSafe,
    ApprovedFull,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct AgyPoolKey {
    workspace_id: String,
    conversation_id: String,
    phase: &'static str,
    model: String,
}

struct PersistentAgySession {
    child: Child,
    stdin: ChildStdin,
    out_lines: Lines<BufReader<ChildStdout>>,
    stderr_rx: tokio::sync::mpsc::UnboundedReceiver<String>,
}

struct ChunkCoalescer {
    store: Store,
    event_tx: broadcast::Sender<JobEventEnvelope>,
    job_id: Uuid,
    buf: String,
    is_stderr: bool,
}

impl ChunkCoalescer {
    fn new(store: Store, event_tx: broadcast::Sender<JobEventEnvelope>, job_id: Uuid) -> Self {
        Self {
            store,
            event_tx,
            job_id,
            buf: String::new(),
            is_stderr: false,
        }
    }

    async fn push_chunk(&mut self, text: &str, is_stderr: bool) {
        if text.is_empty() {
            return;
        }
        if !self.buf.is_empty() && self.is_stderr != is_stderr {
            self.flush().await;
        }
        self.is_stderr = is_stderr;
        self.buf.push_str(text);
        if self.buf.len() >= CHUNK_FLUSH_BYTES {
            self.flush().await;
        }
    }

    async fn flush(&mut self) {
        if self.buf.is_empty() {
            return;
        }
        let text = std::mem::take(&mut self.buf);
        let ev = JobEvent::OutputChunk {
            text,
            is_stderr: self.is_stderr,
        };
        if let Ok(env) = self.store.append_event(self.job_id, &ev) {
            let _ = self.event_tx.send(env);
        }
    }

    async fn emit_event(&mut self, ev: JobEvent) {
        match ev {
            JobEvent::OutputChunk { text, is_stderr } => {
                self.push_chunk(&text, is_stderr).await;
            }
            other => {
                self.flush().await;
                if let Ok(env) = self.store.append_event(self.job_id, &other) {
                    let _ = self.event_tx.send(env);
                }
            }
        }
    }
}

type InstalledCache = Arc<Mutex<Option<(Instant, HashMap<String, bool>)>>>;
type ModelsCache = Arc<Mutex<Option<(Instant, Vec<ModelOption>)>>>;

#[derive(Debug, Clone)]
pub struct QuotaPausedEvent {
    pub workspace_id: String,
    pub workspace_root: PathBuf,
    pub conversation_id: String,
    pub adapter: String,
    pub model: Option<String>,
    pub mode: ApprovalMode,
    pub resume_prompt: String,
    pub reset_hint: Option<chrono::DateTime<chrono::Utc>>,
}

#[derive(Clone)]
pub struct JobRunner {
    store: Store,
    quota: QuotaManager,
    bins: HashMap<String, String>,
    active_cancels: Arc<Mutex<HashMap<Uuid, oneshot::Sender<()>>>>,
    pending_approvals: Arc<Mutex<HashMap<Uuid, oneshot::Sender<bool>>>>,
    agy_pool: Arc<Mutex<HashMap<AgyPoolKey, PersistentAgySession>>>,
    claude_desktop_lock: Arc<Mutex<()>>,
    installed_cache: InstalledCache,
    agy_models_cache: ModelsCache,
    opencode_models_cache: ModelsCache,
    event_tx: broadcast::Sender<JobEventEnvelope>,
    quota_paused_tx: broadcast::Sender<QuotaPausedEvent>,
}

impl JobRunner {
    pub fn new(store: Store, quota: QuotaManager, cfg: &HostConfig) -> Self {
        let (event_tx, _) = broadcast::channel(512);
        let (quota_paused_tx, _) = broadcast::channel(64);
        let mut bins = HashMap::new();
        bins.insert("agy".into(), resolve_agy_bin(cfg.agy_bin.as_deref()));
        bins.insert(
            "claude".into(),
            resolve_claude_bin(cfg.claude_bin.as_deref()),
        );
        bins.insert(
            claude_desktop::ADAPTER_ID.into(),
            resolve_claude_desktop_bin(cfg.claude_desktop_bin.as_deref()),
        );
        bins.insert("codex".into(), resolve_codex_bin(cfg.codex_bin.as_deref()));
        bins.insert(
            "opencode".into(),
            resolve_opencode_bin(cfg.opencode_bin.as_deref()),
        );
        Self {
            store,
            quota,
            bins,
            active_cancels: Arc::new(Mutex::new(HashMap::new())),
            pending_approvals: Arc::new(Mutex::new(HashMap::new())),
            agy_pool: Arc::new(Mutex::new(HashMap::new())),
            claude_desktop_lock: Arc::new(Mutex::new(())),
            installed_cache: Arc::new(Mutex::new(None)),
            agy_models_cache: Arc::new(Mutex::new(None)),
            opencode_models_cache: Arc::new(Mutex::new(None)),
            event_tx,
            quota_paused_tx,
        }
    }

    pub async fn reset_session(&self, workspace_id: &str, adapter: &str) -> anyhow::Result<()> {
        if adapter == "agy" {
            let mut pool = self.agy_pool.lock().await;
            let keys: Vec<AgyPoolKey> = pool
                .keys()
                .filter(|k| k.workspace_id == workspace_id)
                .cloned()
                .collect();
            for k in keys {
                if let Some(mut sess) = pool.remove(&k) {
                    kill_process_tree(sess.child.id());
                    let _ = sess.child.kill().await;
                }
            }
        }
        Ok(())
    }

    pub async fn drop_conversation_process(&self, conversation_id: &str) {
        let mut pool = self.agy_pool.lock().await;
        let keys: Vec<AgyPoolKey> = pool
            .keys()
            .filter(|k| k.conversation_id == conversation_id)
            .cloned()
            .collect();
        for k in keys {
            if let Some(mut sess) = pool.remove(&k) {
                kill_process_tree(sess.child.id());
                let _ = sess.child.kill().await;
            }
        }
    }

    pub async fn available_adapters(&self, _ide_contexts: &[IdeContext]) -> Vec<AdapterInfo> {
        let map = self.installed_map().await;
        let agy_available = map.get("agy").copied().unwrap_or(false);
        let opencode_available = map.get("opencode").copied().unwrap_or(false);

        let (agy_models, opencode_models) = tokio::join!(
            async {
                if agy_available {
                    self.agy_models().await
                } else {
                    default_models(AdapterKind::Antigravity)
                }
            },
            async {
                if opencode_available {
                    self.opencode_models().await
                } else {
                    default_models(AdapterKind::OpenCode)
                }
            }
        );

        [
            AdapterKind::Antigravity,
            AdapterKind::Claude,
            AdapterKind::ClaudeDesktop,
            AdapterKind::Codex,
            AdapterKind::OpenCode,
        ]
        .into_iter()
        .map(|kind| AdapterInfo {
            id: kind.id().into(),
            display_name: kind.display_name().into(),
            available: map.get(kind.id()).copied().unwrap_or(false),
            models: match kind {
                AdapterKind::Antigravity => agy_models.clone(),
                AdapterKind::OpenCode => opencode_models.clone(),
                _ => default_models(kind),
            },
        })
        .collect()
    }

    async fn agy_models(&self) -> Vec<ModelOption> {
        self.cached_cli_models(
            &self.agy_models_cache,
            "agy",
            "agy",
            AdapterKind::Antigravity,
            Duration::from_secs(15),
            parse_agy_models_output,
        )
        .await
    }

    async fn opencode_models(&self) -> Vec<ModelOption> {
        self.cached_cli_models(
            &self.opencode_models_cache,
            "opencode",
            "opencode",
            AdapterKind::OpenCode,
            Duration::from_secs(2),
            parse_opencode_models_output,
        )
        .await
    }

    async fn cached_cli_models(
        &self,
        cache: &ModelsCache,
        bin_key: &str,
        fallback_bin: &str,
        kind: AdapterKind,
        timeout: Duration,
        parser: fn(&str) -> Vec<ModelOption>,
    ) -> Vec<ModelOption> {
        {
            let guard = cache.lock().await;
            if let Some((ts, ref cached)) = *guard {
                if ts.elapsed() < INSTALLED_CACHE_TTL {
                    return cached.clone();
                }
            }
        }
        let bin = self
            .bins
            .get(bin_key)
            .cloned()
            .unwrap_or_else(|| fallback_bin.into());
        let discovered = probe_cli_models(&bin, timeout, parser).await;
        if discovered.is_empty() {
            let guard = cache.lock().await;
            if let Some((_, ref prev)) = *guard {
                if !prev.is_empty() {
                    return prev.clone();
                }
            }
            return default_models(kind);
        }
        *cache.lock().await = Some((Instant::now(), discovered.clone()));
        discovered
    }

    pub async fn installed_map(&self) -> HashMap<String, bool> {
        {
            let guard = self.installed_cache.lock().await;
            if let Some((ts, ref cached)) = *guard {
                if ts.elapsed() < INSTALLED_CACHE_TTL {
                    return cached.clone();
                }
            }
        }

        let agy_bin = self
            .bins
            .get("agy")
            .cloned()
            .unwrap_or_else(|| "agy".into());
        let claude_bin = self
            .bins
            .get("claude")
            .cloned()
            .unwrap_or_else(|| "claude".into());
        let claude_desktop_bin = self
            .bins
            .get(claude_desktop::ADAPTER_ID)
            .cloned()
            .unwrap_or_else(|| "claude-desktop".into());
        let codex_bin = self
            .bins
            .get("codex")
            .cloned()
            .unwrap_or_else(|| "codex".into());
        let opencode_bin = self
            .bins
            .get("opencode")
            .cloned()
            .unwrap_or_else(|| "opencode".into());

        let (agy_ok, claude_ok, codex_ok, opencode_ok, claude_desktop_ok) = tokio::join!(
            probe_cli(&agy_bin, "--help"),
            probe_cli(&claude_bin, "--version"),
            probe_cli(&codex_bin, "--version"),
            probe_cli(&opencode_bin, "--version"),
            async {
                if claude_desktop::supported_platform() {
                    probe_cli(&claude_desktop_bin, "--version").await
                } else {
                    false
                }
            }
        );

        let mut map = HashMap::with_capacity(5);
        map.insert("agy".into(), agy_ok);
        map.insert("claude".into(), claude_ok);
        map.insert(claude_desktop::ADAPTER_ID.into(), claude_desktop_ok);
        map.insert("codex".into(), codex_ok);
        map.insert("opencode".into(), opencode_ok);

        *self.installed_cache.lock().await = Some((Instant::now(), map.clone()));
        map
    }

    pub fn subscribe(&self) -> broadcast::Receiver<JobEventEnvelope> {
        self.event_tx.subscribe()
    }

    pub fn subscribe_quota_paused(&self) -> broadcast::Receiver<QuotaPausedEvent> {
        self.quota_paused_tx.subscribe()
    }

    pub async fn resolve_approval(&self, approval_id: Uuid, approved: bool) -> bool {
        if let Some(tx) = self.pending_approvals.lock().await.remove(&approval_id) {
            let _ = tx.send(approved);
            return true;
        }
        false
    }

    pub async fn cancel_job(&self, job_id: Uuid) -> bool {
        if let Some(tx) = self.active_cancels.lock().await.remove(&job_id) {
            let _ = tx.send(());
            return true;
        }
        false
    }

    #[allow(clippy::too_many_arguments)]
    pub fn spawn_prompt(
        &self,
        workspace_id: String,
        workspace_root: PathBuf,
        adapter: String,
        model: Option<String>,
        conversation_id: Option<String>,
        prompt: String,
        mode: ApprovalMode,
        ide_ctx: Option<IdeContext>,
        images: Vec<hippo_proto::PromptImage>,
        files: Vec<hippo_proto::PromptFile>,
    ) -> anyhow::Result<(Uuid, String)> {
        if AdapterKind::parse(&adapter).is_none() {
            bail!("unknown adapter '{adapter}'");
        }
        if let Some(ref m) = model {
            let trimmed = m.trim();
            if !trimmed.is_empty() && sanitize_cli_arg_value(Some(trimmed)).is_none() {
                bail!("invalid model identifier");
            }
        }

        let (hippo_conv_id, existing_session) = match conversation_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(cid) => {
                if let Some(agy_id) = cid.strip_prefix(crate::agy_history::AGY_IDE_CONV_PREFIX) {
                    if self.store.get_conversation_meta(cid)?.is_none() {
                        if adapter != "agy" {
                            bail!("Antigravity IDE conversations can only be resumed with the Antigravity adapter");
                        }
                        let summary = crate::agy_history::find_workspace_ide_conversation(
                            &workspace_root,
                            agy_id,
                        )
                        .ok_or_else(|| anyhow::anyhow!("unknown conversation '{cid}'"))?;
                        self.store.import_external_conversation(
                            cid,
                            &workspace_id,
                            "agy",
                            &summary.title,
                            agy_id,
                        )?;
                    }
                } else if let Some(oc_id) =
                    cid.strip_prefix(crate::opencode_history::OPENCODE_SYS_CONV_PREFIX)
                {
                    if self.store.get_conversation_meta(cid)?.is_none() {
                        if adapter != "opencode" {
                            bail!("OpenCode system sessions can only be resumed with the OpenCode adapter");
                        }
                        let summary = crate::opencode_history::find_workspace_opencode_session(
                            &workspace_root,
                            oc_id,
                        )
                        .ok_or_else(|| anyhow::anyhow!("unknown conversation '{cid}'"))?;
                        self.store.import_external_conversation(
                            cid,
                            &workspace_id,
                            "opencode",
                            &summary.title,
                            oc_id,
                        )?;
                    }
                } else if let Some(claude_id) =
                    cid.strip_prefix(crate::claude_history::CLAUDE_SYS_CONV_PREFIX)
                {
                    if self.store.get_conversation_meta(cid)?.is_none() {
                        if adapter != "claude" {
                            bail!(
                                "Claude Code sessions can only be resumed with the Claude adapter"
                            );
                        }
                        let summary = crate::claude_history::find_workspace_claude_session(
                            &workspace_root,
                            claude_id,
                        )
                        .ok_or_else(|| anyhow::anyhow!("unknown conversation '{cid}'"))?;
                        self.store.import_external_conversation(
                            cid,
                            &workspace_id,
                            "claude",
                            &summary.title,
                            claude_id,
                        )?;
                    }
                }
                let meta = self
                    .store
                    .get_conversation_meta(cid)?
                    .ok_or_else(|| anyhow::anyhow!("unknown conversation '{cid}'"))?;
                if meta.0 != workspace_id || meta.1 != adapter {
                    bail!("conversation does not belong to requested workspace or adapter");
                }
                (cid.to_string(), meta.2)
            }
            None => (
                self.store.create_conversation(
                    &workspace_id,
                    &adapter,
                    if prompt.trim().is_empty() && (!images.is_empty() || !files.is_empty()) {
                        if !images.is_empty() && files.is_empty() {
                            "[Image attachment]"
                        } else {
                            "[File attachment]"
                        }
                    } else {
                        &prompt
                    },
                )?,
                None,
            ),
        };
        let _ = self.store.touch_conversation(&hippo_conv_id);

        let job_id = Uuid::new_v4();
        let saved_image_paths = save_prompt_images(job_id, &images)?;
        let saved_file_paths = save_prompt_files(job_id, &files)?;
        let display_prompt = if prompt.trim().is_empty()
            && (!saved_image_paths.is_empty() || !saved_file_paths.is_empty())
        {
            if !saved_image_paths.is_empty() && saved_file_paths.is_empty() {
                "[Image attachment]".to_string()
            } else {
                "[File attachment]".to_string()
            }
        } else {
            prompt.clone()
        };
        self.store.create_job(
            job_id,
            &workspace_id,
            &adapter,
            &hippo_conv_id,
            &display_prompt,
        )?;

        let mut full_prompt = if existing_session.is_none() {
            build_prompt_with_context(&display_prompt, ide_ctx.as_ref())
        } else {
            display_prompt
        };
        if !saved_image_paths.is_empty() {
            full_prompt.push_str("\n\n[Attached images]\n");
            for path in &saved_image_paths {
                full_prompt.push_str(&format!("- {}\n", path.display()));
            }
        }
        if !saved_file_paths.is_empty() {
            full_prompt.push_str("\n\n[Attached files]\n");
            for path in &saved_file_paths {
                full_prompt.push_str(&format!("- {}\n", path.display()));
            }
        }

        let (cancel_tx, cancel_rx) = oneshot::channel();
        let runner = self.clone();
        let ret_conv_id = hippo_conv_id.clone();

        tokio::spawn(async move {
            runner.active_cancels.lock().await.insert(job_id, cancel_tx);
            runner
                .run_job(
                    job_id,
                    workspace_id,
                    workspace_root,
                    adapter,
                    model,
                    hippo_conv_id,
                    existing_session,
                    full_prompt,
                    mode,
                    cancel_rx,
                )
                .await;
            runner.active_cancels.lock().await.remove(&job_id);
        });

        Ok((job_id, ret_conv_id))
    }

    async fn emit(&self, job_id: Uuid, event: JobEvent) {
        if let Ok(env) = self.store.append_event(job_id, &event) {
            let _ = self.event_tx.send(env);
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_job(
        &self,
        job_id: Uuid,
        workspace_id: String,
        workspace_root: PathBuf,
        adapter_name: String,
        model: Option<String>,
        hippo_conv_id: String,
        conversation_id: Option<String>,
        prompt: String,
        mode: ApprovalMode,
        mut cancel_rx: oneshot::Receiver<()>,
    ) {
        let Some(kind) = AdapterKind::parse(&adapter_name) else {
            self.emit(
                job_id,
                JobEvent::Error {
                    message: format!("unknown adapter '{adapter_name}'"),
                },
            )
            .await;
            let _ = self.store.update_job_status(job_id, JobStatus::Failed);
            self.emit(
                job_id,
                JobEvent::StatusChanged {
                    status: JobStatus::Failed,
                },
            )
            .await;
            return;
        };

        let final_outcome = if kind == AdapterKind::ClaudeDesktop {
            // Claude Desktop is a cloud chat UI, not a local coding CLI with
            // permission modes. Run the prompt once and let Claude handle tool
            // access in the desktop app itself.
            self.exec_turn(
                job_id,
                &workspace_id,
                &hippo_conv_id,
                kind,
                &workspace_root,
                &prompt,
                ExecutionPhase::AutoSafe,
                model.as_deref(),
                conversation_id.as_deref(),
                &mut cancel_rx,
            )
            .await
        } else if mode == ApprovalMode::AskBeforeWrite {
            self.emit(
                job_id,
                JobEvent::OutputChunk {
                    text: format!(
                        "[Hippo] Running {} in plan mode before requesting execution approval...\n",
                        kind.display_name()
                    ),
                    is_stderr: false,
                },
            )
            .await;

            let outcome = self
                .exec_turn(
                    job_id,
                    &workspace_id,
                    &hippo_conv_id,
                    kind,
                    &workspace_root,
                    &prompt,
                    ExecutionPhase::Plan,
                    model.as_deref(),
                    conversation_id.as_deref(),
                    &mut cancel_rx,
                )
                .await;
            if outcome.cancelled {
                return;
            }
            if !outcome.succeeded && !outcome.saw_permission_denial {
                outcome
            } else {
                let approval_id = Uuid::new_v4();
                let (app_tx, app_rx) = oneshot::channel();
                self.pending_approvals
                    .lock()
                    .await
                    .insert(approval_id, app_tx);

                let _ = self
                    .store
                    .update_job_status(job_id, JobStatus::WaitingApproval);
                self.emit(
                    job_id,
                    JobEvent::StatusChanged {
                        status: JobStatus::WaitingApproval,
                    },
                )
                .await;
                let bin = self
                    .bins
                    .get(kind.id())
                    .map(String::as_str)
                    .unwrap_or(kind.id());
                let next_conv = outcome
                    .conversation_id
                    .as_deref()
                    .or(conversation_id.as_deref());
                let args = kind
                    .build_args(
                        &prompt,
                        ExecutionPhase::ApprovedFull,
                        model.as_deref(),
                        next_conv,
                    )
                    .join(" ");
                self.emit(
                    job_id,
                    JobEvent::ApprovalRequired {
                        approval_id,
                        title: format!(
                            "Allow {} to edit files & run commands?",
                            kind.display_name()
                        ),
                        command_or_diff: format!("{bin} {args}"),
                    },
                )
                .await;

                let approved = tokio::select! {
                    res = app_rx => res.unwrap_or(false),
                    _ = &mut cancel_rx => {
                        self.pending_approvals.lock().await.remove(&approval_id);
                        self.mark_cancelled(job_id).await;
                        return;
                    }
                };

                if !approved {
                    self.emit(
                        job_id,
                        JobEvent::OutputChunk {
                            text: "\n[Hippo] Execution rejected by user.\n".into(),
                            is_stderr: false,
                        },
                    )
                    .await;
                    self.mark_cancelled(job_id).await;
                    return;
                }

                let _ = self.store.update_job_status(job_id, JobStatus::Running);
                self.emit(
                    job_id,
                    JobEvent::StatusChanged {
                        status: JobStatus::Running,
                    },
                )
                .await;
                self.exec_turn(
                    job_id,
                    &workspace_id,
                    &hippo_conv_id,
                    kind,
                    &workspace_root,
                    &prompt,
                    ExecutionPhase::ApprovedFull,
                    model.as_deref(),
                    next_conv,
                    &mut cancel_rx,
                )
                .await
            }
        } else {
            let phase = match mode {
                ApprovalMode::ReadOnly => ExecutionPhase::Plan,
                ApprovalMode::AutoSafe => ExecutionPhase::AutoSafe,
                ApprovalMode::AskBeforeWrite => unreachable!(),
            };
            self.exec_turn(
                job_id,
                &workspace_id,
                &hippo_conv_id,
                kind,
                &workspace_root,
                &prompt,
                phase,
                model.as_deref(),
                conversation_id.as_deref(),
                &mut cancel_rx,
            )
            .await
        };
        if !final_outcome.succeeded && !final_outcome.cancelled && final_outcome.saw_rate_limit {
            let had_progress = conversation_id.is_some()
                || final_outcome.conversation_id.is_some()
                || final_outcome.has_streamed_text;
            let resume_prompt = if had_progress {
                "Continue".to_string()
            } else {
                prompt
            };
            let _ = self.quota_paused_tx.send(QuotaPausedEvent {
                workspace_id,
                workspace_root,
                conversation_id: hippo_conv_id.clone(),
                adapter: adapter_name,
                model,
                mode,
                resume_prompt,
                reset_hint: final_outcome.reset_hint,
            });
        }
        let _ = self.store.touch_conversation(&hippo_conv_id);
    }

    #[allow(clippy::too_many_arguments)]
    async fn exec_turn(
        &self,
        job_id: Uuid,
        workspace_id: &str,
        hippo_conv_id: &str,
        kind: AdapterKind,
        workspace_root: &Path,
        prompt: &str,
        phase: ExecutionPhase,
        model: Option<&str>,
        conversation_id: Option<&str>,
        cancel_rx: &mut oneshot::Receiver<()>,
    ) -> ExecOutcome {
        if kind == AdapterKind::ClaudeDesktop {
            return self
                .exec_claude_desktop_turn(
                    job_id,
                    hippo_conv_id,
                    workspace_root,
                    prompt,
                    model,
                    conversation_id,
                    cancel_rx,
                )
                .await;
        }
        if kind == AdapterKind::Antigravity {
            return self
                .exec_persistent_agy_turn(
                    job_id,
                    workspace_id,
                    hippo_conv_id,
                    workspace_root,
                    prompt,
                    phase,
                    model,
                    conversation_id,
                    cancel_rx,
                )
                .await;
        }
        self.exec_oneshot_adapter(
            job_id,
            workspace_id,
            hippo_conv_id,
            kind,
            workspace_root,
            prompt,
            phase,
            model,
            conversation_id,
            cancel_rx,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn exec_claude_desktop_turn(
        &self,
        job_id: Uuid,
        hippo_conv_id: &str,
        workspace_root: &Path,
        prompt: &str,
        model: Option<&str>,
        conversation_id: Option<&str>,
        cancel_rx: &mut oneshot::Receiver<()>,
    ) -> ExecOutcome {
        if !claude_desktop::supported_platform() {
            return self
                .fail_job(
                    job_id,
                    "Claude Desktop UI automation is currently supported on Linux only".into(),
                )
                .await;
        }

        let normalized_conv = match conversation_id {
            Some(raw) => match claude_desktop::normalize_chat_id(raw) {
                Some(id) => Some(id),
                None => {
                    return self
                        .fail_job(
                            job_id,
                            format!("invalid Claude Desktop conversation id '{raw}'"),
                        )
                        .await;
                }
            },
            None => None,
        };

        // Claude Desktop exposes one shared GUI, so serialize automated turns.
        let lock = self.claude_desktop_lock.clone();
        let _desktop_guard = tokio::select! {
            guard = lock.lock() => guard,
            _ = &mut *cancel_rx => {
                self.mark_cancelled(job_id).await;
                return ExecOutcome { cancelled: true, ..Default::default() };
            }
        };

        let bin = self
            .bins
            .get(claude_desktop::ADAPTER_ID)
            .cloned()
            .unwrap_or_else(|| "claude-desktop".into());
        let payload = serde_json::json!({
            "conversation_id": normalized_conv,
            "prompt": prompt,
            "bin": bin,
        })
        .to_string();

        let mut cmd = Command::new("python3");
        cmd.arg("-u")
            .arg("-c")
            .arg(claude_desktop::UI_SCRIPT)
            .current_dir(workspace_root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);

        let mut child = match cmd.spawn() {
            Ok(child) => child,
            Err(e) => {
                return self
                    .fail_job(
                        job_id,
                        format!("failed to launch Claude Desktop UI helper: {e}"),
                    )
                    .await;
            }
        };

        if let Some(mut stdin) = child.stdin.take() {
            if let Err(e) = stdin.write_all(payload.as_bytes()).await {
                let _ = child.kill().await;
                return self
                    .fail_job(
                        job_id,
                        format!("failed to send prompt to Claude Desktop UI helper: {e}"),
                    )
                    .await;
            }
            let _ = stdin.flush().await;
        }

        let stdout = match child.stdout.take() {
            Some(stdout) => stdout,
            None => {
                let _ = child.kill().await;
                return self
                    .fail_job(
                        job_id,
                        "Claude Desktop UI helper did not expose stdout".into(),
                    )
                    .await;
            }
        };
        let stderr = child.stderr.take();
        let stderr_task = tokio::spawn(async move {
            let Some(stderr) = stderr else {
                return String::new();
            };
            let mut lines = BufReader::new(stderr).lines();
            let mut buf = String::new();
            while let Ok(Some(line)) = lines.next_line().await {
                if buf.len() < 4096 {
                    buf.push_str(&line);
                    buf.push('\n');
                }
            }
            buf
        });

        let mut out_lines = BufReader::new(stdout).lines();
        let mut tracker = TurnTracker {
            discovered_conv_id: normalized_conv,
            ..Default::default()
        };
        let mut coalescer = ChunkCoalescer::new(self.store.clone(), self.event_tx.clone(), job_id);
        let mut flush_tick = tokio::time::interval(CHUNK_FLUSH_INTERVAL);
        flush_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut emitted_error = false;

        loop {
            tokio::select! {
                _ = &mut *cancel_rx => {
                    coalescer.flush().await;
                    terminate_claude_desktop_helper(&mut child).await;
                    let _ = tokio::time::timeout(Duration::from_secs(2), stderr_task).await;
                    self.mark_cancelled(job_id).await;
                    return ExecOutcome { cancelled: true, ..Default::default() };
                }
                _ = flush_tick.tick() => {
                    coalescer.flush().await;
                }
                line = out_lines.next_line() => {
                    match line {
                        Ok(Some(raw)) => {
                            match claude_desktop::parse_ui_event(&raw) {
                                UiEvent::ChatId(raw_id) => {
                                    if let Some(chat_id) = claude_desktop::normalize_chat_id(&raw_id) {
                                        tracker.discovered_conv_id = Some(chat_id.clone());
                                        if let Err(e) = self
                                            .store
                                            .set_conversation_external_id(hippo_conv_id, &chat_id)
                                        {
                                            warn!("failed to persist Claude Desktop chat id: {}", e);
                                        }
                                    }
                                }
                                UiEvent::Text(text) => {
                                    tracker.has_streamed_text = true;
                                    coalescer
                                        .emit_event(JobEvent::OutputChunk {
                                            text,
                                            is_stderr: false,
                                        })
                                        .await;
                                }
                                UiEvent::Error(message) => {
                                    tracker.turn_error = true;
                                    emitted_error = true;
                                    tracker.observe_rate_limit(
                                        self,
                                        AdapterKind::ClaudeDesktop,
                                        model,
                                        &message,
                                    );
                                    coalescer
                                        .emit_event(JobEvent::Error { message })
                                        .await;
                                }
                                UiEvent::Done | UiEvent::Ignore => {}
                            }
                        }
                        Ok(None) | Err(_) => break,
                    }
                }
            }
        }
        coalescer.flush().await;

        let status = match tokio::time::timeout(Duration::from_secs(15), child.wait()).await {
            Ok(Ok(status)) => status,
            Ok(Err(e)) => {
                warn!("failed waiting for Claude Desktop UI helper: {}", e);
                tracker.turn_error = true;
                coalescer
                    .emit_event(JobEvent::Error {
                        message: format!("failed waiting for Claude Desktop UI helper: {e}"),
                    })
                    .await;
                coalescer.flush().await;
                return tracker
                    .finalize(
                        self,
                        job_id,
                        AdapterKind::ClaudeDesktop,
                        ExecutionPhase::AutoSafe,
                        model,
                        1,
                    )
                    .await;
            }
            Err(_) => {
                terminate_claude_desktop_helper(&mut child).await;
                tracker.turn_error = true;
                coalescer
                    .emit_event(JobEvent::Error {
                        message: "Claude Desktop UI helper did not exit after finishing".into(),
                    })
                    .await;
                coalescer.flush().await;
                return tracker
                    .finalize(
                        self,
                        job_id,
                        AdapterKind::ClaudeDesktop,
                        ExecutionPhase::AutoSafe,
                        model,
                        1,
                    )
                    .await;
            }
        };
        let code = status.code().unwrap_or(1);
        let stderr_text = tokio::time::timeout(Duration::from_secs(1), stderr_task)
            .await
            .ok()
            .and_then(|res| res.ok())
            .unwrap_or_default();
        if code != 0 && !emitted_error {
            tracker.turn_error = true;
            let message = if stderr_text.trim().is_empty() {
                format!("Claude Desktop UI automation exited with code {code}")
            } else {
                format!(
                    "Claude Desktop UI automation failed: {}",
                    stderr_text.trim().chars().take(500).collect::<String>()
                )
            };
            tracker.observe_rate_limit(self, AdapterKind::ClaudeDesktop, model, &message);
            coalescer.emit_event(JobEvent::Error { message }).await;
            coalescer.flush().await;
        }

        tracker
            .finalize(
                self,
                job_id,
                AdapterKind::ClaudeDesktop,
                ExecutionPhase::AutoSafe,
                model,
                code,
            )
            .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn exec_persistent_agy_turn(
        &self,
        job_id: Uuid,
        workspace_id: &str,
        hippo_conv_id: &str,
        workspace_root: &Path,
        prompt: &str,
        phase: ExecutionPhase,
        model: Option<&str>,
        conversation_id: Option<&str>,
        cancel_rx: &mut oneshot::Receiver<()>,
    ) -> ExecOutcome {
        let phase_tag = match phase {
            ExecutionPhase::Plan => "plan",
            ExecutionPhase::AutoSafe => "auto_safe",
            ExecutionPhase::ApprovedFull => "approved_full",
        };
        let key = AgyPoolKey {
            workspace_id: workspace_id.to_string(),
            conversation_id: hippo_conv_id.to_string(),
            phase: phase_tag,
            model: model.unwrap_or("").to_string(),
        };

        let mut sess_opt = self.agy_pool.lock().await.remove(&key);
        if let Some(ref mut existing) = sess_opt {
            if let Ok(Some(_)) = existing.child.try_wait() {
                sess_opt = None;
            }
        }

        let mut sess = match sess_opt {
            Some(s) => {
                info!("reusing warm agy session for workspace {}", workspace_id);
                s
            }
            None => {
                {
                    let mut pool = self.agy_pool.lock().await;
                    let stale: Vec<AgyPoolKey> = pool
                        .keys()
                        .filter(|k| k.workspace_id == workspace_id)
                        .cloned()
                        .collect();
                    for k in stale {
                        if let Some(mut old) = pool.remove(&k) {
                            kill_process_tree(old.child.id());
                            let _ = old.child.kill().await;
                        }
                    }
                }

                let bin = self.bins.get("agy").map(String::as_str).unwrap_or("agy");
                let args = AdapterKind::build_persistent_agy_args(phase, model, conversation_id);
                info!("spawning persistent agy ({}) in {:?}", bin, workspace_root);
                let mut cmd = command_for_cli(bin);
                cmd.current_dir(workspace_root)
                    .args(&args)
                    .stdin(Stdio::piped())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::piped())
                    .kill_on_drop(true);
                #[cfg(unix)]
                cmd.process_group(0);

                let mut child = match cmd.spawn() {
                    Ok(c) => c,
                    Err(e) => {
                        error!("failed to spawn {}: {}", bin, e);
                        return self
                            .fail_job(job_id, format!("failed to launch '{bin}': {e}"))
                            .await;
                    }
                };
                let stdin = child.stdin.take().expect("stdin piped");
                let stdout = child.stdout.take().expect("stdout piped");
                let stderr = child.stderr.take().expect("stderr piped");
                let (err_tx, err_rx) = tokio::sync::mpsc::unbounded_channel();
                tokio::spawn(async move {
                    let mut lines = BufReader::new(stderr).lines();
                    while let Ok(Some(l)) = lines.next_line().await {
                        if err_tx.send(l).is_err() {
                            break;
                        }
                    }
                });
                PersistentAgySession {
                    child,
                    stdin,
                    out_lines: BufReader::new(stdout).lines(),
                    stderr_rx: err_rx,
                }
            }
        };

        let input_msg = serde_json::json!({
            "event": "user",
            "message": { "content": prompt }
        });
        let payload = format!("{input_msg}\n");
        if let Err(e) = sess.stdin.write_all(payload.as_bytes()).await {
            warn!("failed writing to warm agy stdin: {}", e);
            kill_process_tree(sess.child.id());
            let _ = sess.child.kill().await;
            return self
                .fail_job(job_id, format!("failed sending prompt to agy: {e}"))
                .await;
        }
        let _ = sess.stdin.flush().await;

        let mut tracker = TurnTracker::default();
        let mut process_alive = true;
        let mut coalescer = ChunkCoalescer::new(self.store.clone(), self.event_tx.clone(), job_id);
        let mut flush_tick = tokio::time::interval(CHUNK_FLUSH_INTERVAL);
        flush_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

        loop {
            while let Ok(err_line) = sess.stderr_rx.try_recv() {
                tracker
                    .handle_stderr_line(
                        self,
                        AdapterKind::Antigravity,
                        model,
                        &err_line,
                        &mut coalescer,
                    )
                    .await;
            }

            tokio::select! {
                _ = &mut *cancel_rx => {
                    coalescer.flush().await;
                    kill_process_tree(sess.child.id());
                    let _ = sess.child.kill().await;
                    self.mark_cancelled(job_id).await;
                    return ExecOutcome { cancelled: true, ..Default::default() };
                }
                _ = flush_tick.tick() => {
                    coalescer.flush().await;
                }
                err_opt = sess.stderr_rx.recv() => {
                    if let Some(err_line) = err_opt {
                        tracker
                            .handle_stderr_line(self, AdapterKind::Antigravity, model, &err_line, &mut coalescer)
                            .await;
                    }
                }
                line_res = sess.out_lines.next_line() => {
                    match line_res {
                        Ok(Some(l)) => {
                            if tracker
                                .handle_stdout_line(
                                    self,
                                    AdapterKind::Antigravity,
                                    hippo_conv_id,
                                    model,
                                    &l,
                                    &mut coalescer,
                                )
                                .await
                            {
                                break;
                            }
                        }
                        _ => {
                            process_alive = false;
                            break;
                        }
                    }
                }
            }
        }

        while let Ok(err_line) = sess.stderr_rx.try_recv() {
            tracker
                .handle_stderr_line(
                    self,
                    AdapterKind::Antigravity,
                    model,
                    &err_line,
                    &mut coalescer,
                )
                .await;
        }
        coalescer.flush().await;

        let code = if process_alive && !tracker.turn_error {
            0
        } else {
            1
        };
        if process_alive {
            self.agy_pool.lock().await.insert(key, sess);
        } else {
            kill_process_tree(sess.child.id());
            let _ = sess.child.kill().await;
        }

        tracker
            .finalize(self, job_id, AdapterKind::Antigravity, phase, model, code)
            .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn exec_oneshot_adapter(
        &self,
        job_id: Uuid,
        _workspace_id: &str,
        hippo_conv_id: &str,
        kind: AdapterKind,
        workspace_root: &Path,
        prompt: &str,
        phase: ExecutionPhase,
        model: Option<&str>,
        conversation_id: Option<&str>,
        cancel_rx: &mut oneshot::Receiver<()>,
    ) -> ExecOutcome {
        let bin = self
            .bins
            .get(kind.id())
            .map(String::as_str)
            .unwrap_or(kind.id());
        let args = kind.build_args(prompt, phase, model, conversation_id);
        info!(
            "spawning {} ({}) in {:?} (resume={})",
            kind.id(),
            bin,
            workspace_root,
            conversation_id.is_some()
        );

        let mut cmd = command_for_cli(bin);
        cmd.current_dir(workspace_root)
            .args(&args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        #[cfg(unix)]
        cmd.process_group(0);

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                error!("failed to spawn {}: {}", bin, e);
                return self
                    .fail_job(job_id, format!("failed to launch '{bin}': {e}"))
                    .await;
            }
        };

        let child_pid = child.id();
        let stdout = child.stdout.take().expect("stdout piped");
        let stderr = child.stderr.take().expect("stderr piped");
        let mut out_lines = BufReader::new(stdout).lines();
        let mut err_lines = BufReader::new(stderr).lines();

        let mut tracker = TurnTracker::default();
        let mut out_eof = false;
        let mut err_eof = false;
        let mut coalescer = ChunkCoalescer::new(self.store.clone(), self.event_tx.clone(), job_id);
        let mut flush_tick = tokio::time::interval(CHUNK_FLUSH_INTERVAL);
        flush_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

        loop {
            if out_eof && err_eof {
                break;
            }
            tokio::select! {
                _ = &mut *cancel_rx => {
                    coalescer.flush().await;
                    kill_process_tree(child_pid);
                    let _ = child.kill().await;
                    self.mark_cancelled(job_id).await;
                    return ExecOutcome { cancelled: true, ..Default::default() };
                }
                _ = flush_tick.tick() => {
                    coalescer.flush().await;
                }
                line = out_lines.next_line(), if !out_eof => {
                    match line {
                        Ok(Some(l)) => {
                            let _ = tracker
                                .handle_stdout_line(
                                    self,
                                    kind,
                                    hippo_conv_id,
                                    model,
                                    &l,
                                    &mut coalescer,
                                )
                                .await;
                        }
                        _ => out_eof = true,
                    }
                }
                line = err_lines.next_line(), if !err_eof => {
                    match line {
                        Ok(Some(l)) => {
                            tracker
                                .handle_stderr_line(self, kind, model, &l, &mut coalescer)
                                .await;
                        }
                        _ => err_eof = true,
                    }
                }
            }
        }
        coalescer.flush().await;

        let status = child.wait().await;
        let code = status.map(|s| s.code().unwrap_or(-1)).unwrap_or(-1);
        tracker
            .finalize(self, job_id, kind, phase, model, code)
            .await
    }

    async fn fail_job(&self, job_id: Uuid, message: String) -> ExecOutcome {
        self.emit(job_id, JobEvent::Error { message }).await;
        if let Err(e) = self.store.update_job_status(job_id, JobStatus::Failed) {
            warn!("failed to mark job {} failed: {}", job_id, e);
        }
        self.emit(
            job_id,
            JobEvent::StatusChanged {
                status: JobStatus::Failed,
            },
        )
        .await;
        ExecOutcome::default()
    }

    async fn mark_cancelled(&self, job_id: Uuid) {
        if let Err(e) = self.store.update_job_status(job_id, JobStatus::Cancelled) {
            warn!("failed to mark job {} cancelled: {}", job_id, e);
        }
        self.emit(
            job_id,
            JobEvent::StatusChanged {
                status: JobStatus::Cancelled,
            },
        )
        .await;
    }
}

#[derive(Default)]
struct TurnTracker {
    input_tokens: Option<u64>,
    output_tokens: Option<u64>,
    discovered_conv_id: Option<String>,
    has_streamed_text: bool,
    saw_permission_denial: bool,
    saw_rate_limit: bool,
    reset_hint: Option<chrono::DateTime<chrono::Utc>>,
    turn_error: bool,
}

impl TurnTracker {
    fn observe_rate_limit(
        &mut self,
        runner: &JobRunner,
        kind: AdapterKind,
        model: Option<&str>,
        msg: &str,
    ) {
        if is_rate_limit_msg(msg) {
            self.saw_rate_limit = true;
            let hint = parse_rate_limit_reset_hint(msg, chrono::Utc::now());
            if hint.is_some() && self.reset_hint.is_none() {
                self.reset_hint = hint;
            }
            let key = model.map(|m| format!("{}:{m}", kind.id()));
            runner.quota.observe_rate_limit(
                key.as_deref().unwrap_or(kind.id()),
                hint,
                msg.to_string(),
            );
        }
    }

    async fn handle_stderr_line(
        &mut self,
        runner: &JobRunner,
        kind: AdapterKind,
        model: Option<&str>,
        line: &str,
        coalescer: &mut ChunkCoalescer,
    ) {
        self.observe_rate_limit(runner, kind, model, line);
        if is_permission_denial_msg(line) {
            self.saw_permission_denial = true;
        }
        coalescer.push_chunk(&format!("{line}\n"), true).await;
    }

    async fn handle_stdout_line(
        &mut self,
        runner: &JobRunner,
        kind: AdapterKind,
        hippo_conv_id: &str,
        model: Option<&str>,
        line: &str,
        coalescer: &mut ChunkCoalescer,
    ) -> bool {
        let parsed = parse_adapter_stream_line(kind, line);
        if let Some(cid) = parsed.conversation_id {
            self.discovered_conv_id = Some(cid.clone());
            if let Err(e) = runner
                .store
                .set_conversation_external_id(hippo_conv_id, &cid)
            {
                warn!("failed to persist external session id: {}", e);
            }
        }
        if parsed.accumulate_tokens {
            if let Some(add_in) = parsed.input_tokens {
                self.input_tokens = Some(self.input_tokens.unwrap_or(0) + add_in);
            }
            if let Some(add_out) = parsed.output_tokens {
                self.output_tokens = Some(self.output_tokens.unwrap_or(0) + add_out);
            }
        } else {
            if parsed.input_tokens.is_some() {
                self.input_tokens = parsed.input_tokens;
            }
            if parsed.output_tokens.is_some() {
                self.output_tokens = parsed.output_tokens;
            }
        }
        if let Some(event) = parsed.event {
            match &event {
                JobEvent::OutputChunk {
                    is_stderr: false,
                    text,
                } if !text.is_empty() => {
                    self.has_streamed_text = true;
                    if is_permission_denial_msg(text) {
                        self.saw_permission_denial = true;
                    }
                    if is_rate_limit_msg(text) {
                        self.observe_rate_limit(runner, kind, model, text);
                    }
                }
                JobEvent::Error { message } => {
                    self.turn_error = true;
                    self.observe_rate_limit(runner, kind, model, message);
                    if is_permission_denial_msg(message) {
                        self.saw_permission_denial = true;
                    }
                }
                _ => {}
            }
            coalescer.emit_event(event).await;
        }
        if !self.has_streamed_text {
            if let Some(final_txt) = parsed.final_response {
                if !final_txt.is_empty() {
                    self.has_streamed_text = true;
                    if is_permission_denial_msg(&final_txt) {
                        self.saw_permission_denial = true;
                    }
                    coalescer.push_chunk(&final_txt, false).await;
                }
            }
        }
        parsed.is_result
    }

    async fn finalize(
        self,
        runner: &JobRunner,
        job_id: Uuid,
        kind: AdapterKind,
        phase: ExecutionPhase,
        model: Option<&str>,
        code: i32,
    ) -> ExecOutcome {
        let recorded_model = model.filter(|m| !m.trim().is_empty()).or(Some("Default"));
        runner.quota.record_completion(
            kind.id(),
            recorded_model,
            self.input_tokens,
            self.output_tokens,
        );

        let succeeded =
            code == 0 && !self.saw_permission_denial && !(self.saw_rate_limit && self.turn_error);
        let final_status = if succeeded {
            JobStatus::Completed
        } else {
            JobStatus::Failed
        };
        if !(phase == ExecutionPhase::Plan && self.saw_permission_denial) {
            if let Err(e) = runner.store.update_job_status(job_id, final_status) {
                warn!("failed to update job {} status: {}", job_id, e);
            }
            runner
                .emit(
                    job_id,
                    JobEvent::Completed {
                        exit_code: code,
                        input_tokens: self.input_tokens,
                        output_tokens: self.output_tokens,
                    },
                )
                .await;
            runner
                .emit(
                    job_id,
                    JobEvent::StatusChanged {
                        status: final_status,
                    },
                )
                .await;
        }
        ExecOutcome {
            succeeded,
            cancelled: false,
            saw_permission_denial: self.saw_permission_denial,
            saw_rate_limit: self.saw_rate_limit,
            has_streamed_text: self.has_streamed_text,
            reset_hint: self.reset_hint,
            conversation_id: self.discovered_conv_id,
        }
    }
}

#[cfg(windows)]
fn command_for_cli(bin: &str) -> Command {
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let lower = bin.to_ascii_lowercase();
    let mut cmd = if lower.ends_with(".cmd") || lower.ends_with(".bat") {
        let mut c = Command::new("cmd");
        c.args(["/C", bin]);
        c
    } else {
        Command::new(bin)
    };
    cmd.creation_flags(CREATE_NO_WINDOW);
    cmd
}

#[cfg(not(windows))]
fn command_for_cli(bin: &str) -> Command {
    Command::new(bin)
}

async fn probe_cli(bin: &str, flag: &str) -> bool {
    let fut = command_for_cli(bin)
        .arg(flag)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .status();
    match tokio::time::timeout(Duration::from_secs(5), fut).await {
        Ok(Ok(s)) => s.success(),
        _ => false,
    }
}

async fn probe_cli_models(
    bin: &str,
    timeout: Duration,
    parser: fn(&str) -> Vec<ModelOption>,
) -> Vec<ModelOption> {
    let fut = command_for_cli(bin)
        .arg("models")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .output();
    match tokio::time::timeout(timeout, fut).await {
        Ok(Ok(out)) if out.status.success() => parser(&String::from_utf8_lossy(&out.stdout)),
        _ => Vec::new(),
    }
}

pub fn parse_agy_models_output(raw: &str) -> Vec<ModelOption> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for line in raw.lines() {
        let last_cr = line.rsplit('\r').next().unwrap_or("");
        let trimmed = last_cr.trim();
        if trimmed.is_empty() || trimmed.starts_with("Fetching") {
            continue;
        }
        let Some((id_raw, label_raw)) = trimmed.split_once(char::is_whitespace) else {
            continue;
        };
        let id = id_raw.trim();
        let label = label_raw.trim();
        if id.is_empty()
            || label.is_empty()
            || id.starts_with('-')
            || !id
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.' | '/'))
        {
            continue;
        }
        if seen.insert(id.to_string()) {
            out.push(ModelOption {
                id: id.to_string(),
                label: label.to_string(),
            });
        }
    }
    out
}

pub fn parse_opencode_models_output(raw: &str) -> Vec<ModelOption> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty()
            || !trimmed.contains('/')
            || trimmed.starts_with('-')
            || trimmed.chars().any(|c| c.is_whitespace() || c.is_control())
        {
            continue;
        }
        if seen.insert(trimmed.to_string()) {
            out.push(ModelOption {
                id: trimmed.to_string(),
                label: format_opencode_model_label(trimmed),
            });
        }
    }
    out
}

fn format_opencode_model_label(id: &str) -> String {
    if let Some((provider, model)) = id.split_once('/') {
        format!("{provider} • {}", humanize_model_name(model))
    } else {
        humanize_model_name(id)
    }
}

#[derive(Debug, Default)]
struct ExecOutcome {
    succeeded: bool,
    cancelled: bool,
    saw_permission_denial: bool,
    saw_rate_limit: bool,
    has_streamed_text: bool,
    reset_hint: Option<chrono::DateTime<chrono::Utc>>,
    conversation_id: Option<String>,
}

#[derive(Debug, Default)]
pub struct ParsedLine {
    pub event: Option<JobEvent>,
    pub input_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
    pub accumulate_tokens: bool,
    pub final_response: Option<String>,
    pub conversation_id: Option<String>,
    pub is_result: bool,
}

fn default_models(kind: AdapterKind) -> Vec<ModelOption> {
    match kind {
        AdapterKind::Antigravity => vec![
            ModelOption {
                id: "gemini-4-hydrogen-high".into(),
                label: "Gemini 4 Hydrogen (High)".into(),
            },
            ModelOption {
                id: "gemini-4-hydrogen-xhigh".into(),
                label: "Gemini 4 Hydrogen (XHigh)".into(),
            },
            ModelOption {
                id: "gemini-4-hydrogen-medium".into(),
                label: "Gemini 4 Hydrogen (Medium)".into(),
            },
            ModelOption {
                id: "gemini-4-hydrogen-low".into(),
                label: "Gemini 4 Hydrogen (Low)".into(),
            },
            ModelOption {
                id: "gemini-helium-high".into(),
                label: "Gemini Helium (High)".into(),
            },
            ModelOption {
                id: "gemini-helium-xhigh".into(),
                label: "Gemini Helium (XHigh)".into(),
            },
            ModelOption {
                id: "gemini-helium-medium".into(),
                label: "Gemini Helium (Medium)".into(),
            },
            ModelOption {
                id: "gemini-helium-low".into(),
                label: "Gemini Helium (Low)".into(),
            },
        ],
        AdapterKind::Claude => vec![
            ModelOption {
                id: "sonnet".into(),
                label: "Claude Sonnet (Latest)".into(),
            },
            ModelOption {
                id: "opus".into(),
                label: "Claude Opus (Latest)".into(),
            },
            ModelOption {
                id: "haiku".into(),
                label: "Claude Haiku (Latest)".into(),
            },
            ModelOption {
                id: "opusplan".into(),
                label: "Opus Plan + Sonnet Execute".into(),
            },
        ],
        // Claude Desktop chooses its own model in the app UI; there is no
        // reliable local model list to offer from the adapter.
        AdapterKind::ClaudeDesktop => Vec::new(),
        AdapterKind::Codex => vec![
            ModelOption {
                id: "gpt-5-codex".into(),
                label: "GPT-5 Codex".into(),
            },
            ModelOption {
                id: "gpt-5.2-codex".into(),
                label: "GPT-5.2 Codex".into(),
            },
        ],
        AdapterKind::OpenCode => vec![
            ModelOption {
                id: "opencode/big-pickle".into(),
                label: "opencode • Big Pickle".into(),
            },
            ModelOption {
                id: "opencode/deepseek-v4.1-flash-free".into(),
                label: "opencode • Deepseek V4.1 Flash Free".into(),
            },
            ModelOption {
                id: "opencode/mimo-v2.6-flash-free".into(),
                label: "opencode • Mimo V2.6 Flash Free".into(),
            },
        ],
    }
}

fn humanize_model_name(raw: &str) -> String {
    let cleaned = raw.split(':').next_back().unwrap_or(raw).trim();
    cleaned
        .split(['-', '_'])
        .filter(|p| !p.is_empty())
        .map(|part| {
            let mut chars = part.chars();
            match chars.next() {
                Some(first) => format!("{}{}", first.to_uppercase(), chars.as_str()),
                None => String::new(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn is_permission_denial_msg(msg: &str) -> bool {
    let lower = msg.to_lowercase();
    lower.contains("auto denied")
        || lower.contains("auto-denied")
        || lower.contains("headless cannot prompt")
        || lower.contains("command permission")
}

async fn terminate_claude_desktop_helper(child: &mut Child) {
    #[cfg(unix)]
    if let Some(pid) = child.id() {
        unsafe {
            libc::kill(pid as libc::pid_t, libc::SIGTERM);
        }
    }
    if tokio::time::timeout(Duration::from_secs(6), child.wait())
        .await
        .is_err()
    {
        let _ = child.start_kill();
        let _ = child.wait().await;
    }
}

pub(crate) fn kill_process_tree(pid: Option<u32>) {
    let Some(pid) = pid else { return };
    #[cfg(unix)]
    {
        let pgid = -(pid as libc::pid_t);
        unsafe {
            libc::kill(pgid, libc::SIGTERM);
        }
    }
    #[cfg(windows)]
    {
        let _ = std::process::Command::new("taskkill")
            .args(["/F", "/T", "/PID", &pid.to_string()])
            .status();
    }
}

fn is_rate_limit_msg(msg: &str) -> bool {
    let lower = msg.to_lowercase();
    lower.contains("429")
        || lower.contains("quota")
        || lower.contains("rate limit")
        || lower.contains("rate_limit")
        || lower.contains("usage limit")
        || lower.contains("too many requests")
        || lower.contains("resource_exhausted")
        || lower.contains("limit reached")
        || lower.contains("credit balance")
}

fn parse_rate_limit_reset_hint(
    msg: &str,
    now: chrono::DateTime<chrono::Utc>,
) -> Option<chrono::DateTime<chrono::Utc>> {
    let lower = msg.to_lowercase();
    for marker in [
        "try again in ",
        "retry after ",
        "retry in ",
        "wait ",
        "resets in ",
    ] {
        let Some(pos) = lower.find(marker) else {
            continue;
        };
        let rest = &lower[pos + marker.len()..];
        let mut secs: i64 = 0;
        let mut num_buf = String::new();
        for ch in rest.chars() {
            if ch.is_ascii_digit() {
                num_buf.push(ch);
            } else if !num_buf.is_empty() {
                let Ok(val) = num_buf.parse::<i64>() else {
                    break;
                };
                num_buf.clear();
                match ch {
                    'h' => secs += val * 3600,
                    'm' => secs += val * 60,
                    's' => secs += val,
                    ' ' | ',' => continue,
                    _ => break,
                }
            } else if ch != ' ' {
                break;
            }
        }
        if secs > 0 {
            return Some(now + chrono::Duration::seconds(secs));
        }
    }
    None
}

fn sanitize_context_field(s: &str, max_len: usize) -> String {
    s.chars()
        .filter(|c| !c.is_control() || *c == '\n')
        .take(max_len)
        .collect()
}

fn save_prompt_images(
    job_id: Uuid,
    images: &[hippo_proto::PromptImage],
) -> anyhow::Result<Vec<PathBuf>> {
    use base64::Engine as _;

    if images.is_empty() {
        return Ok(Vec::new());
    }
    if images.len() > 4 {
        bail!("at most 4 images can be attached per prompt");
    }

    let upload_dir = std::env::temp_dir()
        .join("hippo-uploads")
        .join(job_id.to_string());
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&upload_dir)?;

    let mut out = Vec::with_capacity(images.len());
    for (idx, img) in images.iter().enumerate() {
        let ext = match img.mime_type.trim().to_ascii_lowercase().as_str() {
            "image/png" => "png",
            "image/jpeg" | "image/jpg" => "jpg",
            "image/webp" => "webp",
            "image/gif" => "gif",
            other => bail!("unsupported image MIME type '{other}'"),
        };
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(img.data_b64.trim())
            .map_err(|e| anyhow::anyhow!("invalid image base64: {e}"))?;
        if decoded.is_empty() {
            bail!("attached image is empty");
        }
        if decoded.len() > 2 * 1024 * 1024 {
            bail!("attached image exceeds 2 MB limit");
        }
        let stem: String = img
            .filename
            .rsplit(['/', '\\'])
            .next()
            .unwrap_or("image")
            .split('.')
            .next()
            .unwrap_or("image")
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                    c
                } else {
                    '_'
                }
            })
            .take(32)
            .collect();
        let safe_stem = if stem.is_empty() { "image" } else { &stem };
        let path = upload_dir.join(format!("img_{}_{}.{}", idx + 1, safe_stem, ext));
        std::fs::write(&path, decoded)?;
        out.push(path);
    }
    Ok(out)
}

fn save_prompt_files(
    job_id: Uuid,
    files: &[hippo_proto::PromptFile],
) -> anyhow::Result<Vec<PathBuf>> {
    use base64::Engine as _;

    if files.is_empty() {
        return Ok(Vec::new());
    }
    if files.len() > 4 {
        bail!("at most 4 files can be attached per prompt");
    }

    let upload_dir = std::env::temp_dir()
        .join("hippo-uploads")
        .join(job_id.to_string());
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&upload_dir)?;

    let mut out = Vec::with_capacity(files.len());
    for (idx, file) in files.iter().enumerate() {
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(file.data_b64.trim())
            .map_err(|e| anyhow::anyhow!("invalid file base64: {e}"))?;
        if decoded.is_empty() {
            bail!("attached file is empty");
        }
        if decoded.len() > 2 * 1024 * 1024 {
            bail!("attached file exceeds 2 MB limit");
        }
        let raw_name = file
            .filename
            .rsplit(['/', '\\'])
            .next()
            .unwrap_or("attachment.bin");
        let sanitized: String = raw_name
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' {
                    c
                } else {
                    '_'
                }
            })
            .take(64)
            .collect();
        let trimmed = sanitized.trim_start_matches('.');
        let safe_name = if trimmed.is_empty() {
            "attachment.bin"
        } else {
            trimmed
        };
        let path = upload_dir.join(format!("file_{}_{}", idx + 1, safe_name));
        std::fs::write(&path, decoded)?;
        out.push(path);
    }
    Ok(out)
}

fn build_prompt_with_context(prompt: &str, ctx: Option<&IdeContext>) -> String {
    let Some(c) = ctx else {
        return prompt.to_string();
    };
    let mut prefix = format!(
        "<ide_context untrusted=\"true\">\nEditor: {}\n",
        sanitize_context_field(&c.editor, 128)
    );
    if let Some(ref f) = c.active_file {
        prefix.push_str(&format!(
            "Active file: {}\n",
            sanitize_context_field(f, 512)
        ));
    }
    if !c.diagnostics_summary.is_empty() {
        prefix.push_str("Diagnostics:\n");
        for d in c.diagnostics_summary.iter().take(10) {
            prefix.push_str(&format!("- {}\n", sanitize_context_field(d, 512)));
        }
    }
    prefix.push_str("</ide_context>\n\n");
    format!("{prefix}{prompt}")
}

/// Parses one JSONL line from Antigravity, Claude, Codex, or OpenCode CLI headless streams.
pub fn parse_adapter_stream_line(kind: AdapterKind, line: &str) -> ParsedLine {
    let Ok(val) = serde_json::from_str::<Value>(line) else {
        if line.trim().is_empty() {
            return ParsedLine::default();
        }
        return ParsedLine {
            event: Some(JobEvent::OutputChunk {
                text: format!("{line}\n"),
                is_stderr: false,
            }),
            ..Default::default()
        };
    };

    match kind {
        AdapterKind::Antigravity => parse_agy_json(&val),
        AdapterKind::Claude => parse_claude_json(&val),
        AdapterKind::ClaudeDesktop => ParsedLine::default(),
        AdapterKind::Codex => parse_codex_json(&val),
        AdapterKind::OpenCode => parse_opencode_json(&val),
    }
}

fn parse_agy_json(val: &Value) -> ParsedLine {
    let kind = val
        .get("event")
        .or_else(|| val.get("type"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let conv_id = val
        .get("conversation_id")
        .or_else(|| val.pointer("/step_update/conversation_id"))
        .or_else(|| val.pointer("/result/conversation_id"))
        .and_then(|v| v.as_str())
        .map(str::to_string);

    match kind {
        "init" => ParsedLine {
            conversation_id: conv_id,
            ..Default::default()
        },
        "result" => {
            let res = val.get("result").filter(|r| r.is_object());
            let usage = res
                .and_then(|r| r.get("usage"))
                .or_else(|| val.get("usage"))
                .or_else(|| val.get("stats"));
            let in_t = usage
                .and_then(|u| u.get("input_tokens"))
                .and_then(|v| v.as_u64());
            let out_t = usage
                .and_then(|u| u.get("output_tokens"))
                .and_then(|v| v.as_u64());

            let err_msg = res
                .and_then(|r| r.get("error"))
                .or_else(|| val.get("error"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty());
            if let Some(err) = err_msg {
                return ParsedLine {
                    event: Some(JobEvent::Error {
                        message: err.to_string(),
                    }),
                    input_tokens: in_t,
                    output_tokens: out_t,
                    final_response: None,
                    conversation_id: conv_id,
                    is_result: true,
                    ..Default::default()
                };
            }

            let resp_txt = res
                .and_then(|r| r.get("response"))
                .or_else(|| val.get("response"))
                .or_else(|| val.get("result"))
                .and_then(|v| v.as_str())
                .map(|s| s.to_string());

            ParsedLine {
                event: None,
                input_tokens: in_t,
                output_tokens: out_t,
                final_response: resp_txt,
                conversation_id: conv_id,
                is_result: true,
                ..Default::default()
            }
        }
        "step_update" => parse_agy_step_update(val, conv_id),
        "stream_event" => ParsedLine {
            event: text_chunk(val.pointer("/event/delta/text").and_then(|v| v.as_str())),
            conversation_id: conv_id,
            ..Default::default()
        },
        "message" => {
            if val.get("role").and_then(|v| v.as_str()) == Some("user") {
                return ParsedLine::default();
            }
            ParsedLine {
                event: text_chunk(
                    val.get("content")
                        .or_else(|| val.get("text"))
                        .and_then(|v| v.as_str()),
                ),
                conversation_id: conv_id,
                ..Default::default()
            }
        }
        "assistant" => parse_assistant_blocks(val),
        "tool_use" | "tool_call" => {
            let name = val
                .get("tool_name")
                .or_else(|| val.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("tool")
                .to_string();
            let summary = val
                .get("parameters")
                .or_else(|| val.get("input"))
                .map(|p| p.to_string())
                .unwrap_or_default();
            ParsedLine {
                event: Some(JobEvent::ToolUse {
                    tool_name: name,
                    summary,
                }),
                conversation_id: conv_id,
                ..Default::default()
            }
        }
        "error" => ParsedLine {
            event: err_chunk(
                val.get("message")
                    .or_else(|| val.pointer("/error/message"))
                    .and_then(|v| v.as_str()),
            ),
            conversation_id: conv_id,
            ..Default::default()
        },
        _ => {
            let txt = val
                .get("text_delta")
                .or_else(|| val.pointer("/delta/text"))
                .or_else(|| val.get("delta"))
                .or_else(|| val.get("text"))
                .or_else(|| val.get("content"))
                .and_then(|v| v.as_str());
            ParsedLine {
                event: text_chunk(txt),
                conversation_id: conv_id,
                ..Default::default()
            }
        }
    }
}

fn parse_agy_step_update(val: &Value, conv_id: Option<String>) -> ParsedLine {
    let step = val.get("step_update").unwrap_or(val);
    let txt = step
        .get("text_delta")
        .or_else(|| step.get("delta"))
        .or_else(|| step.get("text"))
        .or_else(|| step.get("content"))
        .or_else(|| step.pointer("/message/content"))
        .or_else(|| step.get("response"))
        .and_then(|v| v.as_str());
    if let Some(ev) = text_chunk(txt) {
        return ParsedLine {
            event: Some(ev),
            conversation_id: conv_id,
            ..Default::default()
        };
    }

    if let Some(tool_name) = step
        .pointer("/tool_call/name")
        .or_else(|| step.get("tool_name"))
        .and_then(|v| v.as_str())
    {
        let summary = step
            .pointer("/tool_call/arguments")
            .or_else(|| step.get("arguments"))
            .map(|v| v.to_string())
            .unwrap_or_default();
        return ParsedLine {
            event: Some(JobEvent::ToolUse {
                tool_name: tool_name.to_string(),
                summary,
            }),
            conversation_id: conv_id,
            ..Default::default()
        };
    }

    parse_assistant_blocks(step)
}

fn parse_assistant_blocks(val: &Value) -> ParsedLine {
    if let Some(items) = val.pointer("/message/content").and_then(|v| v.as_array()) {
        for item in items {
            if item.get("type").and_then(|v| v.as_str()) == Some("text") {
                return ParsedLine {
                    event: text_chunk(item.get("text").and_then(|v| v.as_str())),
                    ..Default::default()
                };
            }
            if item.get("type").and_then(|v| v.as_str()) == Some("tool_use") {
                let name = item
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("tool")
                    .to_string();
                let summary = item.get("input").map(|p| p.to_string()).unwrap_or_default();
                return ParsedLine {
                    event: Some(JobEvent::ToolUse {
                        tool_name: name,
                        summary,
                    }),
                    ..Default::default()
                };
            }
        }
    }
    ParsedLine {
        event: text_chunk(val.get("content").and_then(|v| v.as_str())),
        ..Default::default()
    }
}

fn parse_claude_json(val: &Value) -> ParsedLine {
    let kind = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    let conv_id = val
        .get("session_id")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    match kind {
        "system" => ParsedLine {
            conversation_id: conv_id,
            ..Default::default()
        },
        "stream_event" => ParsedLine {
            event: text_chunk(val.pointer("/event/delta/text").and_then(|v| v.as_str())),
            ..Default::default()
        },
        "assistant" => parse_assistant_blocks(val),
        "result" => {
            let usage = val.get("usage");
            let in_t = usage
                .and_then(|u| u.get("input_tokens"))
                .and_then(|v| v.as_u64());
            let out_t = usage
                .and_then(|u| u.get("output_tokens"))
                .and_then(|v| v.as_u64());
            let res_txt = val
                .get("result")
                .and_then(|v| v.as_str())
                .map(str::to_string);
            if val.get("is_error").and_then(|v| v.as_bool()) == Some(true) {
                return ParsedLine {
                    event: Some(JobEvent::Error {
                        message: res_txt.unwrap_or_else(|| "claude error".to_string()),
                    }),
                    input_tokens: in_t,
                    output_tokens: out_t,
                    final_response: None,
                    conversation_id: conv_id,
                    is_result: true,
                    ..Default::default()
                };
            }
            ParsedLine {
                event: None,
                input_tokens: in_t,
                output_tokens: out_t,
                final_response: res_txt,
                conversation_id: conv_id,
                is_result: true,
                ..Default::default()
            }
        }
        "error" => ParsedLine {
            event: err_chunk(val.pointer("/error/message").and_then(|v| v.as_str())),
            ..Default::default()
        },
        _ => ParsedLine::default(),
    }
}

fn parse_codex_json(val: &Value) -> ParsedLine {
    let kind = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    match kind {
        "item.completed" => {
            let item = val.get("item");
            let item_type = item.and_then(|i| i.get("type")).and_then(|v| v.as_str());
            match item_type {
                Some("agent_message") => ParsedLine {
                    event: text_chunk(item.and_then(|i| i.get("text")).and_then(|v| v.as_str())),
                    ..Default::default()
                },
                Some("command_execution") => {
                    let cmd = item
                        .and_then(|i| i.get("command"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("shell");
                    ParsedLine {
                        event: Some(JobEvent::ToolUse {
                            tool_name: "command_execution".into(),
                            summary: cmd.to_string(),
                        }),
                        ..Default::default()
                    }
                }
                _ => ParsedLine::default(),
            }
        }
        "turn.completed" => {
            let usage = val.get("usage");
            ParsedLine {
                event: None,
                input_tokens: usage
                    .and_then(|u| u.get("input_tokens"))
                    .and_then(|v| v.as_u64()),
                output_tokens: usage
                    .and_then(|u| u.get("output_tokens"))
                    .and_then(|v| v.as_u64()),
                final_response: None,
                conversation_id: None,
                is_result: true,
                ..Default::default()
            }
        }
        "error" | "turn.failed" => ParsedLine {
            event: err_chunk(
                val.get("message")
                    .or_else(|| val.pointer("/error/message"))
                    .and_then(|v| v.as_str()),
            ),
            ..Default::default()
        },
        _ => ParsedLine::default(),
    }
}

fn parse_opencode_json(val: &Value) -> ParsedLine {
    let kind = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    let conv_id = val
        .get("sessionID")
        .or_else(|| val.pointer("/part/sessionID"))
        .and_then(|v| v.as_str())
        .map(str::to_string);

    match kind {
        "step_start" => ParsedLine {
            conversation_id: conv_id,
            ..Default::default()
        },
        "text" => {
            let txt = val
                .pointer("/part/text")
                .or_else(|| val.get("text"))
                .and_then(|v| v.as_str())
                .filter(|t| !t.is_empty())
                .map(|t| {
                    if t.ends_with('\n') {
                        t.to_string()
                    } else {
                        format!("{t}\n")
                    }
                });
            ParsedLine {
                event: txt.map(|text| JobEvent::OutputChunk {
                    text,
                    is_stderr: false,
                }),
                conversation_id: conv_id,
                ..Default::default()
            }
        }
        "tool_use" | "tool" => {
            let part = val.get("part").unwrap_or(val);
            let tool_name = part
                .get("tool")
                .or_else(|| part.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("tool")
                .to_string();
            if part.pointer("/state/status").and_then(|v| v.as_str()) == Some("error") {
                if let Some(err_str) = part.pointer("/state/error").and_then(|v| v.as_str()) {
                    if is_permission_denial_msg(err_str) {
                        return ParsedLine {
                            event: Some(JobEvent::Error {
                                message: err_str.to_string(),
                            }),
                            conversation_id: conv_id,
                            ..Default::default()
                        };
                    }
                }
            }
            let summary = part
                .pointer("/state/input")
                .or_else(|| part.pointer("/state/rawInput"))
                .map(|v| v.to_string())
                .unwrap_or_default();
            ParsedLine {
                event: Some(JobEvent::ToolUse { tool_name, summary }),
                conversation_id: conv_id,
                ..Default::default()
            }
        }
        "step_finish" => {
            let part = val.get("part").unwrap_or(val);
            let reason = part.get("reason").and_then(|v| v.as_str());
            let tokens = part.get("tokens");
            let in_t = tokens.map(|t| {
                t.get("input").and_then(|v| v.as_u64()).unwrap_or(0)
                    + t.pointer("/cache/read")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(0)
                    + t.pointer("/cache/write")
                        .and_then(|v| v.as_u64())
                        .unwrap_or(0)
            });
            let out_t = tokens.map(|t| {
                t.get("output").and_then(|v| v.as_u64()).unwrap_or(0)
                    + t.get("reasoning").and_then(|v| v.as_u64()).unwrap_or(0)
            });
            ParsedLine {
                event: None,
                input_tokens: in_t,
                output_tokens: out_t,
                accumulate_tokens: true,
                final_response: None,
                conversation_id: conv_id,
                is_result: reason == Some("stop"),
            }
        }
        "error" => ParsedLine {
            event: err_chunk(
                val.pointer("/error/message")
                    .or_else(|| val.pointer("/error/data/message"))
                    .or_else(|| val.get("message"))
                    .and_then(|v| v.as_str()),
            ),
            conversation_id: conv_id,
            is_result: true,
            ..Default::default()
        },
        _ => ParsedLine {
            conversation_id: conv_id,
            ..Default::default()
        },
    }
}

fn text_chunk(text: Option<&str>) -> Option<JobEvent> {
    match text {
        Some(t) if !t.is_empty() => Some(JobEvent::OutputChunk {
            text: t.to_string(),
            is_stderr: false,
        }),
        _ => None,
    }
}

fn err_chunk(msg: Option<&str>) -> Option<JobEvent> {
    Some(JobEvent::Error {
        message: msg.unwrap_or("unknown error").to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_agy_text_delta_and_persistent_args() {
        let step = parse_adapter_stream_line(
            AdapterKind::Antigravity,
            r#"{"event":"step_update","step_update":{"conversation_id":"conv-1","step_type":"agent_response","text_delta":"Pong! "}}"#,
        );
        assert_eq!(step.conversation_id.as_deref(), Some("conv-1"));
        assert!(matches!(
            step.event,
            Some(JobEvent::OutputChunk { text, is_stderr: false }) if text == "Pong! "
        ));

        let pargs = AdapterKind::build_persistent_agy_args(
            ExecutionPhase::AutoSafe,
            Some("Gemini 4 Hydrogen (High)"),
            Some("conv-1"),
        );
        assert!(pargs.contains(&"--input-format".to_string()));
        assert!(pargs.contains(&"--conversation".to_string()));
        assert!(!pargs.contains(&"auto".to_string()));

        // Codex prompts starting with '-' must follow '--' so they are not parsed as CLI flags.
        let codex_args = AdapterKind::Codex.build_args(
            "--dangerously-bypass-approvals-and-sandbox",
            ExecutionPhase::Plan,
            None,
            None,
        );
        let sep_idx = codex_args.iter().position(|a| a == "--").unwrap();
        assert_eq!(
            codex_args[sep_idx + 1],
            "--dangerously-bypass-approvals-and-sandbox"
        );

        let agy_res = parse_adapter_stream_line(
            AdapterKind::Antigravity,
            r#"{"event":"result","result":{"status":"SUCCESS","response":"pong","usage":{"input_tokens":12,"output_tokens":4}}}"#,
        );
        assert!(agy_res.is_result);
        assert_eq!(agy_res.final_response.as_deref(), Some("pong"));
    }

    #[tokio::test]
    async fn spawn_prompt_blocks_cross_workspace_conversation_idor() {
        let dir = tempfile::tempdir().unwrap();
        let paths = crate::config::HippoPaths::resolve(Some(dir.path().to_path_buf())).unwrap();
        let (cfg, _) = crate::config::load_or_init_host_config(&paths).unwrap();
        let store = Store::open(&paths.db_file()).unwrap();
        let quota = QuotaManager::new(store.clone());
        let runner = JobRunner::new(store.clone(), quota, &cfg);

        let cid_ws1 = store
            .create_conversation("ws1", "agy", "Initial prompt")
            .unwrap();
        let err = runner
            .spawn_prompt(
                "ws2".into(),
                dir.path().to_path_buf(),
                "agy".into(),
                None,
                Some(cid_ws1),
                "Sneaky prompt".into(),
                ApprovalMode::ReadOnly,
                None,
                Vec::new(),
                Vec::new(),
            )
            .unwrap_err();
        assert!(err.to_string().contains("workspace or adapter"));
    }

    #[test]
    fn saves_valid_prompt_images_and_rejects_bad_mime_or_count() {
        use base64::Engine as _;
        let job_id = Uuid::new_v4();
        let png_b64 = base64::engine::general_purpose::STANDARD.encode(b"\x89PNG\r\n\x1a\ntest");
        let saved = save_prompt_images(
            job_id,
            &[hippo_proto::PromptImage {
                filename: "../screen shot.png".into(),
                mime_type: "image/png".into(),
                data_b64: png_b64.clone(),
            }],
        )
        .unwrap();
        assert_eq!(saved.len(), 1);
        assert!(saved[0].exists());
        assert!(saved[0]
            .file_name()
            .unwrap()
            .to_string_lossy()
            .ends_with(".png"));
        let _ = std::fs::remove_dir_all(saved[0].parent().unwrap());

        assert!(save_prompt_images(
            job_id,
            &[hippo_proto::PromptImage {
                filename: "evil.svg".into(),
                mime_type: "image/svg+xml".into(),
                data_b64: png_b64,
            }],
        )
        .is_err());

        let txt_b64 = base64::engine::general_purpose::STANDARD.encode(b"hello world");
        let saved_files = save_prompt_files(
            job_id,
            &[hippo_proto::PromptFile {
                filename: "../../notes.md".into(),
                mime_type: "text/markdown".into(),
                data_b64: txt_b64,
            }],
        )
        .unwrap();
        assert_eq!(saved_files.len(), 1);
        assert!(saved_files[0].exists());
        assert!(saved_files[0]
            .file_name()
            .unwrap()
            .to_string_lossy()
            .ends_with("notes.md"));
        let _ = std::fs::remove_dir_all(saved_files[0].parent().unwrap());
    }

    #[test]
    fn parses_opencode_args_models_and_json_stream() {
        assert_eq!(AdapterKind::parse("opencode"), Some(AdapterKind::OpenCode));
        assert_eq!(AdapterKind::OpenCode.id(), "opencode");
        assert_eq!(AdapterKind::OpenCode.display_name(), "OpenCode");

        let plan_args = AdapterKind::OpenCode.build_args(
            "--inspect-only",
            ExecutionPhase::Plan,
            Some("opencode/mimo-v2.6-flash-free"),
            Some("ses_123"),
        );
        assert_eq!(
            plan_args,
            vec![
                "run",
                "--format",
                "json",
                "--agent",
                "plan",
                "--model",
                "opencode/mimo-v2.6-flash-free",
                "--session",
                "ses_123",
                "--",
                "--inspect-only",
            ]
        );

        let build_args =
            AdapterKind::OpenCode.build_args("apply edit", ExecutionPhase::AutoSafe, None, None);
        assert_eq!(
            build_args,
            vec![
                "run",
                "--format",
                "json",
                "--agent",
                "build",
                "--auto",
                "--",
                "apply edit",
            ]
        );

        let text_ev = parse_adapter_stream_line(
            AdapterKind::OpenCode,
            r#"{"type":"text","sessionID":"ses_abc","part":{"type":"text","text":"ok"}}"#,
        );
        assert_eq!(text_ev.conversation_id.as_deref(), Some("ses_abc"));
        assert!(matches!(
            text_ev.event,
            Some(JobEvent::OutputChunk { text, is_stderr: false }) if text == "ok\n"
        ));

        let tool_ev = parse_adapter_stream_line(
            AdapterKind::OpenCode,
            r#"{"type":"tool_use","sessionID":"ses_abc","part":{"type":"tool","tool":"glob","state":{"status":"completed","input":{"pattern":"*"}}}}"#,
        );
        assert!(matches!(
            tool_ev.event,
            Some(JobEvent::ToolUse { tool_name, .. }) if tool_name == "glob"
        ));

        let step_ev = parse_adapter_stream_line(
            AdapterKind::OpenCode,
            r#"{"type":"step_finish","sessionID":"ses_abc","part":{"reason":"stop","tokens":{"input":100,"output":25,"reasoning":5,"cache":{"read":400,"write":10}}}}"#,
        );
        assert!(step_ev.is_result);
        assert!(step_ev.accumulate_tokens);
        assert_eq!(step_ev.input_tokens, Some(510));
        assert_eq!(step_ev.output_tokens, Some(30));

        let err_ev = parse_adapter_stream_line(
            AdapterKind::OpenCode,
            r#"{"type":"error","sessionID":"ses_abc","error":{"message":"Model unavailable"}}"#,
        );
        assert!(err_ev.is_result);
        assert!(matches!(
            err_ev.event,
            Some(JobEvent::Error { message }) if message == "Model unavailable"
        ));

        let models = parse_opencode_models_output(
            "opencode/mimo-v2.6-flash-free\nanthropic/claude-sonnet-4-5\n",
        );
        assert_eq!(models.len(), 2);
        assert_eq!(models[0].id, "opencode/mimo-v2.6-flash-free");
        assert_eq!(models[0].label, "opencode • Mimo V2.6 Flash Free");
    }

    #[test]
    fn parses_agy_models_output_stripping_spinner() {
        let raw = "\r⠋ Fetching available models...\r⠙ Fetching available models...\ngemini-4-hydrogen-high    Gemini 4 Hydrogen (High)\ngemini-4-hydrogen-medium  Gemini 4 Hydrogen (Medium)\n";
        let models = parse_agy_models_output(raw);
        assert_eq!(models.len(), 2);
        assert_eq!(models[0].id, "gemini-4-hydrogen-high");
        assert_eq!(models[0].label, "Gemini 4 Hydrogen (High)");
        assert_eq!(models[1].id, "gemini-4-hydrogen-medium");
        assert_eq!(models[1].label, "Gemini 4 Hydrogen (Medium)");
    }

    #[test]
    fn detects_rate_limit_and_reset_hint_duration() {
        assert!(is_rate_limit_msg("API error 429: Resource_Exhausted"));
        assert!(is_rate_limit_msg("Usage limit reached for this window"));
        assert!(!is_rate_limit_msg("error[E0308]: mismatched types"));

        let now = chrono::Utc::now();
        let hint = parse_rate_limit_reset_hint("Rate limit hit, try again in 1h 15m.", now)
            .expect("parsed duration");
        assert_eq!(hint.signed_duration_since(now).num_seconds(), 4500);
    }
}
