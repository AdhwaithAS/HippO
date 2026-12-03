# HippO — Repository & Module Overview

> Companion to [DESIGN.md](./DESIGN.md). Summarizes the current workspace structure and what each module implements.

---

## 1. Repository Structure

```text
hippo/
├── crates/
│   ├── hippo-proto/          # Shared wire types, E2EE handshake, ChaCha20-Poly1305 AEAD, benchmarks
│   ├── hippo-daemon/         # Cross-platform Rust host daemon + CLI
│   └── hippo-relay/          # Optional stateless E2EE WebSocket relay + Dockerfile
├── extension/                # TypeScript VS Code / Antigravity bridge extension
├── mobile/                   # Flutter Android application (Dart + Kotlin Android services)
│   ├── android/              # HippoEngineHost, HippoKeepAliveService, QuotaOdometerNotifier
│   ├── lib/                  # Protocol, HippoClient, AppUpdater, UI & widgets
│   ├── benchmark/            # Dart core & widget benchmark harnesses
│   └── integration_test/     # Profile-mode device performance test
├── docs/                     # Architecture, protocol, auto-update, and performance docs
├── docs-site/                # Static documentation & landing site
├── scripts/                  # Packaging helpers (build-deb.sh)
├── install.sh                # Linux/macOS daemon installer
└── install.ps1               # Windows daemon installer
```

---

## 2. Implemented Components

### `crates/hippo-proto`

- Wire message enums (`RelayEnvelope`, `HandshakeMessage`, `ClientMessage`, `HostMessage`, `IdeBridgeMessage`).
- Ed25519 identity + ephemeral X25519 key exchange + HKDF-SHA256 + `ChaCha20-Poly1305` AEAD (`SessionCipher`) with monotonic `seq` replay protection.
- Pairing URI codec (`hippo://pair?d=...`).

### `crates/hippo-daemon`

- **CLI & Service (`main.rs`, `service.rs`, `updater.rs`)**: `hippo pair`, `hippo workspace add/remove/list`, `hippo doctor`, `hippo service install/status/uninstall`, `hippo upgrade`, `hippo daemon`.
- **Transport (`transport.rs`)**: Direct Axum WebSocket server and outbound `hippo-relay` client sharing one encrypted RPC loop.
- **Workspace & Git (`workspace.rs`)**: Canonicalized path jail, directory tree, file read/write with `base_sha256` optimistic locking, working-tree diffs, and commit history/diff inspection.
- **Runners & History (`runner.rs`, `agy_history.rs`, `opencode_history.rs`, `desktop_watcher.rs`)**: Streaming adapters for `agy`, `claude`, `codex`, and `opencode`, desktop session import, and desktop task-completion notifications.
- **Quotas & Store (`quota.rs`, `store.rs`, `ide_bridge.rs`)**: SQLite persistence (`~/.hippo/hippo.db`) for conversations, `JobEvent` replay, approvals, and quota tracking.

### `crates/hippo-relay`

- Lightweight WebSocket router with Ed25519 challenge-response authentication (`RegisterHost` / `RegisterClient`) and opaque `Route` forwarding.

### `extension/`

- VS Code / Antigravity TypeScript extension watching `~/.hippo/daemon.json` and syncing active editor path, dirty buffers, and diagnostics over localhost WebSocket.

### `mobile/`

- **Networking & Crypto (`mobile/lib/protocol/`, `mobile/lib/services/hippo_client.dart`)**: Pure-Dart E2EE client matching `hippo-proto`, direct/relay failover, prompt queue, and `last_seen_seq` replay.
- **Android Services (`mobile/android/app/src/main/kotlin/dev/hippo/hippo_app/`)**: Shared `FlutterEngine` host (`HippoEngineHost`), foreground keep-alive service (`HippoKeepAliveService`), custom 5h quota odometer notification (`QuotaOdometerNotifier`), and in-app APK updater (`AppUpdater` + `FileProvider`).
- **UI (`mobile/lib/ui/`)**: Pairing screen, Prompt/Code/Diff/Quotas workspace (`HomeShell`), `CodeFileViewer`, `GitDiffExplorer`, and `SettingsSheet`.

---

## 3. Verification

- **Rust**: `cargo fmt --all -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo test --workspace` (runs on Linux, macOS, and Windows in CI).
- **Mobile**: `dart format --output=none --set-exit-if-changed lib test`, `dart analyze`, `flutter test`.
- **Docs & Scripts**: `biome ci` on docs/site; `shellcheck` + `shfmt` on shell scripts.
