# HippO Wire Protocol & CLI Adapters

Defined in `crates/hippo-proto/src/messages.rs` and `mobile/lib/protocol/`.

## 1. CLI Adapters (`agy`, `claude`, `codex`, `opencode`, `claude-desktop`)

- **Antigravity CLI (`agy`)**:
  - Streaming JSONL: `agy --print "<text>" --output-format stream-json`
  - Execution modes: `--mode plan` (`read_only`) and `--mode accept-edits` (`ask_before_write` / `auto_safe`).
- **Claude Code (`claude`)**:
  - Streaming NDJSON: `claude -p "<text>" --output-format stream-json --verbose --include-partial-messages`
  - Permission modes: `--permission-mode plan` (`read_only`) and `--permission-mode acceptEdits`.
- **OpenAI Codex (`codex`)**:
  - Streaming JSON: `codex exec --json --sandbox <mode> "<text>"`
  - Sandbox modes: `--sandbox read-only` and `--sandbox workspace-write`.
- **OpenCode (`opencode`)**:
  - Streaming JSON: `opencode run --format json [--agent plan|build] [--auto] -- "<text>"`
  - Continuity: `--session <conversation_id>` resumes an existing OpenCode session; `opencode models` discovers `provider/model` identifiers.
- **Claude Desktop (`claude-desktop`)**:
  - Linux AT-SPI UI automation: opens Claude Desktop via deep links (`claude://claude.ai/new?surface=chat&source=hippo` and `claude://claude.ai/chat/<uuid>?source=hippo`), clears composer, pastes prompt via clipboard, clicks Send through AT-SPI action
  - Streams assistant text from live Claude webview articles, detecting completion when `Stop response` disappears and the last article content stabilizes
  - No local CLI/headless mode; experimental OS-specific UI automation starting on Linux
  - Model selected directly in the Claude Desktop application UI (no local model list)
  - Accessibility briefly enabled (`IsEnabled`/`ScreenReaderEnabled` via `gdbus`) for the duration of each prompt, then restored
  - Quota tracking uses persisted snapshots from the workstation's Claude Code statusLine (if available), with catch-up notifications when a reset elapses while offline

---

## 2. Transport & E2EE Framing

### Relay Envelope (`RelayEnvelope`)

When traversing `hippo-relay`, WebSocket frames carry routing metadata and opaque payloads:

- `Challenge { nonce_b64 }` — server challenge for host/client slot authentication.
- `RegisterHost { host_id, host_ed25519_pk_b64, sig_b64 }`
- `RegisterClient { host_id, client_id, client_ed25519_pk_b64, sig_b64 }`
- `Route { host_id, client_id, kind: handshake | data, payload_json }`
- `PeerOffline { host_id, client_id }`

`hippo-relay` only inspects `host_id` and `client_id` to forward frames. All RPC payloads inside `data` frames are end-to-end encrypted.

### Handshake (`HandshakeInit` -> `HandshakeAck`)

1. Client initiates with `client_id`, `client_ed25519_pk`, `client_ephemeral_x25519_pk`, `client_nonce`, and an Ed25519 signature over `("hippo-handshake-v1" || host_id || client_ephemeral_x25519_pk || client_nonce)`.
2. Host verifies `client_id` is in `~/.hippo/devices.json` and not revoked, verifies the signature, generates `host_ephemeral_x25519_pk` and `host_nonce`, and replies with `HandshakeAck` signed by `host_ed25519_sk`.
3. Both sides derive two directional 32-byte keys via `HKDF-SHA256`:
   - `ikm = X25519(my_ephemeral_sk, peer_ephemeral_pk)`
   - `salt = client_nonce || host_nonce`
   - `info = "hippo-e2ee-v1-c2h"` (client -> host) and `"hippo-e2ee-v1-h2c"` (host -> client)
4. Each `EncryptedFrame` carries `{ seq, ciphertext_b64 }` encrypted with `ChaCha20-Poly1305` using a 96-bit nonce `[0u8; 4] || seq.to_be_bytes()`, enforcing strictly increasing `seq` per direction.

---

## 3. Application RPC & Event Types

- **Client -> Host (`ClientMessage`)**:
  - `Ping`
  - `ListWorkspaces`, `ListAdapters`
  - `GetTree { workspace_id, path }`
  - `ReadFile { workspace_id, path }`
  - `WriteFile { workspace_id, path, content, base_sha256, force_dirty }`
  - `GetDiff { workspace_id }`
  - `GetGitHistory { workspace_id, limit, offset }`
  - `GetCommitFileDiff { workspace_id, commit_hash, path }`
  - `GetWorkingFileDiff { workspace_id, path }`
  - `RunPrompt { request_id, workspace_id, adapter, model, prompt, mode, include_ide_context, conversation_id, images, files }`
  - `ListConversations { workspace_id }`
  - `LoadConversation { conversation_id }`
  - `RenameConversation { conversation_id, title }`
  - `DeleteConversation { conversation_id }`
  - `ResumeJob { job_id, last_seen_seq }`
  - `CancelJob { job_id }`
  - `ApprovalDecision { approval_id, approved, reason }`
  - `ResetSession { workspace_id, adapter }`
  - `GetQuotas { workspace_id }`
  - `SetQuotaBudget { provider, budget_usd, reset_period_days }`
  - `ListPreviewPorts`
  - `ProxyHttpRequest { request_id, port, method, path_and_query, headers, body_b64 }`

- **Host -> Client (`HostMessage`)**:
  - `Pong { server_time }`
  - `WorkspacesList { workspaces }`, `AdaptersList { adapters }`
  - `TreeListing { workspace_id, path, entries }`
  - `FileContent { workspace_id, path, content, sha256, dirty_in_ide, truncated }`
  - `FileWriteResult { workspace_id, path, new_sha256 }`
  - `DiffResult { workspace_id, diff }`
  - `GitHistory { workspace_id, is_git_repo, branch, working_files, working_diff, commits, has_more_commits, offset }`
  - `CommitFileDiff { workspace_id, commit_hash, path, diff, file_content, truncated }`
  - `WorkingFileDiff { workspace_id, path, diff, file_content, truncated }`
  - `JobAccepted { request_id, job_id, conversation_id }`
  - `ConversationsList { workspace_id, conversations }`
  - `ConversationLoaded { conversation_id, workspace_id, adapter, turns }`
  - `JobEventEnvelope { job_id, seq, timestamp, event }`
  - `DesktopTaskFinished { adapter, conversation_id, title, outcome }`
  - `QuotasSnapshot { quotas }`
  - `IdeContextSnapshot { workspace_id, context }`
  - `SessionReset { workspace_id, adapter }`
  - `HostEndpoints { direct_urls, relay_url }`
  - `PreviewPortsList { ports }`
  - `ProxyHttpResponse { request_id, status, headers, body_b64, truncated, error }`
  - `Error { request_id, code, message }`

- **Local IDE Bridge (`IdeBridgeMessage`, `hippo-ext` <-> `hippo-daemon`)**:
  - `Auth { local_token }`
  - `ContextUpdate { context }`
  - `FileUpdatedByMobile { workspace_root, path }`
