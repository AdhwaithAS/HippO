# Hippo — Architecture & Design Specification

<p align="center">
  <img src="assets/hippo-mascot.jpg" alt="Hippo Mascot" width="120">
</p>

> **Status**: Implemented (v1 Core Complete)  
> **Repository**: [https://github.com/adhwaithAS/hippo](https://github.com/adhwaithAS/hippo)  
> **Target Platforms**: Desktop (`Linux`, `macOS`, `Windows`) · Mobile (`Android`, `iOS` via Flutter) · IDE (`VS Code` / `Antigravity` compatible extension)

> **Meaning of "Hippo"**: Calm, steady, and armored. Like a hippo resting quietly at the water's edge and moving forcefully when needed, `hippo-daemon` guards your local workspaces and carries remote AI coding tasks across networks without exposing plaintext.

---

## 1. Understanding Summary

- **What is being built**: **Hippo**, an open-source mobile-to-desktop AI coding companion consisting of a cross-platform Rust host daemon (`hippo-daemon`), an optional self-hosted E2EE relay (`hippo-relay`), a thin IDE extension (`hippo-ext`), and a Flutter mobile app (`hippo-app`).
- **Why it exists**: Developers using AI coding tools with rolling or hourly token/quota resets frequently lose unused quota windows when away from their workstation. Hippo lets them dispatch prompts, stream output, review/edit files, approve changes, and monitor quota resets remotely from their phone.
- **Who it is for**: Individual developers (self-hosted, personal-first) controlling their own running workstation and installed AI tools/subscriptions across different networks.
- **v1 Scope & Execution Model**: Remote-control the user's workstation against local repositories, targeting **Gemini CLI / Antigravity** in v1 (with an extensible adapter trait for Claude Code, OpenAI Codex, etc. next). Supports streaming prompts, file/diff viewing, quick text edits, command/edit approvals, and adapter-based quota tracking + reset alerts.
- **Connectivity & Security**: Works even when laptop and mobile are on different networks (via Tailscale/WireGuard/Tunnel or a user-hosted E2EE relay). All payloads are end-to-end encrypted between paired devices.
- **Explicit Non-Goals (v1)**:
  - No multi-tenant cloud SaaS or hosted code execution operated by maintainers.
  - No full mobile IDE (no LSP autocomplete, multi-tab desktop chrome, or interactive debugger).
  - No fragile UI automation of closed proprietary IDE agent panels (Cursor Composer, Antigravity internal chat UI, Copilot Chat) unless official public APIs exist.

---

## 2. Assumptions & Non-Functional Requirements

### Functional Assumptions

- The user's desktop workstation remains powered on and awake while remote jobs are executed.
- The user installs `hippo-daemon` locally (and optionally `hippo-ext` in VS Code/Antigravity for live editor state).
- Target desktop OSes are Linux, macOS, and Windows; mobile targets are Android and iOS.
- Where a provider/CLI does not expose an official remaining-quota endpoint, Hippo degrades transparently to observed rate-limit resets and local usage estimation rather than fragile private scraping.

### Non-Functional Requirements (Assumptions)

- **Performance**: Control-plane and file/diff actions complete in <300 ms over direct/VPN links (excluding LLM inference); prompt output streams incrementally; `hippo-daemon` uses <50 MB RAM idle.
- **Scale**: Personal-first single-workstation topology (1–2 paired mobile devices per host, 1–5 active repositories, ~10–100 prompts/day).
- **Security & Privacy**: Zero source code uploaded to third-party servers. End-to-end encryption (X25519 + ChaCha20-Poly1305) when traversing relays, Ed25519 device identity, canonicalized workspace allowlists, and explicit mobile approval gates for mutating actions.
- **Reliability & Availability**: Jobs continue running on `hippo-daemon` if the mobile connection drops; sequenced events are persisted in SQLite and replayed from `last_seen_seq` on reconnect.
- **Maintenance & Ownership**: Modular open-source monorepo with strict protocol boundaries (`AgentAdapter`, `QuotaAdapter`, `Transport`) so contributors can add new AI tool adapters without touching core networking or UI.

---

## 3. Key Risks & Mitigations

| Risk                                                    | Impact                                                                       | Mitigation                                                                                                                                                           |
| :------------------------------------------------------ | :--------------------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Quota drift** from direct desktop usage outside Hippo | Displayed remaining quota becomes inaccurate                                 | Label every quota metric with confidence level (`Exact`, `Observed`, `Estimated`); reconcile against rate-limit/reset headers whenever observed.                     |
| **Concurrent edits / unsaved IDE buffers** on desktop   | Mobile quick edit could overwrite unsaved work in an open editor             | Enforce `base_sha256` optimistic concurrency on disk writes and query `hippo-ext` dirty-buffer flags before saving.                                                  |
| **Cross-OS service PATH & process tree leaks**          | Daemon fails to find `gemini` CLI or leaves orphan child processes on cancel | Run setup/doctor PATH checks and persist resolved binary paths; terminate full process groups on Unix and Job Objects on Windows.                                    |
| **Relay or network interception** when off-LAN          | Code/prompts exposed across cellular/public Wi-Fi                            | Enforce TLS + E2EE (`X25519` + `ChaCha20-Poly1305`) at the application layer so any relay forwards opaque ciphertext only.                                           |
| **Expectation mismatch on IDE chat panels**             | Users expect remote control of closed GUI chat windows                       | Document clearly that `hippo-ext` provides IDE workspace/diagnostic context and file sync, while prompts run via CLI adapters unless an IDE exposes an official API. |

---

## 4. Decision Log

| #      | Decision                                                                                            | Alternatives Considered                                               | Why Chosen                                                                                                                                                                                                                                                              |
| :----- | :-------------------------------------------------------------------------------------------------- | :-------------------------------------------------------------------- | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **D1** | **Desktop host = Rust Core Daemon + Thin IDE Extension Bridge**                                     | 1. Pure IDE extension (TypeScript)<br>2. Pure Rust daemon only        | Extension-only dies when no IDE is open (breaks CLI workflows) and restarts on window reloads. Daemon-only lacks unsaved buffer warnings and live IDE diagnostics. Combining a Rust core daemon with a thin optional extension gives 24/7 reliability across CLI + IDE. |
| **D2** | **Remote-control workstation execution**                                                            | 1. Direct cloud API execution from mobile<br>2. Hybrid cloud fallback | Solves the exact user problem: using existing local repositories and desktop CLI/subscription hourly quota windows while away.                                                                                                                                          |
| **D3** | **Dual cross-network transport: Direct/Tailscale + Optional Self-Hosted E2EE Relay**                | 1. LAN-only<br>2. Central SaaS relay<br>3. Tailscale-only             | Laptop and phone are often on different networks. Tailscale/tunnels work with zero infra, while a tiny stateless E2EE `hippo-relay` covers users who cannot or prefer not to run a VPN — without trusting the relay with plaintext.                                     |
| **D4** | **E2EE + Ed25519 pairing + Workspace Jail + Approval Gates**                                        | Simple bearer token over TLS only                                     | Protects source code and host shell access across untrusted networks and prevents unintended destructive edits from mobile.                                                                                                                                             |
| **D5** | **v1 target: Gemini CLI / Antigravity context first behind `AgentAdapter` / `QuotaAdapter` traits** | Implementing Claude, Codex, Gemini, and Cursor all in v1              | Applies YAGNI: ships one complete end-to-end vertical slice cleanly while keeping the adapter traits ready for Claude Code and Codex in Phase 6.                                                                                                                        |
| **D6** | **Prompt-and-review + quick file edits in Flutter (`hippo-app`)**                                   | Full mobile IDE with LSP/tabs, or read-only diff viewer               | Matches mobile ergonomics: fast prompt dispatch, readable diff review, and lightweight fixes without building an unusable phone-sized IDE.                                                                                                                              |
| **D7** | **SQLite event log with `last_seen_seq` replay**                                                    | In-memory WebSocket broadcast only                                    | Mobile networks drop frequently; persisting job streams ensures zero lost output on reconnect.                                                                                                                                                                          |

---

## 5. Final System Design

### 5.1 System Topology

```
+-----------------------+         WSS (Direct / Tailscale)         +-----------------------+
|   hippo-app (Flutter) | <======================================> |  hippo-daemon (Rust)  |
|   Android / iOS       |       or WSS via hippo-relay (E2EE)      |  Linux / macOS / Win  |
+-----------------------+                                          +-----------+-----------+
                                                                               |
                                            +----------------------------------+----------------------------------+
                                            |                                  |                                  |
                                            v                                  v                                  v
                                 +---------------------+            +---------------------+            +---------------------+
                                 | Local Git Repos     |            | CLI Agent Runners   |            | Thin IDE Extension  |
                                 | (Workspace Jail)    |            | (gemini, etc.)      |            | (Localhost IPC/WS)  |
                                 +---------------------+            +---------------------+            +---------------------+
```

### 5.2 Cross-Network Connectivity & E2EE Protocol

1. **Direct / VPN / Tunnel Mode**: `hippo-app` connects directly via `wss://<tailscale-or-tunnel-host>:<port>` (or TLS-terminated reverse proxy).
2. **Relay Mode (`hippo-relay`)**: Both `hippo-daemon` and `hippo-app` open outbound WebSocket connections to the user's `hippo-relay` instance under a paired `host_id`.
3. **End-to-End Encryption (Both Modes)**:
   - **Pairing**: Desktop displays a QR code / setup URI containing `host_id`, endpoint(s), `host_ed25519_pk`, `host_x25519_pk`, and a one-time pairing secret.
   - **Handshake**: Mobile scans QR, generates an ephemeral/device keypair (`client_ed25519`, `client_x25519`), signs the pairing challenge, and waits for explicit desktop approval (`hippo pair approve` or tray confirm).
   - **Session Transport**: Frames use X25519-derived session keys + `ChaCha20-Poly1305` AEAD with monotonic nonces and replay protection. Even in relay mode, `hippo-relay` cannot decrypt prompts, code, or outputs.

### 5.3 Component Architecture

#### A. `hippo-daemon` (Rust)

- **`auth` & `crypto`**: Ed25519 device registry (`~/.hippo/devices.json`), X25519 session negotiation, AEAD frame codec, device revocation.
- **`transport`**: Axum/Tokio WebSocket server (direct mode) + outbound reconnect client (relay mode), sharing one unified message handler.
- **`workspace`**: Allowlisted repository manager (`~/.hippo/workspaces.toml`), canonical path jail, `git status`/`git diff` wrapper, file tree/reader, and optimistic-hash file writer (`base_sha256`).
- **`runner` (`AgentAdapter`)**:
  - Cross-platform subprocess/PTY manager (`tokio::process` + `portable-pty` where needed; process-group/Job-Object cleanup).
  - Emits normalized `JobEvent` stream (`OutputChunk`, `ToolProposal`, `ApprovalRequired`, `StatusChanged`, `Completed`, `Error`).
  - v1 implementation: `GeminiCliAdapter` (exact invocation/streaming flags validated in Phase 0).
- **`quota` (`QuotaAdapter`)**:
  - Tracks per-provider usage windows, reset timestamps, and confidence tags (`Exact`, `Observed`, `Estimated`).
  - Updates SQLite usage counters and emits `QuotaSnapshot` events on change.
- **`ide_bridge`**: Localhost-only WebSocket/IPC listener authenticated with `~/.hippo/daemon.json` local secret. Receives active file, open file list, dirty-buffer set, and linter diagnostics from `hippo-ext`.
- **`store` (SQLite)**: Stores job history, sequenced `JobEvent` logs for replay, approval audit trail, and quota usage records.

#### B. `hippo-relay` (Rust, Optional Stateless Binary/Container)

- Minimal Tokio WebSocket forwarder routing encrypted envelopes by `(host_id, client_id)` with rate limiting and zero disk persistence of payloads.

#### C. `hippo-ext` (TypeScript — VS Code / Antigravity Compatible)

- Watches `~/.hippo/daemon.json` and maintains an auto-reconnecting localhost connection.
- Sends workspace root, active editor path/selection, dirty-file paths, and diagnostic summaries.
- Listens for `FileUpdatedByMobile` events to refresh or show non-intrusive notifications inside the editor.

#### D. `hippo-app` (Flutter — Android & iOS)

- **Device/Host Manager**: QR pairing, secure keychain storage for keys, connection profile switching (Direct/Tailscale vs Relay) with live reachability status.
- **Quota Dashboard**: Per-tool quota cards showing remaining budget/status, confidence badge, reset countdown timer, and local notification scheduling for reset alerts.
- **Prompt & Session Console**: Select workspace & adapter, attach optional active IDE context, stream output with markdown/code rendering, cancel active jobs.
- **Approval Queue**: Dedicated modal/inbox showing exact proposed diffs or shell commands with optional mobile biometric confirmation before signing `Approve`/`Reject`.
- **Code & Diff Browser**: Browse workspace files and `git diff`, inspect dirty-buffer warnings, and perform quick inline text edits saved via `base_sha256`.

### 5.4 Error Handling & Edge Cases

- **Disconnects**: On reconnect, mobile sends `ResumeJob { job_id, last_seen_seq }`; daemon replays buffered SQLite events before resuming live streaming.
- **Dirty Buffer Conflicts**: If `hippo-ext` reports a file has unsaved changes in the IDE, daemon blocks blind writes and returns `DirtyBufferConflict`, prompting the user on mobile.
- **Approval Expiry / Cancellation**: Unanswered approvals expire after configurable TTL (default 15m) without executing side effects; `CancelJob` tears down the entire process tree.
- **Offline Host**: Mobile gracefully displays cached quota timers and `"Host Offline"` state without hanging requests.

### 5.5 Testing Strategy

- **Rust**: Unit tests for crypto handshake, replay protection, path-jail escapes, `base_sha256` conflict handling, and SQLite event replay; cross-OS CI matrix (`ubuntu-latest`, `macos-latest`, `windows-latest`) running integration tests against a deterministic mock CLI binary.
- **IDE Extension**: VS Code extension host tests covering daemon discovery, reconnect backoff, and dirty-buffer sync.
- **Flutter**: Unit tests for E2EE framing/keychain logic and reconnect state machine; widget tests for streaming console, diff viewer, and approval flows; end-to-end smoke test against a local test daemon.
