# Hippo — Full Implementation Plan

> Companion to [DESIGN.md](./DESIGN.md). Structured around delivering an end-to-end encrypted vertical slice first, then layering full mobile review/edit UX, quota alerts, and the thin IDE extension.

---

## 1. Proposed Repository Structure

```text
hippo/
├── docs/
│   ├── DESIGN.md
│   └── IMPLEMENTATION_PLAN.md
├── protocol/                     # Shared protocol schemas & test vectors (JSON Schema / docs)
│   ├── schema/
│   └── fixtures/
├── crates/                       # Rust Cargo workspace
│   ├── hippo-proto/              # Shared message types, E2EE envelope, versioned RPC schema
│   ├── hippo-daemon/             # Cross-platform host daemon + CLI (pair, add-workspace, doctor, run)
│   └── hippo-relay/              # Optional stateless E2EE WebSocket relay + Dockerfile
├── extension/                    # TypeScript VS Code / Antigravity bridge extension (hippo-ext)
│   ├── package.json
│   └── src/
└── mobile/                       # Flutter mobile application (hippo-app)
    ├── pubspec.yaml
    └── lib/
```

---

## 2. Phased Delivery Plan

### Phase 0: Discovery & Protocol Freeze

**Goal**: Eliminate uncertainty around target CLI/quota interfaces and lock the wire protocol before writing feature code.

- **Tasks**:
  1. Audit official `gemini` CLI flags, headless/streaming JSON output format, exit/rate-limit codes, and any local/official quota reporting mechanisms across Linux, macOS, and Windows.
  2. Define the versioned `hippo-proto` v1 specification:
     - E2EE transport envelope (`HandshakeInit`, `HandshakeAck`, `EncryptedFrame`)
     - RPC messages (`RunPrompt`, `CancelJob`, `ResumeJob`, `ApprovalResponse`, `ListWorkspaces`, `GetTree`, `ReadFile`, `WriteFile`, `GetDiff`, `GetQuotas`)
     - Event stream messages (`JobEvent`, `ApprovalRequired`, `QuotaSnapshot`, `IdeContextChanged`)
     - Local IPC messages (`hippo-ext` ↔ `hippo-daemon`)
  3. Initialize Cargo workspace (`crates/hippo-proto`, `crates/hippo-daemon`, `crates/hippo-relay`) and CI workflows (GitHub Actions for Linux, macOS, Windows, Flutter).
- **Exit Criteria**:
  - Documented CLI capability matrix for `gemini` CLI.
  - Passing `hippo-proto` serialization/golden fixture tests.

---

### Phase 1: Security, Pairing & Cross-Network Transport

**Goal**: Establish zero-trust encrypted connectivity between `hippo-app` (or CLI test client) and `hippo-daemon`, both directly and via `hippo-relay`.

- **Tasks**:
  1. **Crypto & Identity (`hippo-proto` + `hippo-daemon`)**:
     - Generate/persist host Ed25519 & X25519 keypairs in OS-appropriate config dir (`directories` crate / `~/.hippo/`).
     - Implement QR/CLI pairing flow (`hippo pair`, `hippo pair approve <device>`, `hippo devices revoke <id>`).
     - Implement `ChaCha20-Poly1305` AEAD session encryption with nonce counters and replay rejection.
  2. **Direct WSS + Relay Transport**:
     - `hippo-daemon`: Local/Tailscale WebSocket listener + outbound auto-reconnecting client to configured `hippo-relay` URL.
     - `hippo-relay`: Minimal stateless Tokio WebSocket router forwarding encrypted envelopes by `host_id`/`client_id` with connection limits and rate limiting; add `Dockerfile` + `docker-compose.yml`.
  3. **Daemon CLI & Service Bootstrap**:
     - Commands: `hippo init`, `hippo doctor` (checks tool PATHs, workspace permissions, network mode), `hippo daemon run`.
- **Verification**:
  - Automated E2EE handshake, tampering rejection, replay rejection, and revocation tests.
  - End-to-end test routing encrypted frames from mock client → `hippo-relay` → `hippo-daemon`.

---

### Phase 2: Workspace Engine, CLI Agent Runner & Approval Gates

**Goal**: Execute real prompts safely on allowlisted local repositories with diff/file inspection, approval pauses, and SQLite event replay.

- **Tasks**:
  1. **Workspace Allowlist & Safe File Engine**:
     - `hippo workspace add/remove/list` stored in `~/.hippo/workspaces.toml`.
     - Canonicalized path resolution preventing `../` and symlink escapes outside workspace roots.
     - File tree listing, file reading (with binary/size guards), `git status` / unified `git diff` extraction, and `WriteFile` with `base_sha256` optimistic locking.
  2. **SQLite Persistence**:
     - Schema for `jobs`, `job_events (job_id, seq, payload_json, created_at)`, `approvals`, and `quota_events`.
     - Implement `ResumeJob(last_seen_seq)` replay + live stream handoff without duplicate/dropped events.
  3. **Agent Runner & `GeminiCliAdapter`**:
     - Define `AgentAdapter` Rust trait (`capabilities`, `spawn_job`, `send_approval`, `cancel`).
     - Cross-OS process management (Unix process groups via `setsid`/`killpg`; Windows Job Objects via `windows-sys`) to ensure `CancelJob` cleans up child processes.
     - Implement `GeminiCliAdapter` supporting read-only vs approval-gated execution modes (`read-only`, `ask-before-write`, `auto-safe`).
- **Verification**:
  - Security tests attempting path traversal and symlink escapes (must fail).
  - Optimistic edit conflict tests (`stale base_sha256` rejected).
  - Integration tests with a deterministic mock CLI simulating streaming chunks, approval pause/resume, mid-run disconnect replay, and process-tree kill on Linux/macOS/Windows.

---

### Phase 3: Quota Tracking & Reset Notification Engine

**Goal**: Provide accurate, transparent token/quota visibility and timely reset alerts across platforms.

- **Tasks**:
  1. Define `QuotaAdapter` Rust trait returning `QuotaStatus { provider, remaining_pct_or_tokens, reset_at, confidence: Exact | Observed | Estimated, source_note }`.
  2. Implement `GeminiQuotaAdapter`:
     - Read official quota/usage output if available from Phase 0 findings.
     - Hook rate-limit/reset error parsing from CLI runner output (`Observed`).
     - Maintain SQLite prompt/token usage windows (`Estimated`) with user-configurable window fallback.
  3. Broadcast `QuotaSnapshot` updates over active mobile sessions and expose lightweight `GET /quotas` / RPC polling on reconnect.
  4. Optional webhook/ntfy/self-hosted push trigger hook in `hippo-daemon` for users who want background server-side alerts even when mobile app is backgrounded.
- **Verification**:
  - Unit tests for rolling-window reset math, timezone/clock edge cases, and transition from `Estimated` → `Observed` on simulated rate-limit responses.

---

### Phase 4: Flutter Mobile App (`hippo-app`)

**Goal**: Deliver a clean, fast Android/iOS client focused on remote prompting, diff review, quick edits, approvals, and quota tracking.

- **Tasks**:
  1. **Core Infrastructure**:
     - Dart E2EE client matching `hippo-proto` (X25519 + ChaCha20-Poly1305 via audited FFI/Dart crypto package, e.g. `cryptography`), secure key storage (`flutter_secure_storage`), and connection manager (Direct/Tailscale URL + Relay fallback).
     - QR scanner onboarding & host switcher with explicit Online/Offline state.
  2. **Quota Dashboard & Local Alerts**:
     - Provider cards with remaining meter, confidence badge (`Exact`/`Observed`/`Estimated`), live reset countdown, and local notification scheduling (`flutter_local_notifications`) when a reset window opens.
  3. **Prompt Console & Streaming Output**:
     - Workspace + adapter selector, prompt composer, streaming markdown/code view, job history, and reconnect auto-replay.
  4. **Approval Inbox & Biometric Gate**:
     - Push/in-app queue showing proposed shell commands and syntax-highlighted diffs; optional OS biometric confirmation (`local_auth`) before dispatching signed `Approve`.
  5. **File Browser, Diff Viewer & Quick Editor**:
     - Repo file tree + `git diff` view, unsaved IDE buffer warning banner, lightweight monospace text editor submitting `base_sha256` updates.
- **Verification**:
  - Dart unit tests for crypto handshake & protocol codec cross-checked against Rust `protocol/fixtures/`.
  - Widget tests for streaming replay, conflict banners, and approval modal.
  - End-to-end test running Flutter integration tests against a local mock `hippo-daemon`.

---

### Phase 5: Thin IDE Extension Bridge (`hippo-ext`)

**Goal**: Enrich `hippo-daemon` with live VS Code / Antigravity workspace state without making the IDE a single point of failure.

- **Tasks**:
  1. Scaffold TypeScript VS Code extension targeting VS Code engine `^1.90+` (compatible with VS Code, Antigravity, Cursor, Windsurf).
  2. Auto-discover `~/.hippo/daemon.json` (`port`, `local_token`), connect over `127.0.0.1` WebSocket with exponential backoff.
  3. Emit `IdeContextUpdate`: workspace folder(s), active file path, cursor/selection line range, dirty (unsaved) file list, and summarized error/warning diagnostics.
  4. Handle `FileUpdatedByMobile` notifications (refresh clean buffers / surface status-bar indicator) and register status bar item (`Hippo: Connected / Disconnected`).
- **Verification**:
  - `@vscode/test-electron` integration tests verifying discovery, reconnect after daemon restart, and dirty-buffer conflict detection end-to-end with `hippo-daemon`.

---

### Phase 6: Packaging, Service Installers & Future Adapters

**Goal**: Make cross-OS installation effortless and validate extensibility with a second AI adapter.

- **Tasks**:
  1. Cross-OS service wrappers & docs: `systemd --user` unit (Linux), `launchd` plist (macOS), Windows Task Scheduler / Service setup (`hippo service install`).
  2. Release automation (`cargo-dist` / GitHub Actions) producing signed/checksummed binaries for Linux (`x86_64`/`aarch64`), macOS (`arm64`/`x86_64`), Windows (`x86_64`), plus `.vsix` and Android APK/AAB.
  3. Add second adapter (`ClaudeCodeAdapter` or `CodexCliAdapter`) proving `AgentAdapter` and `QuotaAdapter` extensibility without core daemon changes.

---

## 3. Definition of Done (v1 Milestone)

- User pairs `hippo-app` with `hippo-daemon` via QR code and connects off-LAN (Tailscale or `hippo-relay`) with verified E2EE.
- User views live Gemini CLI / Antigravity quota status & receives reset notification on mobile.
- User dispatches a prompt from mobile on a local repo, disconnects/reconnects mid-stream without losing output, approves a proposed edit/command, inspects git diff, and saves a quick edit safely (with dirty-buffer protection when IDE is open).
- CI passes across Linux, macOS, Windows (Rust), VS Code test host (Extension), and Flutter test suite.
