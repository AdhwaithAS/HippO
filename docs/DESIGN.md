# HippO — Architecture & Design

<p align="center">
  <img src="assets/hippo-logo.png" alt="HippO Logo" width="120">
</p>

> **Repository**: [https://github.com/adhwaithAS/hippo](https://github.com/adhwaithAS/hippo)  
> **Platforms**: Desktop Daemon (`Linux`, `macOS`, `Windows`) · Mobile (`Android`, Flutter) · IDE Extension (`VS Code` / `Antigravity`)

---

## 1. Overview

**HippO** is an open-source mobile-to-desktop AI coding companion consisting of:

- **`hippo-daemon` (Rust)**: Cross-platform host daemon + CLI running alongside your local repositories and AI tools (`agy`, `claude`, `claude-desktop`, `codex`, `opencode`). Also includes an E2EE loopback-only HTTP preview proxy for local dev servers.
- **`hippo-relay` (Rust, optional)**: Stateless end-to-end encrypted WebSocket forwarder for off-LAN connections without a VPN.
- **`hippo-ext` (TypeScript)**: Lightweight VS Code / Antigravity extension bridging active editor context, dirty buffers, and diagnostics over localhost.
- **`hippo-app` (Flutter)**: Android mobile client for prompting, streaming output, reviewing git history/diffs, quick file edits, approving actions, and tracking AI tool quotas.

---

## 2. System Topology

```text
+-----------------------+      WSS (Direct / Tailscale / Tunnel)     +-----------------------+
|   hippo-app (Flutter) | <========================================> |  hippo-daemon (Rust)  |
|   Android             |       or WSS via hippo-relay (E2EE)        |  Linux / macOS / Win  |
+-----------------------+                                            +-----------+-----------+
                                                                                 |
                                              +----------------------------------+----------------------------------+
                                              |                                  |                                  |
                                              v                                  v                                  v
                                   +---------------------+            +---------------------+            +---------------------+
                                   | Local Git Repos     |            | CLI Agent Runners   |            | IDE Extension       |
                                   | (Workspace Jail)    |            | agy, claude,        |            | (Localhost WS)      |
                                   |                     |            | codex, opencode     |            |                     |
                                   +---------------------+            +---------------------+            +---------------------+
```

---

## 3. Security & Connectivity

1. **Direct / VPN / Tunnel Mode**: `hippo-app` connects directly via `ws://` / `wss://` (e.g. Tailscale, LAN, or Cloudflare Tunnel).
2. **Relay Mode (`hippo-relay`)**: Both `hippo-daemon` and `hippo-app` open outbound WebSocket connections to a self-hosted `hippo-relay` instance under a paired `host_id` with Ed25519 relay authentication.
3. **End-to-End Encryption (Both Modes)**:
   - **Pairing**: Desktop generates a QR code / `hippo://pair?d=...` URI containing `host_id`, endpoints, `host_ed25519_pk`, `host_x25519_pk`, and a short-lived pairing secret.
   - **Handshake & Transport**: Ephemeral X25519 key exchange + Ed25519 mutual authentication + HKDF-SHA256 directional keys + `ChaCha20-Poly1305` AEAD with monotonic `seq` replay protection.
   - **Workspace Jail**: Repository paths are canonicalized against `~/.hippo/workspaces.toml` to block `../` and symlink escapes; writes enforce `base_sha256` optimistic concurrency and check IDE dirty-buffer state.

---

## 4. Component Architecture

### A. `hippo-daemon` (`crates/hippo-daemon`)

- **`config`**: Host identity (`~/.hippo/config.toml`), paired devices (`~/.hippo/devices.json`), allowlisted repos (`~/.hippo/workspaces.toml`), local bridge token (`~/.hippo/daemon.json`), and SQLite path (`~/.hippo/hippo.db`).
- **`transport`**: Axum WebSocket server (direct mode) + auto-reconnecting relay client sharing one RPC handler.
- **`workspace`**: Canonical path jail, file tree/reader, `git status` / `git diff` / commit history & file diffs, and `base_sha256`-guarded file writes.
- **`preview`**: Loopback-only (`127.0.0.1`) HTTP preview proxy and active port discovery with strict port allowlisting (blocking HippO's own daemon/IDE bridge ports and local DB/infra ports), SSRF redirect filtering, and 2.5 MB response capping.
- **`runner`**: Cross-platform process manager running `agy`, `claude`, `codex`, and `opencode` in `read_only`, `ask_before_write`, or `auto_safe` modes with process-group / Job-Object cancellation.
- **`quota`**: Tracks provider usage windows and reset timers (`Exact`, `Observed`, `Configured`, `LocalUsage`) and emits `QuotasSnapshot` updates.
- **`agy_history` / `opencode_history` / `desktop_watcher`**: Imports desktop Antigravity and OpenCode sessions and emits `DesktopTaskFinished` alerts when desktop runs complete.
- **`ide_bridge`**: Authenticated localhost WebSocket listener receiving active file, dirty buffers, and diagnostics from `hippo-ext`.
- **`store` (SQLite)**: Stores conversations, turns, sequenced `JobEvent` logs (`last_seen_seq` replay), approvals, and quota records.
- **`service` & `updater`**: Installs/manages background services (`systemd --user`, `launchd`, Windows) and self-updates via `hippo upgrade`.

### B. `hippo-relay` (`crates/hippo-relay`)

- Stateless Tokio WebSocket forwarder routing encrypted envelopes by `(host_id, client_id)` with Ed25519 slot authentication and zero payload persistence.

### C. `hippo-ext` (`extension/`)

- Watches `~/.hippo/daemon.json`, maintains a localhost WebSocket connection to `hippo-daemon`, publishes `IdeContextUpdate` (workspace root, active file, dirty buffers, diagnostics), and handles `FileUpdatedByMobile`.

### D. `hippo-app` (`mobile/`)

- **Pairing & Transport**: QR / URI pairing, `flutter_secure_storage` key storage, direct/relay auto-reconnect, and `HippoKeepAliveService` foreground sync on Android.
- **Chat & Stacked Approvals**: Workspace/adapter/model selection, prompt queuing, streaming markdown output, `last_seen_seq` replay, and direct stacked approval popups (`ApprovalOverlay`) with biometric-gated (`local_auth`) decisions.
- **Browser Preview & Feedback**: Ephemeral mobile loopback HTTP bridge (`LocalPreviewServer`) forwarding traffic over E2EE to workstation dev ports, DOM element inspection, screenshot capture, and direct correction prompt handoff.
- **Code & Git Diffs**: File browser, search, quick edits with `base_sha256` & dirty-buffer checks, working-tree diff, and commit history drill-down.
- **Quotas & Notifications**: Provider quota cards, persistent 5-hour odometer notification (`QuotaOdometerNotifier`), reset alerts, and in-app GitHub Release updates (`AppUpdater`).
