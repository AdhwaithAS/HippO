<p align="center">
  <img src="docs/assets/hippo-mascot.jpg" alt="Hippo Mascot" width="180" />
</p>

<h1 align="center">Hippo</h1>

<p align="center">
  <strong>Carry your workstation's AI coding agents in your pocket — without trusting the cloud with your code.</strong>
</p>

<p align="center">
  <a href="https://github.com/adhwaithAS/hippo/actions/workflows/ci.yml"><img src="https://github.com/adhwaithAS/hippo/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="extension/LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT" /></a>
  <img src="https://img.shields.io/badge/daemon-Rust-orange.svg" alt="Rust Daemon" />
  <img src="https://img.shields.io/badge/mobile-Flutter-02569B.svg" alt="Flutter Mobile App" />
  <img src="https://img.shields.io/badge/extension-VS%20Code%20%2F%20Antigravity-007ACC.svg" alt="IDE Extension" />
</p>

<p align="center">
  <a href="#why-hippo">Why Hippo</a> ·
  <a href="#features">Features</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#connecting-off-lan">Networking</a> ·
  <a href="#cli-reference">CLI</a> ·
  <a href="#security-model">Security</a> ·
  <a href="#development--testing">Development</a>
</p>

---

## Why Hippo?

If you use **Antigravity (`agy`), Claude Code, OpenAI Codex, or OpenCode** every day, you probably know the feeling: your 5-hour or rolling quota resets while you're away from your desk — out getting food, on a commute, or away from your laptop — and half of that window slips away untouched. Or you kick off a longer coding task, close the lid in your head before walking out the door, and wish you could check the output, inspect the `git diff`, and tap **Approve** from your phone.

**Hippo** solves that without moving your codebase to a hosted cloud IDE or uploading your prompts to a third-party backend.

Like an actual hippo — calm on the surface, heavily armored underneath, and surprisingly fast when it moves — `hippo` runs quietly in the background on your own workstation (`Linux`, `macOS`, or `Windows`). It keeps your local repositories behind a strict path jail, streams prompts through the AI CLI tools already installed on your machine, and talks to your phone over an end-to-end encrypted WebSocket connection.

A couple of deliberate boundaries worth knowing up front:

- **Not a cloud SaaS.** Your workstation stays powered on and runs everything locally against your own repos and subscriptions.
- **Not a phone-sized IDE.** No tiny multi-tab editor chrome or autocomplete popups. Hippo focuses on what actually feels good on a phone: watching quota timers, sending prompts with live IDE context, reviewing diffs, making quick sanity edits, and approving changes before they land.

---

## Features

### Remote Agent Execution (with Session Continuity)

- **Supported CLI adapters:**
  - **Antigravity CLI (`agy`)** — includes warm persistent process pooling (`--input-format stream-json`) per workspace and conversation so follow-up turns don't pay cold-start overhead.
  - **Claude Code (`claude`)** — streaming NDJSON output with conversation resume (`--resume`).
  - **OpenAI Codex (`codex`)** — streaming JSON execution (`codex exec --json`) in `read-only` or `workspace-write` sandbox modes.
  - **OpenCode (`opencode`)** — streaming JSON execution (`opencode run --format json`) with `plan` / `build` agents, auto-approval, model discovery via `opencode models`, and session resume (`--session`).
- **Multi-turn conversations:** Chats are saved in SQLite (`~/.hippo/hippo.db`) so you can switch, rename, resume, or delete threads directly from your phone.
- **Zero lost output on flaky connections:** Every streamed event gets a monotonic sequence number. If your phone switches from Wi-Fi to 5G mid-run, reconnecting automatically replays buffered events from `last_seen_seq`.

### Safety Modes & Biometric Approvals

Pick how much autonomy each prompt gets right from the composer:

- **Read-Only:** Runs in plan / read-only mode so the agent can inspect code and propose answers without touching disk.
- **Ask Before Write:** Runs a planning pass first, pauses before executing edits or shell commands, and drops an approval card in your mobile **Approvals** queue. Confirmations can optionally require your phone's biometric lock (Face ID / Touch ID / fingerprint).
- **Auto-Safe:** Runs sandboxed / edit-accepted execution when you want the agent to apply routine changes directly.

### Live Quota Tracking & Reset Notifications

Stop guessing when your next window opens:

- **Exact Antigravity limits:** Periodically checks `agy -p "/usage" --output-format json` to show live 5-hour and weekly buckets across model groups (Gemini, Claude/GPT).
- **Local session log parsing:** Reads exact rate-limit and token stats from `~/.codex/sessions/*.jsonl`, local token/request counts from `~/.claude/projects/*.jsonl`, and OpenCode message/token usage from `~/.local/share/opencode/opencode.db`.
- **Rate-limit detection & custom budgets:** Detects 429/quota errors from CLI output (`Observed`) and lets you configure your own request caps per provider or model (`hippo quota set`, or right inside the mobile app).
- **Clear confidence labels:** Every quota card tells you where the number came from (`Exact`, `Observed`, `Configured`, or `LocalUsage`).
- **Mobile alerts:** Schedule local notifications when a quota window resets, or turn on the persistent 5-hour odometer notification on mobile.

### File Browser, Diff Viewer & Quick Edits

- **Browse & read:** Navigate your allowlisted repositories and inspect files directly on mobile (with UTF-8 and 512 KB read guards).
- **Inspect `git diff`:** Check unstaged changes before or after an agent finishes a run.
- **Jump from chat to code:** Tapping file links inside streamed markdown replies opens the file straight in the **Code** tab.
- **Safe inline edits:** Saving a file checks `base_sha256` against disk so you never blindly overwrite newer edits, and checks with the IDE extension to block overwrites if that file has unsaved changes open on your desktop.

### Thin IDE Bridge (`hippo-ext`)

Compatible with **VS Code**, **Antigravity**, **Cursor**, and **Windsurf**. The extension is completely optional — `hippo-daemon` still works 24/7 even with every editor closed — but when an IDE is open, `hippo-ext` connects over localhost (`127.0.0.1:7750`) to stream:

- Active file path
- Unsaved (dirty) buffer warnings
- Error and warning diagnostics (`ERR` / `WARN`)
- Active IDE AI extensions and language models
- Non-intrusive status bar alerts when you save an edit from mobile

### Clean Mobile App (`hippo-app`)

Built in Flutter on an 8px spacing scale with four focused tabs (**Quotas**, **Prompt**, **Code**, **Approvals**), **White (Light)** / **Dark** / **Auto** themes, four accent presets (**Slate Teal**, **Monochrome**, **Cobalt**, **Amber**), QR code onboarding, and an offline-aware connection switcher (**Direct** vs **Relay**).

---

## Architecture

```text
+--------------------------+        E2EE WebSocket (WSS / WS)        +---------------------------+
|    hippo-app (Flutter)   | <=====================================> |    hippo-daemon (Rust)    |
|     Android  /  iOS      |   Direct LAN · Tailscale · CF Tunnel    |  Linux · macOS · Windows  |
+--------------------------+     or via stateless hippo-relay        +-------------+-------------+
                                                                                   |
                                     +---------------------------------------------+---------------------------------------------+
                                     |                                             |                                             |
                                     v                                             v                                             v
                         +-----------------------+                     +-----------------------+                     +-----------------------+
                         |   Local Git Repos     |                     |   AI CLI Runners      |                     |   hippo-ext (IDE)     |
                         | Canonical Path Jail   |                     | agy · claude · codex  |                     | ws://127.0.0.1:7750   |
                         |                       |                     | · opencode            |                     |                       |
                         +-----------------------+                     +-----------------------+                     +-----------------------+
```

### Repository Layout

| Component             | Path                                         | What it does                                                                                                                                                                                |
| :-------------------- | :------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Protocol & Crypto** | [`crates/hippo-proto`](crates/hippo-proto)   | Shared RPC schema, relay envelopes, pairing bundle URI codec, and E2EE cryptography (`Ed25519`, `X25519`, `HKDF-SHA256`, `ChaCha20-Poly1305`).                                              |
| **Host Daemon & CLI** | [`crates/hippo-daemon`](crates/hippo-daemon) | Cross-platform Rust binary (`hippo`) managing workspaces, path jails, `git diff`, CLI subprocess runners, quota engine, SQLite event log, Cloudflare tunnel loop, and localhost IDE bridge. |
| **Stateless Relay**   | [`crates/hippo-relay`](crates/hippo-relay)   | Optional `Docker`-ready WebSocket forwarder (`0.0.0.0:8443`) for off-LAN connections without VPNs or port forwarding. Inspects only `host_id` and `client_id`.                              |
| **IDE Extension**     | [`extension`](extension)                     | Thin TypeScript extension (`hippo-ext`) for VS Code / Antigravity / Cursor / Windsurf.                                                                                                      |
| **Mobile Client**     | [`mobile`](mobile)                           | Cross-platform Flutter app (`hippo_app`) for Android and iOS.                                                                                                                               |
| **Packaging & Docs**  | [`scripts`](scripts), [`docs`](docs)         | Debian `.deb` packager, architecture spec, wire protocol notes, and implementation plan.                                                                                                    |

---

## Quick Start

### Prerequisites

- At least one supported CLI tool installed and signed in on your workstation: **Antigravity (`agy`)**, **Claude Code (`claude`)**, **OpenAI Codex (`codex`)**, or **OpenCode (`opencode`)**.
- **`git`** on your `PATH`.
- _(Optional for remote 4G/5G access)_ **`cloudflared`**, **Tailscale**, or a self-hosted **`hippo-relay`**.

### 1. Install the Desktop Daemon (`hippo`)

**Linux & macOS**

```bash
curl -fsSL https://raw.githubusercontent.com/adhwaithAS/hippo/main/install.sh | bash
```

_(If you run `./install.sh` from inside a cloned copy of this repo, it builds the release binary locally with Cargo instead of downloading from GitHub Releases.)_

**Debian / Ubuntu (`.deb` package)**

```bash
./scripts/build-deb.sh
sudo dpkg -i dist/hippo_0.1.0_amd64.deb
```

The `.deb` post-install script also fetches `cloudflared` automatically if it isn't already installed so remote `wss://` quick tunnels work out of the box.

**Windows (PowerShell)**

```powershell
irm https://raw.githubusercontent.com/adhwaithAS/hippo/main/install.ps1 | iex
```

<details>
<summary>Or build the daemon manually from source</summary>

```bash
cargo build --release -p hippo-daemon
./target/release/hippo --help
```

</details>

### 2. Initialize, Register a Repo & Pair Your Phone

If you used `install.sh` or `install.ps1`, `hippo init` and `hippo service install` have already run for you. Otherwise, run:

```bash
hippo init
hippo service install          # systemd --user (Linux), launchd (macOS), or Scheduled Task (Windows)
```

Then allowlist the repositories you want accessible from mobile, check your setup, and generate a pairing QR code:

```bash
hippo workspace add /path/to/your/repo
hippo doctor
hippo pair
```

`hippo pair` prints a QR code directly in your terminal along with a short-lived `hippo://pair?d=...` URI (valid for 5 minutes by default).

### 3. Install the IDE Extension (Optional)

You can install the prebuilt `.vsix` inside [`extension/`](extension) or build it from source:

```bash
cd extension
npm ci
npm run package
code --install-extension hippo-ext-0.1.0.vsix
# or for Antigravity:
antigravity --install-extension hippo-ext-0.1.0.vsix
```

Once active, look for `Hippo: Connected` in your editor's bottom-left status bar. You can also trigger `Hippo: Reconnect to Daemon` from the command palette at any time.

### 4. Launch the Mobile App (`hippo-app`)

Make sure Flutter (Dart SDK `^3.9.2`) is installed, then run or build for your device:

```bash
cd mobile
flutter pub get
flutter run
```

Tap **Scan Desktop QR** (or paste the `hippo://pair?d=...` URI) and you're connected.

---

## Connecting Off-LAN

Hippo supports three ways to reach your workstation when your phone isn't on the same Wi-Fi network. You can switch between **Direct** and **Relay** modes or edit URLs anytime inside the app's **Settings** sheet.

### Option A: Built-in Cloudflare Quick Tunnel (Default)

`hippo-daemon` enables `cloudflare_tunnel = true` by default in `~/.hippo/config.toml`. When `cloudflared` is installed, the daemon spawns an ephemeral quick tunnel pointing to your local WebSocket port (`7749`), captures the generated `https://*.trycloudflare.com` endpoint, and stores `wss://<host>.trycloudflare.com/ws` in `~/.hippo/daemon.json`. Running `hippo pair` includes that `wss://` URL automatically — zero router config, zero VPNs.

To disable it:

```bash
hippo init --tunnel false
```

### Option B: Tailscale or LAN Direct

When running `hippo pair`, Hippo automatically checks `tailscale ip -4` and your reachable IPv4 interfaces and bundles `ws://<ip>:7749/ws` endpoints. If you front `hippo-daemon` with your own TLS reverse proxy (Caddy, Nginx, Tailscale Serve), pass it explicitly:

```bash
hippo pair --direct-url wss://workstation.your-tailnet.ts.net/ws
```

### Option C: Self-Hosted Stateless Relay (`hippo-relay`)

If you prefer outbound-only connections on both your laptop and your phone without a VPN, spin up `hippo-relay` on any small VPS behind TLS:

```bash
cd crates/hippo-relay
docker compose up -d
```

`hippo-relay` listens on `0.0.0.0:8443` by default (override via `HIPPO_RELAY_BIND`) and exposes `/healthz` and `/ws`. Once placed behind TLS (e.g. `wss://relay.example.com/ws`), configure your host daemon to connect outbound:

```bash
hippo init --relay-url wss://relay.example.com/ws
# restart your service, then generate a pairing QR containing the relay URL:
hippo pair --relay-url wss://relay.example.com/ws
```

The relay keeps zero payload state on disk and cannot decrypt your prompts, files, or outputs.

---

## CLI Reference

Every command accepts a global `--state-dir <path>` flag if you want to keep state somewhere other than `~/.hippo`.

| Command                                                            | Description                                                                                                                                                    |
| :----------------------------------------------------------------- | :------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `hippo init [--relay-url URL] [--bind ADDR] [--tunnel BOOL]`       | Initialize or update `~/.hippo/config.toml` and host Ed25519 keys. Default bind is `0.0.0.0:7749`.                                                             |
| `hippo doctor`                                                     | Verify config, bind address, relay/tunnel URLs, and check `PATH` availability for `agy`, `claude`, `codex`, `opencode`, `cloudflared`, `tailscale`, and `git`. |
| `hippo workspace add <PATH> [--name LABEL]`                        | Canonicalize and allowlist a local repository for remote access.                                                                                               |
| `hippo workspace list`                                             | Show all registered workspaces and their short IDs.                                                                                                            |
| `hippo workspace remove <ID>`                                      | Remove a workspace from the allowlist.                                                                                                                         |
| `hippo pair [--ttl-secs 300] [--direct-url URL] [--relay-url URL]` | Generate a one-time pairing secret, print a terminal QR code, and output a `hippo://pair?d=...` URI.                                                           |
| `hippo devices list`                                               | List all paired mobile devices and their revocation status.                                                                                                    |
| `hippo devices revoke <CLIENT_UUID>`                               | Permanently block a previously paired mobile device.                                                                                                           |
| `hippo quota set <PROVIDER> --requests <N> [--window-hours 1]`     | Set a custom request budget for a provider (e.g., `claude`, `codex`, `opencode`) or specific model (`agy:Gemini 4 Hydrogen (High)`).                           |
| `hippo quota clear <PROVIDER>`                                     | Clear a custom quota budget.                                                                                                                                   |
| `hippo service install`                                            | Install and start the background user service (`systemd --user` on Linux, `launchd` on macOS, Scheduled Task `HippoDaemon` on Windows).                        |
| `hippo service uninstall`                                          | Stop and remove the installed user service.                                                                                                                    |
| `hippo daemon run`                                                 | Run the daemon directly in the foreground (direct WebSocket on `:7749`, IDE bridge on `127.0.0.1:7750`, plus optional relay and Cloudflare tunnel).            |

### Local State Directory (`~/.hippo/`)

- `config.toml` — Host UUID, Ed25519 keypair, bind address, tunnel/relay settings, custom binary paths, and quota budgets (`0600` on Unix).
- `workspaces.toml` — Registered repository allowlist (`0600` on Unix).
- `devices.json` — Paired mobile device public keys, revocation flags, and active one-time pairing secret (`0600` on Unix).
- `daemon.json` — Runtime lockfile containing PID, ports, the `local_token` for `hippo-ext`, and any active `trycloudflare.com` WebSocket URL (`0600` on Unix).
- `hippo.db` — SQLite WAL database storing conversations, jobs, sequenced `job_events`, and quota usage records.

---

## Security Model

Hippo assumes the network between your phone and your desk might be untrusted — coffee-shop Wi-Fi, cellular carriers, or a relay VPS — so encryption and host boundaries live at the application layer:

1. **Identity & Handshake:** Both host and phone hold persistent `Ed25519` identity keys. Pairing requires scanning or pasting a time-limited one-time `pairing_secret` generated by `hippo pair`. Every connection negotiates fresh ephemeral `X25519` keys signed by both `Ed25519` keys over a domain-separated transcript (`hippo-handshake-v1`).
2. **Authenticated Encryption & Replay Defense:** Session traffic derives separate directional 256-bit keys (`hippo-e2ee-v1-c2h` and `hippo-e2ee-v1-h2c`) via `HKDF-SHA256` and encrypts every frame using `ChaCha20-Poly1305` with strictly monotonic 96-bit nonces. Out-of-order or replayed frames are rejected immediately.
3. **Strict Workspace Jail:** Every file browse, read, and write resolves via canonical path verification and rejects `..` traversal, absolute paths, and symlinks pointing outside allowlisted repositories.
4. **Optimistic File Concurrency:** Mobile edits send the file's `base_sha256` and fail with `HashMismatch` if the file changed on disk, or `DirtyBufferConflict` if the open IDE reports unsaved buffer edits.
5. **Clean Cancellation:** Cancelling a job kills the entire subprocess tree (`kill -TERM -<pgid>` on Unix, `taskkill /F /T` on Windows) so orphan agent processes aren't left behind.
6. **Instant Revocation:** Lost your phone? Run `hippo devices revoke <client_id>` on your workstation to cut off its access immediately.

---

## Development & Testing

All stacks are verified automatically in [GitHub Actions CI](.github/workflows/ci.yml) across Linux, macOS, and Windows, and can be run locally via [`justfile`](justfile):

```bash
# Run all linters, format checks, and tests (requires just, shellcheck, shfmt, Rust, Flutter, Node)
just check

# Or per stack:
# 1. Rust workspace (hippo-proto, hippo-daemon, hippo-relay)
just fmt-rust-check && just lint-rust && just test-rust

# 2. Flutter mobile app
just fmt-flutter-check && just lint-flutter && just test-flutter

# 3. Extension, docs, and docs-site (Biome)
cd extension && npm ci && cd ..
just ci-biome && just test-extension

# 4. Shell scripts (shellcheck + shfmt)
just lint-scripts && just fmt-scripts-check
```

### Building Release Artifacts Locally

- **Daemon binary:** `cargo build --release -p hippo-daemon`
- **Debian `.deb`:** `./scripts/build-deb.sh` (outputs to `dist/hippo_0.1.0_<arch>.deb`)
- **IDE `.vsix`:** `cd extension && npm run package`
- **Relay container:** `cd crates/hippo-relay && docker compose build`

---

## Documentation

Want to dig deeper into how the pieces fit together?

- [`docs/DESIGN.md`](docs/DESIGN.md) — System design, decision log, threat model, and non-goals
- [`docs/PROTOCOL.md`](docs/PROTOCOL.md) — E2EE handshake math, relay framing, CLI flags, and v1 RPC messages
- [`docs/IMPLEMENTATION_PLAN.md`](docs/IMPLEMENTATION_PLAN.md) — Phased architecture breakdown
- [`extension/README.md`](extension/README.md) — IDE bridge notes

---

## Contributing

Contributions are very welcome — whether that's adding support for another coding CLI (`AdapterKind` and `QuotaManager` in `crates/hippo-daemon`), smoothing out mobile UX edge cases, improving Windows/macOS packaging, or reporting bugs you hit on real repos.

If you're planning a bigger change, feel free to open an issue first to chat through the design before spending hours writing code. When opening a PR, please run the test suite for the component(s) you touched (`cargo test --workspace`, `npm test`, and/or `flutter test`).

---

## License

Licensed under the **MIT License** — see [`extension/LICENSE`](extension/LICENSE) and [`Cargo.toml`](Cargo.toml).
