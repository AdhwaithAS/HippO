# Hippo Wire Protocol & CLI Discovery (v1)

## 1. CLI Discovery (`agy`, `claude`, `codex`, `opencode`)

- **Antigravity CLI (`agy`)**:
  - Streaming JSONL: `agy --print "<text>" --output-format stream-json`
  - Execution modes: `--mode plan` (`read_only` / planning) and `--mode accept-edits` (after signed mobile approval or `auto_safe`).
- **Claude Code (`claude`)**:
  - Streaming NDJSON: `claude -p "<text>" --output-format stream-json --verbose --include-partial-messages`.
  - Permission modes: `--permission-mode plan` (`read_only` / planning) and `--permission-mode acceptEdits`.
- **OpenAI Codex (`codex`)**:
  - Streaming JSON: `codex exec --json --sandbox <mode> "<text>"`.
  - Sandbox modes: `--sandbox read-only` and `--sandbox workspace-write`.
- **OpenCode (`opencode`)**:
  - Streaming JSON: `opencode run --format json [--agent plan|build] [--auto] -- "<text>"`.
  - Execution modes: `--agent plan` (`read_only` / planning) and `--agent build --auto` (after signed mobile approval or `auto_safe`).
  - Continuity: `--session <conversation_id>` resumes an existing OpenCode session.
  - Model discovery: `opencode models` lists `provider/model` identifiers.

---

## 2. Transport & E2EE Framing

### Relay Envelope (Plaintext routing metadata only)

When traversing `hippo-relay`, WebSocket text/binary frames wrap an opaque payload:

```json
{
  "type": "route",
  "host_id": "<uuid>",
  "client_id": "<uuid>",
  "kind": "handshake | data",
  "payload_b64": "<base64>"
}
```

`hippo-relay` only inspects `host_id` and `client_id` to forward frames. All RPC payloads inside `data` frames are end-to-end encrypted.

### Handshake (`HandshakeInit` -> `HandshakeAck`)

1. Client initiates with `client_id`, `client_ed25519_pk`, `client_ephemeral_x25519_pk`, `client_nonce`, and an Ed25519 signature over `("hippo-handshake-v1" || host_id || client_ephemeral_x25519_pk || client_nonce)`.
2. Host verifies `client_id` is in the paired & non-revoked device registry, verifies the signature, generates `host_ephemeral_x25519_pk` and `host_nonce`, and replies with `HandshakeAck` signed by `host_ed25519_sk`.
3. Both sides derive two directional 32-byte keys via `HKDF-SHA256`:
   - `ikm = X25519(my_ephemeral_sk, peer_ephemeral_pk)`
   - `salt = client_nonce || host_nonce`
   - `info = "hippo-e2ee-v1-c2h"` (client -> host) and `"hippo-e2ee-v1-h2c"` (host -> client)
4. Each `EncryptedFrame` carries `{ seq: u64, ciphertext_b64: String }` encrypted with `ChaCha20-Poly1305` using a 96-bit nonce `[0u8; 4] || seq.to_be_bytes()`, enforcing strictly increasing `seq` per direction to prevent replay attacks.

---

## 3. Application RPC & Event Types (`v1`)

- **Client -> Host (`ClientMessage`)**:
  - `Ping`
  - `ListWorkspaces`
  - `GetTree { workspace_id, path }`
  - `ReadFile { workspace_id, path }`
  - `WriteFile { workspace_id, path, content, base_sha256, force_dirty }`
  - `GetDiff { workspace_id }`
  - `RunPrompt { request_id, workspace_id, adapter, prompt, mode, include_ide_context }`
  - `ResumeJob { job_id, last_seen_seq }`
  - `CancelJob { job_id }`
  - `ApprovalDecision { approval_id, approved, reason }`
  - `GetQuotas`

- **Host -> Client (`HostMessage`)**:
  - `Pong { server_time }`
  - `WorkspacesList { workspaces }`
  - `TreeListing { workspace_id, path, entries }`
  - `FileContent { workspace_id, path, content, sha256, dirty_in_ide, truncated }`
  - `FileWriteResult { workspace_id, path, new_sha256 }`
  - `DiffResult { workspace_id, diff }`
  - `JobAccepted { request_id, job_id }`
  - `JobEventEnvelope { job_id, seq, timestamp, event }`
  - `QuotasSnapshot { quotas }`
  - `IdeContextSnapshot { workspace_id, context }`
  - `Error { request_id, code, message }`
