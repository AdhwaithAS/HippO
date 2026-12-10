use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// Envelope forwarded by `hippo-relay` without inspecting encrypted inner bytes.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PromptImage {
    pub filename: String,
    pub mime_type: String,
    pub data_b64: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PromptFile {
    pub filename: String,
    pub mime_type: String,
    pub data_b64: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RelayEnvelope {
    Challenge {
        nonce_b64: String,
    },
    RegisterHost {
        host_id: Uuid,
        host_ed25519_pk: String,
        signature_b64: String,
    },
    RegisterClient {
        host_id: Uuid,
        client_id: Uuid,
        client_ed25519_pk: String,
        signature_b64: String,
    },
    Route {
        host_id: Uuid,
        client_id: Uuid,
        kind: RelayKind,
        payload_json: String,
    },
    PeerOffline {
        host_id: Uuid,
        client_id: Option<Uuid>,
    },
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum RelayKind {
    HandshakeInit,
    HandshakeAck,
    EncryptedFrame,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalMode {
    ReadOnly,
    AskBeforeWrite,
    AutoSafe,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorkspaceInfo {
    pub id: String,
    pub name: String,
    pub root_path: String,
    pub ide_connected: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ModelOption {
    pub id: String,
    pub label: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AdapterInfo {
    pub id: String,
    pub display_name: String,
    pub available: bool,
    #[serde(default)]
    pub models: Vec<ModelOption>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TreeEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitChangedFile {
    pub path: String,
    #[serde(default)]
    pub old_path: Option<String>,
    pub status: String,
    pub additions: u64,
    pub deletions: u64,
    #[serde(default)]
    pub is_binary: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitCommitSummary {
    pub hash: String,
    pub short_hash: String,
    pub subject: String,
    pub author: String,
    pub authored_at: String,
    #[serde(default)]
    pub files: Vec<GitChangedFile>,
    pub total_additions: u64,
    pub total_deletions: u64,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum JobStatus {
    Running,
    WaitingApproval,
    Completed,
    Cancelled,
    Failed,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum QuotaConfidence {
    Exact,
    Observed,
    Configured,
    LocalUsage,
    IdeBridge,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct QuotaStatus {
    pub provider: String,
    pub display_name: String,
    pub remaining_percent: Option<f32>,
    pub used_requests_window: u64,
    pub estimated_tokens_window: u64,
    pub reset_at: Option<DateTime<Utc>>,
    pub confidence: QuotaConfidence,
    pub source_note: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct IdeAiTool {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub models: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct IdeContext {
    pub editor: String,
    pub workspace_root: String,
    pub active_file: Option<String>,
    pub dirty_files: Vec<String>,
    pub diagnostics_summary: Vec<String>,
    #[serde(default)]
    pub ai_tools: Vec<IdeAiTool>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConversationSummary {
    pub id: String,
    pub workspace_id: String,
    pub adapter: String,
    pub title: String,
    pub updated_at: DateTime<Utc>,
    pub message_count: u64,
    #[serde(default)]
    pub active_status: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ConversationTurn {
    pub job_id: Uuid,
    pub adapter: String,
    pub prompt: String,
    pub output: String,
    pub tools: Vec<String>,
    pub status: JobStatus,
    #[serde(default)]
    pub started_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub completed_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum JobEvent {
    OutputChunk {
        text: String,
        is_stderr: bool,
    },
    ToolUse {
        tool_name: String,
        summary: String,
    },
    ApprovalRequired {
        approval_id: Uuid,
        title: String,
        command_or_diff: String,
    },
    StatusChanged {
        status: JobStatus,
    },
    Completed {
        exit_code: i32,
        input_tokens: Option<u64>,
        output_tokens: Option<u64>,
    },
    Error {
        message: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PreviewPortInfo {
    pub port: u16,
    #[serde(default)]
    pub process_name: Option<String>,
    pub label: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PendingQuotaResumeInfo {
    pub id: String,
    pub workspace_id: String,
    pub conversation_id: String,
    pub adapter: String,
    #[serde(default)]
    pub model: Option<String>,
    pub prompt_preview: String,
    #[serde(default)]
    pub resume_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HttpHeaderEntry {
    pub name: String,
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobEventEnvelope {
    pub job_id: Uuid,
    pub seq: u64,
    pub timestamp: DateTime<Utc>,
    pub event: JobEvent,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    Unauthorized,
    NotFound,
    PathForbidden,
    DirtyBufferConflict,
    HashMismatch,
    AdapterUnavailable,
    InvalidRequest,
    Internal,
}

/// Decrypted RPC request sent from `hippo-app` to `hippo-daemon`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ClientMessage {
    Ping,
    ListWorkspaces,
    ListAdapters,
    GetTree {
        workspace_id: String,
        path: String,
    },
    ReadFile {
        workspace_id: String,
        path: String,
        #[serde(default)]
        max_bytes: Option<u64>,
    },
    ReadFileBytes {
        workspace_id: String,
        path: String,
        #[serde(default)]
        offset: u64,
        #[serde(default)]
        limit: Option<u32>,
        #[serde(default)]
        max_bytes: Option<u64>,
    },
    WriteFile {
        workspace_id: String,
        path: String,
        content: String,
        base_sha256: String,
        force_dirty: bool,
    },
    GetDiff {
        workspace_id: String,
    },
    GetGitHistory {
        workspace_id: String,
        #[serde(default)]
        limit: Option<u32>,
        #[serde(default)]
        offset: Option<u32>,
    },
    GetCommitFileDiff {
        workspace_id: String,
        commit_hash: String,
        path: String,
        #[serde(default)]
        old_path: Option<String>,
    },
    GetWorkingFileDiff {
        workspace_id: String,
        path: String,
    },
    RunPrompt {
        request_id: Uuid,
        workspace_id: String,
        adapter: String,
        #[serde(default)]
        model: Option<String>,
        #[serde(default)]
        conversation_id: Option<String>,
        prompt: String,
        mode: ApprovalMode,
        include_ide_context: bool,
        #[serde(default)]
        images: Vec<PromptImage>,
        #[serde(default)]
        files: Vec<PromptFile>,
    },
    ListConversations {
        workspace_id: String,
    },
    LoadConversation {
        conversation_id: String,
    },
    RenameConversation {
        conversation_id: String,
        title: String,
    },
    DeleteConversation {
        conversation_id: String,
    },
    ResumeJob {
        job_id: Uuid,
        last_seen_seq: u64,
    },
    CancelJob {
        job_id: Uuid,
    },
    ApprovalDecision {
        approval_id: Uuid,
        approved: bool,
        reason: Option<String>,
    },
    ResetSession {
        workspace_id: String,
        adapter: String,
    },
    GetQuotas {
        #[serde(default)]
        workspace_id: Option<String>,
    },
    SetQuotaBudget {
        provider: String,
        max_requests: Option<u64>,
        window_hours: Option<i64>,
    },
    SetAutoResumeOnQuotaReset {
        enabled: bool,
    },
    CancelQuotaResume {
        id: String,
    },
    ListPreviewPorts,
    ProxyHttpRequest {
        request_id: Uuid,
        port: u16,
        method: String,
        path_and_query: String,
        #[serde(default)]
        headers: Vec<HttpHeaderEntry>,
        #[serde(default)]
        body_b64: String,
    },
}

/// Decrypted RPC response or server push sent from `hippo-daemon` to `hippo-app`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostMessage {
    Pong {
        server_time: DateTime<Utc>,
    },
    WorkspacesList {
        workspaces: Vec<WorkspaceInfo>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        daemon_version: Option<String>,
        #[serde(default)]
        auto_resume_on_quota_reset: bool,
        #[serde(default)]
        pending_quota_resumes: Vec<PendingQuotaResumeInfo>,
    },
    AdaptersList {
        adapters: Vec<AdapterInfo>,
    },
    TreeListing {
        workspace_id: String,
        path: String,
        entries: Vec<TreeEntry>,
    },
    FileContent {
        workspace_id: String,
        path: String,
        content: String,
        sha256: String,
        dirty_in_ide: bool,
        truncated: bool,
    },
    FileBytes {
        workspace_id: String,
        path: String,
        offset: u64,
        total_bytes: u64,
        data_b64: String,
        mime_type: String,
        sha256: String,
        eof: bool,
    },
    FileWriteResult {
        workspace_id: String,
        path: String,
        new_sha256: String,
    },
    DiffResult {
        workspace_id: String,
        diff: String,
    },
    GitHistory {
        workspace_id: String,
        is_git_repo: bool,
        #[serde(default)]
        branch: Option<String>,
        #[serde(default)]
        working_files: Vec<GitChangedFile>,
        working_diff: String,
        #[serde(default)]
        commits: Vec<GitCommitSummary>,
        #[serde(default)]
        has_more_commits: bool,
        #[serde(default)]
        offset: u32,
    },
    CommitFileDiff {
        workspace_id: String,
        commit_hash: String,
        path: String,
        diff: String,
        #[serde(default)]
        file_content: Option<String>,
        #[serde(default)]
        truncated: bool,
    },
    WorkingFileDiff {
        workspace_id: String,
        path: String,
        diff: String,
        #[serde(default)]
        file_content: Option<String>,
        #[serde(default)]
        truncated: bool,
    },
    JobAccepted {
        request_id: Uuid,
        job_id: Uuid,
        #[serde(default)]
        conversation_id: Option<String>,
    },
    ConversationsList {
        workspace_id: String,
        conversations: Vec<ConversationSummary>,
    },
    ConversationLoaded {
        conversation_id: String,
        workspace_id: String,
        adapter: String,
        turns: Vec<ConversationTurn>,
    },
    JobEventEnvelope(JobEventEnvelope),
    DesktopTaskFinished {
        adapter: String,
        conversation_id: String,
        title: String,
        outcome: String,
    },
    QuotasSnapshot {
        quotas: Vec<QuotaStatus>,
    },
    AutoResumeState {
        enabled: bool,
        pending: Vec<PendingQuotaResumeInfo>,
    },
    IdeContextSnapshot {
        workspace_id: String,
        context: IdeContext,
    },
    SessionReset {
        workspace_id: String,
        adapter: String,
    },
    HostEndpoints {
        direct_urls: Vec<String>,
        #[serde(default)]
        relay_url: Option<String>,
    },
    PreviewPortsList {
        ports: Vec<PreviewPortInfo>,
    },
    ProxyHttpResponse {
        request_id: Uuid,
        status: u16,
        #[serde(default)]
        headers: Vec<HttpHeaderEntry>,
        #[serde(default)]
        body_b64: String,
        #[serde(default)]
        truncated: bool,
        #[serde(default)]
        error: Option<String>,
    },
    Error {
        request_id: Option<Uuid>,
        code: ErrorCode,
        message: String,
    },
}

/// Localhost IPC message between `hippo-ext` and `hippo-daemon`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum IdeBridgeMessage {
    Auth {
        local_token: String,
    },
    ContextUpdate {
        context: IdeContext,
    },
    FileUpdatedByMobile {
        workspace_root: String,
        path: String,
    },
}
