# Hippo Security & Optimization Audit

**Scope Audited:** Complete workspace (`hippo-proto`, `hippo-daemon`, `hippo-relay`, `extension` (`hippo-ext`), `mobile` (`hippo_app`), installers, packaging scripts, and container config).  
**Methodology:** Static source-code inspection across all components plus workspace metadata checks (`cargo clippy --workspace --all-targets`, artifact inspection). No destructive testing or external network checks were executed.

---

## Executive Summary

Hippo already establishes strong foundational security instincts — most notably end-to-end encryption (`Ed25519` + `X25519` + `HKDF-SHA256` + `ChaCha20-Poly1305` with monotonic nonces), a canonicalized workspace path jail, optimistic `base_sha256` + IDE dirty-buffer write checks, and process-group job cancellation.

However, the audit uncovered **22 security issues** (including **2 Critical**, **9 High**, **8 Medium**, and **3 Low** findings) and **11 significant optimization bottlenecks**. The highest-risk issues center around **unauthenticated relay routing and session management** (allowing host/client slot hijacking and trivial remote DoS against active relay sessions), **cleartext pairing secret transmission during QR pairing**, **dangling-symlink bypasses in the workspace write jail**, **fail-open biometric approval on mobile**, and **CLI argument/flag handling in agent subprocess spawning**.

On the performance side, Hippo currently suffers from **redundant synchronous subprocess spawns inside async RPC handlers** (notably calling `installed_map()` — which spawns 3 sequential CLIs — on every `GetQuotas` and `SetQuotaBudget` call even though the result is discarded), **per-chunk `fsync`-backed SQLite `MAX(seq)` writes**, **repeated full-file JSONL parsing without caching**, **double JSON serialization + Base64 encoding on relay traffic**, and **$O(N^2)$ full-tree widget rebuilds and markdown re-parsing on every streamed token in Flutter**.

### Speedup Potential Summary

> **Note:** End-to-end turn wall-clock latency for AI coding tasks is dominated by external LLM inference (`agy` / `claude` / `codex` API calls). The estimates below measure **Hippo's own control-plane, streaming, storage, relay, and UI overhead**, derived analytically from the observed code paths (not runtime microbenchmarks).

| Workload / Subsystem | Current Bottleneck | Estimated Speedup After Fixes |
| :--- | :--- | :--- |
| **`GetQuotas` & `SetQuotaBudget` RPCs** | 3 sequential dead CLI spawns + full `~/.claude`/`~/.codex` JSONL walk + unindexed SQLite scans | **~40× – 200× faster** (~400–2,000 ms → ~2–10 ms on warm cache; **>95% reduction**) |
| **`ListAdapters` RPC** | 3 sequential blocking OS process spawns (`agy`, `claude`, `codex`) on every connect | **~3× faster** cold (parallel probes) / **>100× faster** warm (TTL cache) |
| **Streaming Job Event Persistence (`store.rs`)** | Per-chunk `SELECT MAX(seq)` + autocommit WAL `fsync` + `Mutex<Connection>` on Tokio thread | **~10× – 50× higher throughput** (batching + `AtomicU64` seq + `synchronous=NORMAL`) |
| **Conversation Load & List (`store.rs`)** | N+1 `job_events` queries + unindexed `jobs(conversation_id)` correlated subqueries | **~5× – 20× faster** as conversation history grows |
| **Mobile Streaming UI (`home_shell.dart`)** | Root `ListenableBuilder` rebuilds all 4 tabs + $O(N^2)$ full markdown re-parse on every token | **~10× – 50× less UI CPU work** on multi-KB responses (smooth 60–120 FPS vs jank) |
| **Connect-to-Interactive Startup** | Sequential `await sendRpc` calls + un-cached `installed_map()` + redundant disk config reads | **~3× – 8× faster** time-to-dashboard |
| **Relay Wire Overhead & Throughput** | Double JSON encoding (`payload_json` inside JSON) + Base64 + full re-serialize in `hippo-relay` | **~30–40% smaller frames**, **~2× – 4× higher relay packet throughput** |
| **IDE Extension CPU While Typing (`extension.ts`)** | `vscode.extensions.all` + `vscode.lm.selectChatModels({})` IPC every 250 ms keystroke | **~70–90% less extension-host CPU & IPC traffic** |
| **Daemon Release Binary Size** | Default `qrcode` (`image` + `moxcms`), `tokio` `full` features, no LTO/strip in `Cargo.toml` | **~40–60% smaller binary** (currently 11 MB → ~4.5–6.5 MB) |

---

## Part 1: Security Issues

### Summary Matrix

| ID | Severity | Component | Title |
| :--- | :--- | :--- | :--- |
| **S-01** | Critical | `hippo-relay` | Unauthenticated `RegisterHost` Hijacking & Host Impersonation / DoS |
| **S-02** | Critical | `hippo-relay` / `hippo-daemon` | Unauthenticated Client Slot Hijacking & Spoofed-Frame Session Kill |
| **S-03** | High | `hippo-proto` / `hippo-daemon` / `mobile` | Cleartext `pairing_secret` Over `ws://` / Relay & Unbound Transcript Fields |
| **S-04** | High | `hippo-daemon` | Dangling-Symlink Arbitrary File Write Outside Workspace Jail |
| **S-05** | High | `mobile` | Biometric Approval Guard Fails Open (`return true` on Error/Unsupported) |
| **S-06** | High | `hippo-daemon` (`runner.rs`) | CLI Option/Argument Injection (`--` Missing) & Unsafe `AutoSafe` / Approval Semantics |
| **S-07** | High | `hippo-daemon` (`transport.rs`) | Unauthenticated Replay of `HandshakeInit` Overwrites Active Relay Sessions |
| **S-08** | High | `hippo-daemon` (`ide_bridge.rs`) | Localhost IDE Bridge Lacks Origin Check (CSWSH), Frame Size Limit & Auth Timeout |
| **S-09** | High | `hippo-daemon` (`config.rs`, `store.rs`) | Secret File Permission TOCTOU (`0644` Window) & Unprotected `hippo.db` |
| **S-10** | High | `hippo-daemon` (`service.rs`) | Unescaped Template / PowerShell Code Injection in Service Installers |
| **S-11** | High | `install.sh` / `install.ps1` / `build-deb.sh` | Unverified Remote Binary Downloads (Including Root `.deb` `postinst`) |
| **S-12** | Medium | `hippo-daemon` (`transport.rs`) | Missing Constant-Time Secret Checks, Brute-Force Lockout & Pairing Oracle |
| **S-13** | Medium | `hippo-proto` / `mobile` | Missing AEAD Associated Data (AAD) & Out-of-Order Async Encrypt Race |
| **S-14** | Medium | `hippo-daemon` (`transport.rs`, `config.rs`) | Default `0.0.0.0:7749` + `cloudflare_tunnel = true` Without Conn Caps / Timeout |
| **S-15** | Medium | `hippo-daemon` (`transport.rs`, `store.rs`) | Cross-Workspace Conversation IDOR & Missing Scoping on Job/Conv RPCs |
| **S-16** | Medium | `hippo-daemon` (`workspace.rs`) | Unbounded Pre-Check File Read (`OOM` DoS) & `list_tree` Symlink Following |
| **S-17** | Medium | `mobile` (`AndroidManifest.xml`, `build.gradle.kts`) | Global `usesCleartextTraffic="true"` & Debug Key Signing in Release |
| **S-18** | Medium | `mobile` (`hippo_client.dart`) | Relay Frame Error Disconnects Client & Persistent Re-Send of `pairing_secret` |
| **S-19** | Medium | `hippo-relay` | No TLS, Rate Limiting, Connection Caps, or Idle Timeouts |
| **S-20** | Low | `hippo-daemon` (`runner.rs`) | Prompt Injection Surface via Unsanitized `IdeContext` & Weak `SIGTERM`-Only Kill |
| **S-21** | Low | `hippo-daemon` (`main.rs`) | Stale `daemon.json` Lockfile Retained After Shutdown |
| **S-22** | Low | `hippo-relay` (`Dockerfile`) | Non-Reproducible Container Build (Omits `Cargo.lock`, Unpinned Base Tags) |

---

### Detailed Security Findings

#### S-01 [Critical] Unauthenticated `RegisterHost` Hijacking & Host Impersonation / DoS
- **Location:** `crates/hippo-relay/src/main.rs:99-103`, `155-159` (`handle_socket`, `RelayState.hosts`)
- **Mechanics:** Any WebSocket client connecting to `/ws` on `hippo-relay` can send `RelayEnvelope::RegisterHost { host_id }` for any `Uuid`. The relay unconditionally executes `state.hosts.write().await.insert(host_id, tx.clone())` without verifying a signature from `host_ed25519_sk` or rejecting duplicate registrations. Furthermore, when that socket disconnects, `state.hosts.write().await.remove(&host_id)` deletes the `host_id` entry even if the legitimate host had already re-registered over it.
- **Impact:** Any party who knows or discovers a `host_id` can immediately kick the legitimate workstation off the relay, continuously DoS the host, intercept incoming `HandshakeInit` envelopes (including plaintext `pairing_secret`, `client_id`, `client_name`), and correlate client connection metadata.
- **Remediation:**
  1. Require challenge-response authentication on `RegisterHost`: the relay issues a random 32-byte nonce upon WS connect, and the host registers `{ host_id, host_ed25519_pk, nonce, sig }` (optionally requiring a relay auth token or host-ID binding to `SHA256(host_ed25519_pk)`).
  2. Key `hosts` with a connection generation/instance ID (e.g., `(tx, conn_id)`) so disconnecting an older/replaced socket never removes a newer active registration.
  3. Reject `RegisterHost` if an active authenticated socket for that `host_id` is already connected (or force-close the old one only after signature verification).

#### S-02 [Critical] Unauthenticated Client Slot Hijacking & Spoofed-Frame Session Kill
- **Location:** `crates/hippo-relay/src/main.rs:132-148`, `160-162`; `crates/hippo-daemon/src/transport.rs:265-315`
- **Mechanics:**
  1. On `hippo-relay`, any non-host connection sending `RelayEnvelope::Route { host_id, client_id, .. }` immediately overwrites `state.clients.insert((host_id, client_id), tx.clone())` and mutates `role = ConnRole::Client(host_id, client_id)` with zero authentication. A single socket can overwrite arbitrary `(host_id, client_id)` slots on consecutive messages.
  2. On `hippo-daemon` (`transport.rs:285`), `RelayKind::HandshakeInit` verifies `init.client_id`, yet inserts the cipher into `sessions` keyed by the **outer** `RelayEnvelope::Route.client_id` without checking `init.client_id == client_id`.
  3. On `hippo-daemon` (`transport.rs:308-315`), if `cipher.decrypt(&frame)` returns an error for any incoming `EncryptedFrame` routed under `(host_id, client_id)`, the daemon immediately runs `map.remove(&client_id)`, destroying the legitimate client's active session.
- **Impact:** Anyone who knows `(host_id, client_id)` can steal the relay return path (`HandshakeAck` / `EncryptedFrame` ciphertexts), evict the victim's client registration on disconnect, or terminate an active legitimate E2EE session on `hippo-daemon` with a single malformed `EncryptedFrame` packet.
- **Remediation:**
  1. In `hippo-daemon`: assert `init.client_id == client_id` before accepting a relay handshake; never delete an established `SessionCipher` from `sessions` on `DecryptFailed` or `ReplayDetected` for an unauthenticated outer envelope (drop the malformed frame and log/rate-limit instead, or bind each relay socket with an authenticated token).
  2. In `hippo-relay`: assign a unique per-connection `conn_id` or require client signature verification over a relay-issued connection challenge before claiming `(host_id, client_id)`, and forbid changing `ConnRole` once established.

#### S-03 [High] Cleartext `pairing_secret` Over `ws://` / Relay & Unbound Transcript Fields
- **Location:** `crates/hippo-proto/src/crypto.rs:117-126, 223-235, 370-383`; `crates/hippo-daemon/src/main.rs:241`; `mobile/lib/services/hippo_client.dart:390, 439`
- **Mechanics:** `HandshakeInit` carries `pairing_secret: Option<String>` in plaintext inside the handshake JSON message (both on direct `ws://` LAN sockets and inside `RelayEnvelope::Route.payload_json`). In addition, `handshake_init_transcript` signs only `(HANDSHAKE_DOMAIN, host_id, client_id, client_eph_pk, client_nonce)`, leaving `pairing_secret` and `client_name` unsigned.
- **Impact:** A passive eavesdropper on local Wi-Fi (`ws://<lan-ip>:7749/ws`) or a compromised/curious `hippo-relay` observes the one-time `pairing_secret` in cleartext while pairing is active. If an active attacker races or blocks the client's handshake and submits their own `HandshakeInit` containing the stolen `pairing_secret` and their own `Ed25519` key, they permanently register their own device in `devices.json` and consume the one-time secret.
- **Remediation:**
  1. Never send `pairing_secret` in plaintext. Instead, either derive a PAKE/PSK key from `pairing_secret` (mixing `SHA256(pairing_secret)` into `HKDF` salt/IKM alongside the `X25519` shared secret and verifying an encrypted key-confirmation tag in frame 1), or send `pairing_secret` encrypted inside the first `EncryptedFrame` (or a dedicated encrypted pairing-claim step) *after* `X25519` key agreement authenticated by `host_ed25519_pk`.
  2. Include `client_name` (and `client_ed25519_pk`) in `handshake_init_transcript` so identity metadata cannot be altered in transit.

#### S-04 [High] Dangling-Symlink Arbitrary File Write Outside Workspace Jail
- **Location:** `crates/hippo-daemon/src/workspace.rs:55-86, 167-193` (`resolve_jailed_path`, `write_file_optimistic`)
- **Mechanics:** When `must_exist == false` (used by `write_file_optimistic`), `resolve_jailed_path` checks `if must_exist || joined.exists()`. Because `Path::exists()` follows symlinks, it returns **`false`** for a broken/dangling symlink inside the repository (for example, a symlink pointing to a non-existent file outside the repository). Execution then falls through to the ancestor check (lines 69–85), which verifies the symlink's *parent* directory is inside `root_canon` and returns `Ok(joined)`. Next, `write_file_optimistic` checks `if target.exists()` (again `false`!), requires `base_sha256 == ""`, and executes `fs::write(&target, ...)` without `O_NOFOLLOW`. On Unix/Linux/macOS, `open(..., O_CREAT | O_WRONLY | O_TRUNC)` follows the dangling symlink and creates/writes the external target file. (Additionally, a classic TOCTOU window exists between `canonicalize` and `fs::read`/`fs::write`.)
- **Impact:** Any dangling symlink inside a registered repository (e.g., from an untrusted repo or created by an agent) lets `WriteFile` create or overwrite files outside the workspace boundary.
- **Remediation:**
  1. Check `fs::symlink_metadata(&joined)` (which does *not* follow symlinks). Reject any existing symlink at the target path or any intermediate path component that is a symlink pointing outside `root_canon` (walk path components with `symlink_metadata` or open directory FDs incrementally with `O_NOFOLLOW` / `openat` via `cap-std` or `rustix`).
  2. Write via `OpenOptions` with `O_NOFOLLOW` on Unix and atomic temp-file + `rename` inside the verified parent directory.

#### S-05 [High] Biometric Approval Guard Fails Open (`return true` on Error/Unsupported)
- **Location:** `mobile/lib/services/device_services.dart:288-299` (`LocalBiometricGuard.confirmApproval`)
- **Mechanics:**
  ```dart
  final supported = await _auth.isDeviceSupported();
  if (!supported) return true;
  return await _auth.authenticate(...);
  ...
  } catch (_) {
    return true;
  }
  ```
  If the device lacks biometric/PIN support or `LocalAuthentication` throws any `PlatformException` (e.g., locked out, not enrolled, fragment error, OS interruption), `confirmApproval` returns `true` — approving execution despite `requireBiometricApproval == true`. Furthermore, approval enforcement is purely client-side UI state (`ApprovalDecision` carries only a boolean without a cryptographic signature over `approval_id` and proposed action).
- **Impact:** A user expecting biometric protection on destructive agent runs can have approvals silently auto-confirmed if device auth errors or is unavailable.
- **Remediation:**
  1. Fail closed (`return false`) in both `!supported` and `catch` paths, surfacing an actionable error message to the user if biometrics/PIN are unavailable.
  2. Optionally bind `ApprovalDecision` with an `Ed25519` signature over `(job_id, approval_id, approved, command_or_diff_hash)` verified by `hippo-daemon`.

#### S-06 [High] CLI Option/Argument Injection (`--` Missing) & Unsafe `AutoSafe` / Approval Semantics
- **Location:** `crates/hippo-daemon/src/runner.rs:57-195, 362-398, 516-577`
- **Mechanics:**
  1. In `AdapterKind::build_args` (`runner.rs:160-172`), `codex exec --json --sandbox <mode> <prompt>` passes `prompt` as a positional CLI argument with **no `--` end-of-options separator**. A prompt beginning with `-` (e.g., `--sandbox`, `--cd`, `-c`, etc.) can be parsed by `codex` as CLI flags rather than prompt text. Similarly, `model` and `conversation_id` are forwarded directly to `--model`, `--conversation`, and `--resume` without validating against allowed character sets or known IDs.
  2. In `runner.rs:71-78, 114-121`, `ExecutionPhase::AutoSafe` (which is also the default mode in `mobile/lib/ui/home_shell.dart:942`) launches `agy` with `--dangerously-skip-permissions --sandbox`.
  3. In `AskBeforeWrite` (`runner.rs:521-577`), the daemon runs a planning pass, displays `command_or_diff: format!("{bin} {args}")` (just the top-level CLI command line, not the actual file diffs or shell commands), and upon approval spawns a **brand-new** `ApprovedFull` run with `--dangerously-skip-permissions` / `--permission-mode bypassPermissions` / `workspace-write`, which can perform arbitrary commands/edits not explicitly itemized in the approval prompt.
- **Impact:** Crafted prompts or model/session strings can alter CLI flags (including sandbox/working-dir flags in `codex`), and `AskBeforeWrite` grants broad execution privileges without per-command/per-diff inspection.
- **Remediation:**
  1. Always insert `--` before positional `prompt` arguments (`codex exec --json --sandbox <mode> -- <prompt>`), or pipe prompts over `stdin` (`--input-format stream-json` / `-` where supported).
  2. Validate `model` against a strict regex/allowlist (`[A-Za-z0-9._:() -]+`, rejecting leading `-`) and verify `conversation_id` belongs to the requested `workspace_id` and `adapter` in SQLite before passing to CLIs.
  3. Change mobile's default safety mode to `AskBeforeWrite` (or `ReadOnly`), and document/gate `ApprovedFull` clearly.

#### S-07 [High] Unauthenticated Replay of `HandshakeInit` Overwrites Active Relay Sessions
- **Location:** `crates/hippo-proto/src/crypto.rs:248-303`; `crates/hippo-daemon/src/transport.rs:279-297`
- **Mechanics:** `HandshakeInit` contains only client-generated `client_nonce` and `client_ephemeral_x25519_pk` with no server challenge or timestamp. Whenever `verify_and_accept_handshake` receives a previously captured `HandshakeInit` from a valid paired client (e.g., observed on `ws://` or stored by a malicious relay), signature verification succeeds (`transport.rs:391`). In relay mode, line 285 immediately executes `sessions.lock().await.insert(client_id, cipher)`, overwriting the victim client's active `SessionCipher` and resetting `send_seq`/`recv_seq` to `0`.
- **Impact:** Any passive observer of a single past `HandshakeInit` can repeatedly break an active relay session of that paired device at any time later.
- **Remediation:**
  1. Include a monotonic timestamp / short-lived anti-replay cache of `(client_id, client_nonce)` or require a 2-step host challenge before overwriting an active `SessionCipher` in `sessions`.
  2. Better yet, defer replacing `sessions[client_id]` until the new `SessionCipher` successfully decrypts a valid `EncryptedFrame` (`seq = 1`) from the client, keeping the old session intact until key confirmation succeeds.

#### S-08 [High] Localhost IDE Bridge Lacks Origin Check (CSWSH), Frame Size Limit & Auth Timeout
- **Location:** `crates/hippo-daemon/src/ide_bridge.rs:67-135`
- **Mechanics:** `serve_ide_bridge` binds `127.0.0.1:7750` (`/ide`) and upgrades any WebSocket request without inspecting the `Origin` header (making it reachable from malicious web pages via Cross-Site WebSocket Hijacking). Unlike `transport.rs` and `hippo-relay`, `ide_bridge.rs` does not call `.max_message_size(...)` (leaving Axum's 64 MiB default), enforces no authentication deadline, and never rate-limits failed `Auth` attempts. Additionally, authenticated connections push `tx` into `state.connections` on every `Auth` message and never remove `tx` on disconnect (`lines 110, 128-133`), leaking memory/channels.
- **Impact:** Local unprivileged processes or browser tabs can flood `127.0.0.1:7750` with 64 MiB frames, keep sockets open indefinitely without auth, or brute-force `local_token` locally without throttling.
- **Remediation:**
  1. Reject WebSocket upgrades with non-empty browser `Origin` headers (or non-extension origins).
  2. Enforce `ws.max_message_size(512 * 1024)`, require `Auth` within e.g. 3 seconds of connect, close on first failed auth + add exponential/rate-limit delay, and ignore duplicate `Auth` frames once `authed == true`.
  3. Assign a connection ID and remove closed senders from `state.connections` on disconnect.

#### S-09 [High] Secret File Permission TOCTOU (`0644` Window) & Unprotected `hippo.db`
- **Location:** `crates/hippo-daemon/src/config.rs:102-112, 227-235`; `crates/hippo-daemon/src/main.rs:162-163`; `crates/hippo-daemon/src/store.rs:20`
- **Mechanics:**
  1. `HippoPaths::resolve` calls `fs::create_dir_all(&root)` with default `umask` (typically `0o755`).
  2. `write_restricted` writes secrets (`config.toml` containing `ed25519_secret_b64`, `devices.json` containing `pending_pairing_secret`, `daemon.json` containing `local_token`) via `fs::write` (default `0o644`) **before** calling `fs::set_permissions(..., 0o600)`.
  3. `Commands::Init` (`main.rs:163`) calls `fs::write(paths.config_file(), raw)?` directly instead of `save_host_config`.
  4. `Store::open` creates `hippo.db` (plus `-wal`/`-shm` files) with default `0o644` permissions and never restricts permissions.
- **Impact:** On shared/multi-user Unix systems, local unprivileged users can read `hippo.db` (all prompts, tool calls, AI responses, code snippets) and exploit the creation window on secret files to capture `ed25519_secret_b64` or `local_token`.
- **Remediation:**
  1. Set `~/.hippo` directory mode to `0o700` on creation (`DirBuilderExt::mode(0o700)`).
  2. Write restricted files via `OpenOptionsExt::mode(0o600)` into a temp file created with `0o600` inside `~/.hippo` and atomically `rename` it into place; use `save_host_config` in `Commands::Init`.
  3. Restrict `hippo.db`, `hippo.db-wal`, and `hippo.db-shm` to `0o600` (or rely on the `0o700` parent directory).

#### S-10 [High] Unescaped Template / PowerShell Code Injection in Service Installers
- **Location:** `crates/hippo-daemon/src/service.rs:26-65, 87-142`
- **Mechanics:** `render_service_definition` formats `exe_path` and `state_dir` directly into a systemd unit (`ExecStart="{exe_path}" --state-dir "{state_dir}"`), a macOS `.plist` XML file without XML entity escaping, and a Windows PowerShell script (`-Argument '--state-dir "{state_dir}" daemon run'`) that is immediately executed via `powershell -NoProfile -ExecutionPolicy Bypass -File` (`line 127`).
- **Impact:** A `--state-dir` path (or binary path) containing single quotes (`'`), XML tags (`<`/`&`), or newline characters can break out of quoting in `install-hippo-task.ps1` (executing arbitrary PowerShell on `hippo service install`) or corrupt/inject directives in systemd/launchd files.
- **Remediation:**
  1. Escape PowerShell literals (`'` → `''`), XML entities (`&`, `<`, `>`, `"`, `'`), and systemd quoting (`\`, `"`), or pass arguments via `Command::arg` / Scheduled Task COM/CIM APIs rather than writing and executing an interpolated `.ps1` file.
  2. Canonicalize and validate `state_dir` against control characters/newlines before generating service files.

#### S-11 [High] Unverified Remote Binary Downloads (Including Root `.deb` `postinst`)
- **Location:** `install.sh:28-34`; `install.ps1:14-20`; `scripts/build-deb.sh:48`
- **Mechanics:**
  1. `install.sh` and `install.ps1` download release archives from GitHub without downloading or verifying `SHA256SUMS.txt` (even though `.github/workflows/release.yml:87` already produces `SHA256SUMS.txt`).
  2. `scripts/build-deb.sh` embeds a `DEBIAN/postinst` script that runs as `root` during `dpkg -i` and downloads `cloudflared` from `https://github.com/cloudflare/cloudflared/releases/latest/download/${CF_BIN}` directly into `/usr/local/bin/cloudflared` with **no checksum or signature verification**.
- **Impact:** Any compromise of upstream release assets, CDN/mirror integrity, or redirect chain results in silent execution of unverified binaries (including as `root` in `.deb` installation).
- **Remediation:**
  1. Update `install.sh` and `install.ps1` to fetch `SHA256SUMS.txt` (and ideally sign releases via Cosign / Sigstore / GitHub Attestations) and verify the archive digest before extracting.
  2. In `scripts/build-deb.sh`, pin a specific `cloudflared` release version and verify its known SHA-256 digest before installing, or let users install `cloudflared` from Cloudflare's signed APT repository instead of downloading inside `postinst`.

#### S-12 [Medium] Non-Constant-Time Secret Checks, Brute-Force Lockout & Pairing Oracle
- **Location:** `crates/hippo-daemon/src/transport.rs:139-145, 364-372`; `crates/hippo-daemon/src/ide_bridge.rs:108`
- **Mechanics:** `pairing_secret` and `local_token` are compared using `!=` / `==` (non-constant-time). More importantly, failed pairing attempts do not decrement an attempt counter or invalidate `pending_pairing_secret`, there is no per-IP/connection rate limit on `/ws`, and `DirectPacket::Rejected { reason }` echoes distinct strings (`"unknown device and no active pairing session"` vs `"invalid pairing secret"` vs `"device is revoked"`).
- **Impact:** Allows remote/LAN probing to detect precisely when a user runs `hippo pair` (pairing-window oracle) and permits unlimited high-rate guesses during the 5-minute TTL.
- **Remediation:** Use constant-time comparison (`subtle::ConstantTimeEq`), enforce a max failed pairing attempts threshold (e.g., 5 failures invalidates `pending_pairing_secret`), add per-IP handshake rate limiting, and return generic rejection reasons (`"handshake rejected"`) to untrusted peers.

#### S-13 [Medium] Missing AEAD Associated Data (AAD) & Async Encryption Out-of-Order Race
- **Location:** `crates/hippo-proto/src/crypto.rs:159-199`; `mobile/lib/protocol/hippo_crypto.dart:102-133`; `mobile/lib/services/hippo_client.dart:556-576, 666, 783-784`
- **Mechanics:**
  1. `ChaCha20Poly1305` encryption passes no AAD (`aead.encrypt(&nonce, plaintext)` without binding `host_id || client_id || direction || seq`).
  2. On mobile, `SessionCipher.encrypt` increments `_sendSeq += 1` *before* `await _aead.encrypt(...)`, while `HippoClient` calls `sendRpc` without `await` in `_decryptAndDispatch` (`loadConversations()` at line 666; `sendRpc({'type': 'get_quotas'})` and `loadConversations()` at lines 783–784). Two concurrent `sendRpc` futures can finish `_aead.encrypt` out of sequence order and push `seq N+1` onto the WebSocket sink before `seq N` — causing the daemon to reject frame `N` as `ReplayDetected` and terminate the session.
- **Impact:** Random connection drops under concurrent RPCs and weaker cryptographic context binding.
- **Remediation:** Serialize `SessionCipher.encrypt` and `ch.sink.add` inside a lightweight async lock/FIFO queue in `HippoClient` (or assign `seq`, encrypt, and enqueue synchronously under the lock). Add AAD containing `(version, host_id, client_id, direction, seq)` in both Rust and Dart.

#### S-14 [Medium] Default `0.0.0.0:7749` + `cloudflare_tunnel = true` Without Connection Caps / Handshake Timeout
- **Location:** `crates/hippo-daemon/src/config.rs:37, 152, 159`; `crates/hippo-daemon/src/transport.rs:74-179`; `crates/hippo-daemon/src/main.rs:504-561`
- **Mechanics:** By default, `hippo init` binds `0.0.0.0:7749` (all interfaces, plaintext HTTP/WS) AND starts a public `trycloudflare.com` quick tunnel forwarding internet traffic straight to `127.0.0.1:7749`. Every unauthenticated client opening `/ws` immediately spawns 2 Tokio tasks (`writer`, `forwarder`), subscribes to `runner` and `quota` broadcast channels, and stays open indefinitely without a handshake timeout or max-connection cap.
- **Impact:** Anyone on the local network or hitting the public `trycloudflare.com` hostname can exhaust memory/file descriptors via idle WebSocket connections or trigger `healthz` fingerprinting.
- **Remediation:** Enforce a global max concurrent WebSocket cap (e.g., 32) and per-IP connection limit, require `HandshakeInit` within 5 seconds of WS upgrade, subscribe to `runner`/`quota` broadcasts **only after** authentication succeeds, and consider binding `127.0.0.1:7749` when only Cloudflare Tunnel / Relay is desired.

#### S-15 [Medium] Cross-Workspace Conversation IDOR & Missing Scoping on Job/Conv RPCs
- **Location:** `crates/hippo-daemon/src/transport.rs:516-615`; `crates/hippo-daemon/src/runner.rs:362-398`; `crates/hippo-daemon/src/store.rs:167-285`
- **Mechanics:** `RunPrompt` takes both `workspace_id` and `conversation_id`, then calls `store.get_conversation_external_id(&hippo_conv_id)` without checking whether `conversations.workspace_id == workspace_id` or `conversations.adapter == adapter`. Similarly, `LoadConversation`, `RenameConversation`, `DeleteConversation`, `ResumeJob`, `CancelJob`, and `ApprovalDecision` accept bare IDs without workspace/client scoping.
- **Impact:** Passing a `conversation_id` belonging to Workspace A inside a `RunPrompt` targeting Workspace B injects Workspace A's `external_session_id` into Workspace B's CLI execution; a client can also inspect/delete conversations across workspaces without referencing a workspace.
- **Remediation:** Verify `conversations.workspace_id == workspace_id` (and matching `adapter`) in `spawn_prompt` / `store.get_conversation_external_id`; reject mismatches with `ErrorCode::InvalidRequest` or `PathForbidden`.

#### S-16 [Medium] Unbounded Pre-Check File Read (`OOM` DoS) & `list_tree` Symlink Following
- **Location:** `crates/hippo-daemon/src/workspace.rs:105-150` (`list_tree`, `read_file_checked`)
- **Mechanics:** `read_file_checked` calls `fs::read(&target)` (reading the entire file into memory and hashing all bytes) *before* checking `bytes.len() > MAX_READ_BYTES` (512 KB). It also truncates blindly at byte index `524_288`, which can split a multi-byte UTF-8 sequence and fail `String::from_utf8` on valid large UTF-8 text files. Meanwhile, `list_tree` uses `item.metadata()`, which follows symlinks inside the repo and exposes existence/size of targets outside the workspace.
- **Impact:** Requesting `ReadFile` on a large file (e.g., multi-GB build artifact/dataset inside the repo) can OOM `hippo-daemon`; `list_tree` leaks external symlink target metadata.
- **Remediation:** Check `symlink_metadata` first, reject special files/symlinks pointing outside the jail, read at most `MAX_READ_BYTES + 1` bytes using `File::take`, compute SHA-256 while streaming (or cap editable file reads cleanly at e.g. 2–5 MB), and trim truncation back to a valid UTF-8 character boundary. Use `item.symlink_metadata()` in `list_tree` and skip/mark external symlinks.

#### S-17 [Medium] Android Global `usesCleartextTraffic="true"` & Debug Key Signing in Release
- **Location:** `mobile/android/app/src/main/AndroidManifest.xml:10`; `mobile/android/app/build.gradle.kts:39`
- **Mechanics:** `AndroidManifest.xml` enables `android:usesCleartextTraffic="true"` globally for all hosts and does not explicitly set `android:allowBackup="false"`. `build.gradle.kts` signs `release` builds with `signingConfigs.getByName("debug")`.
- **Impact:** Permits accidental plaintext `ws://`/`http://` connections to public domains (instead of restricting cleartext to RFC1918/Tailscale IPs via `network_security_config.xml`), and debug-signed release APKs are unsafe for distribution and fail Play Store / integrity checks.
- **Remediation:** Replace global `usesCleartextTraffic="true"` with a `network_security_config.xml` restricting cleartext strictly to private LAN/CGNAT ranges (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`) or require TLS (`wss://`) everywhere; configure a real release keystore via environment/properties in `build.gradle.kts`; set `android:allowBackup="false"`.

#### S-18 [Medium] Relay Frame Error Disconnects Mobile Client & Persistent Re-Send of `pairing_secret`
- **Location:** `mobile/lib/services/hippo_client.dart:234, 301, 390, 506, 525-533`; `mobile/lib/protocol/hippo_crypto.dart:34-51`
- **Mechanics:**
  1. In `_onRawMessage`, any exception thrown inside `_decryptAndDispatch` (e.g., `DecryptFailed` or `FormatException` from a spoofed relay packet) enters the outer `catch` block (`lines 527-533`), setting `status = ConnectionStatus.offline` and surfacing a failure notification.
  2. `HippoClient` saves `pairingSecret` inside `hippo_paired_host` and keeps sending `pairingSecret: host.pairingSecret` inside every subsequent `HandshakeInit` reconnect (`line 390`).
  3. `PairingBundle.fromUri` does not validate `version`, `expiresAtUnix`, `hostEd25519Pk` length (32 bytes), or allowed WebSocket URL schemes (`ws://` / `wss://`).
- **Impact:** One malformed relay frame forces mobile offline; old pairing secrets unnecessarily stay in secure storage and on the wire; malformed/expired QR payloads fail late instead of at scan time.
- **Remediation:** Isolate per-frame decryption errors in relay mode (ignore/log forged frames without tearing down a valid session unless consecutive authenticated failures occur); clear `pairingSecret` after first successful handshake; validate `version == 1`, non-expired `expiresAtUnix`, valid UUIDs, 32-byte Ed25519 key, and `ws`/`wss` URL schemes inside `PairingBundle.fromUri`.

#### S-19 [Medium] `hippo-relay` Missing TLS, Rate Limiting, Connection Caps, and Idle Timeouts
- **Location:** `crates/hippo-relay/src/main.rs:50-88`
- **Mechanics:** Contrary to `docs/DESIGN.md:116` and `docs/IMPLEMENTATION_PLAN.md:60`, `hippo-relay` enforces zero connection limits, zero per-IP or per-socket message rate limiting, zero idle read/write timeouts, and serves plain HTTP/WS (`axum::serve`) assuming an external reverse proxy.
- **Impact:** Vulnerable to connection exhaustion, slowloris/stalled writer tasks, and 4 MiB JSON frame amplification spam.
- **Remediation:** Add `tower::limit::ConcurrencyLimitLayer` / `governor` rate limiting, enforce WS ping/pong idle timeouts, bound `hosts`/`clients` map sizes, and close slow sockets when `try_send` fills repeatedly.

#### S-20 [Low] Prompt Injection Surface via `IdeContext` & Weak `SIGTERM`-Only Process Kill
- **Location:** `crates/hippo-daemon/src/runner.rs:1292-1306, 1316-1331`
- **Mechanics:** `build_prompt_with_context` prepends raw `editor`, `active_file`, and `diagnostics_summary` into the user prompt without length limits or framing boundaries. Separately, `kill_process_tree` on Unix sends `kill -TERM -<pid>` via an external `kill` process without escalating to `SIGKILL` after a short grace period.
- **Impact:** Malicious diagnostics/filenames in an untrusted project could steer prompt instructions; stubborn subprocess trees ignoring `SIGTERM` can survive cancellation.
- **Remediation:** Truncate/sanitize `IdeContext` fields and wrap them in clear untrusted-context XML/fence tags; use `libc::kill(-(pid as i32), libc::SIGTERM)` followed by `SIGKILL` after ~2s if the process group is still alive.

#### S-21 [Low] Stale `daemon.json` Lockfile Retained After Shutdown
- **Location:** `crates/hippo-daemon/src/main.rs:412-451`
- **Mechanics:** `daemon.json` (containing `pid`, ports, `local_token`, and `public_ws_url`) is never deleted when `hippo daemon run` exits cleanly or via `SIGTERM`.
- **Impact:** `hippo pair` or `hippo doctor` can report a stale `trycloudflare.com` URL from a previous run, and `hippo-ext` wastes reconnect attempts against dead ports/tokens.
- **Remediation:** Clean up `daemon.json` via a RAII drop guard + `tokio::signal::ctrl_c()` / `SIGTERM` graceful shutdown handler.

#### S-22 [Low] Non-Reproducible Relay Container Build
- **Location:** `crates/hippo-relay/Dockerfile:1-12`
- **Mechanics:** Copies `Cargo.toml` and `crates/` without `Cargo.lock`, uses unpinned `rust:1.83-slim` and `debian:bookworm-slim` tags, and builds without `--locked`.
- **Impact:** Builds resolve floating latest compatible crate versions instead of tested `Cargo.lock` hashes.
- **Remediation:** `COPY Cargo.lock ./`, pass `--locked` to `cargo build --release --locked -p hippo-relay`, and pin base image digests (`@sha256:...`).

---

## Part 2: Optimization & Performance Issues

### Summary Matrix

| ID | Impact | Component | Issue |
| :--- | :--- | :--- | :--- |
| **O-01** | Critical | `hippo-daemon` (`transport.rs`, `quota.rs`, `runner.rs`) | Dead `installed_map()` Subprocess Spawns in `GetQuotas`/`SetQuotaBudget` + Sync Blocking on Tokio |
| **O-02** | Critical | `mobile` (`home_shell.dart`, `hippo_client.dart`) | $O(N^2)$ Full-Markdown Re-Parse & Full-Tree Rebuild on Every Token + Dead `jobOutput` |
| **O-03** | High | `hippo-daemon` (`store.rs`) | Per-Chunk `SELECT MAX(seq)` + WAL `fsync` + Missing SQLite Indexes + N+1 `load_conversation` |
| **O-04** | High | `hippo-daemon` (`quota.rs`) | Uncached Full-File JSONL Parsing of `~/.claude`/`~/.codex` on Every `GetQuotas` |
| **O-05** | High | `hippo-proto`, `hippo-daemon`, `hippo-relay` | Double JSON Encoding + Base64 Bloat + Redundant Relay Parse/Re-Serialize |
| **O-06** | High | `hippo-daemon` (`transport.rs`) | Inline RPC Execution & Mutex Held Across `.await` in WebSocket Read Loops |
| **O-07** | Medium | `hippo-daemon` (`transport.rs`, `config.rs`, `ide_bridge.rs`) | Repeated Disk Config/Workspace Parses, Sync `canonicalize()`, & Leaked Connections/Sessions |
| **O-08** | Medium | `mobile` (`hippo_client.dart`, `MainActivity.kt`) | UI-Thread Crypto/JSON Copies, Sequential Connect RPCs, & Redundant Bitmap Rendering |
| **O-09** | Medium | `mobile` (`home_shell.dart`) | Always-Active 1s `Timer` in Hidden `_QuotaTab` + Uncached `RegExp` Allocations |
| **O-10** | Medium | `extension` (`extension.ts`) | Re-Scanning `extensions.all` & `vscode.lm.selectChatModels` Every 250 ms While Typing |
| **O-11** | Medium | `Cargo.toml`, `hippo-daemon` (`main.rs`) | Missing Release LTO/Strip, Heavy `qrcode` (`image`) Feature, & Duplicate `tailscale` Probes |

---

### Detailed Optimization Findings

#### O-01 [Critical] Dead `installed_map()` Subprocess Spawns in `GetQuotas` / `SetQuotaBudget` & Blocking I/O on Tokio Threads
- **Location:** `crates/hippo-daemon/src/transport.rs:414-418, 628-667`; `crates/hippo-daemon/src/runner.rs:288-339`; `crates/hippo-daemon/src/quota.rs:200-204`
- **Problem:**
  1. Both `ClientMessage::GetQuotas` (`line 633`) and `ClientMessage::SetQuotaBudget` (`line 663`) call `state.runner.installed_map()`, which synchronously spawns **3 OS processes sequentially** (`agy --help`, `claude --version`, `codex --version`) using `std::process::Command::status()` on the Tokio async runtime thread — and then passes `&installed` to `state.quota.snapshot(&cfg, &installed)`, where `_installed_clis` is **completely unused**!
  2. `ClientMessage::ListAdapters` (`line 417`) likewise runs `installed_map()` synchronously and sequentially on every connection/refresh without caching.
  3. `GetDiff` (`workspace.rs:196`) runs `std::process::Command::new("git")` synchronously on the Tokio thread.
- **Cost:** Electron/Node-based CLIs (`agy`, `claude`) frequently take **150–600 ms+ per invocation**; spawning 3 sequentially blocks the connection's Tokio task for **~400–1,800 ms** on every `GetQuotas` (which fires on connect, after every completed prompt, and on every pull-to-refresh!).
- **Optimization:**
  - Remove `installed_map()` from `GetQuotas` and `SetQuotaBudget` immediately.
  - Cache `installed_map()` in `JobRunner` with a TTL (e.g., 60s) or background refresh, and probe the 3 binaries **concurrently** using `tokio::process::Command` with a short timeout (e.g., 2s).
  - Run `git_diff` via `tokio::process::Command` (with bounded output size).

#### O-02 [Critical] $O(N^2)$ Streaming Markdown Re-Parse, Root `ListenableBuilder`, & Dead `jobOutput` Buffer in Flutter
- **Location:** `mobile/lib/ui/home_shell.dart:142, 228, 1680, 1932-2323`; `mobile/lib/services/hippo_client.dart:103, 725, 740-745, 772, 788`
- **Problem:**
  1. `HomeShell` wraps the entire `Scaffold` (including an `IndexedStack` holding all 4 tabs simultaneously) in a single `ListenableBuilder(listenable: c)`.
  2. Every `job_event_envelope` (`OutputChunk`) calls `notifyListeners()`, triggering a rebuild of all 4 tabs, converting `turn.output.toString()` to a full copy, and passing the entire accumulated text to `_MarkdownMessageBody`.
  3. `_MarkdownMessageBody.build` disposes all `TapGestureRecognizer`s, calls `_parseBlocks(widget.text)` from line 0 (compiling `RegExp`s on every line), and runs `_parseInline` over every block again. For an $N$-chunk stream, total work scales as **$O(N^2)$**.
  4. `HippoClient.jobOutput` (`StringBuffer`) is cleared and written to on every chunk/tool/error (`lines 740, 745, 772, 788`) even though **zero UI widgets or methods read `jobOutput`**.
- **Optimization:**
  - Delete `jobOutput` completely.
  - Split `HippoClient` notifications or use `Selector` / dedicated `ValueNotifier`s (`quotasNotifier`, `activeTurnNotifier`, `connectionNotifier`) so streaming chunks only rebuild the active turn widget, not all 4 tabs.
  - Throttle UI stream notifications to frame cadence (~50–80 ms batching) and parse Markdown incrementally by block (completed paragraphs/code blocks are memoized as immutable widgets while only the trailing active block re-parses as tokens arrive).

#### O-03 [High] Per-Chunk `SELECT MAX(seq)` + WAL `fsync` + Missing Indexes + N+1 `load_conversation`
- **Location:** `crates/hippo-daemon/src/store.rs:21-76, 131-234, 321-340, 392-427`
- **Problem:**
  1. `append_event` runs on every streamed token/line, acquires `Mutex<Connection>`, executes `SELECT COALESCE(MAX(seq), 0) + 1 FROM job_events WHERE job_id = ?1`, prepares an uncached SQL statement, and commits a separate WAL transaction with SQLite's default `PRAGMA synchronous = FULL` (triggering disk `fsync` per chunk!).
  2. Secondary indexes are missing on: `conversations(workspace_id, updated_at DESC)`, `jobs(conversation_id, created_at ASC)`, and `quota_usage(provider, recorded_at)`. As a result, `list_conversations` performs 30 correlated subquery scans on `jobs`, and `window_usage_since` / `model_usage_since` full-scan `quota_usage`.
  3. `load_conversation` executes 1 query for `jobs` plus `N` separate queries on `job_events` (`N+1` pattern), deserializing every individual `OutputChunk` JSON string in Rust.
- **Optimization:**
  - Add composite indexes in `Store::open` (`idx_conversations_ws_updated`, `idx_jobs_conv_created`, `idx_quota_provider_time`), set `PRAGMA synchronous = NORMAL`, `PRAGMA cache_size = -8000`, `PRAGMA temp_store = MEMORY`, and `PRAGMA busy_timeout = 3000`.
  - Track `next_seq` in an in-memory `HashMap<Uuid, u64>` / `AtomicU64` per active job (removing `SELECT MAX(seq)` completely), use `conn.prepare_cached(...)`, and coalesce rapid `OutputChunk` writes in a 25–50 ms batch transaction.
  - Replace the `N+1` loop in `load_conversation` with a single `LEFT JOIN` query (or store concatenated turn output on job completion) and offload `Store` calls from Tokio worker threads via `spawn_blocking` or a dedicated DB worker channel.

#### O-04 [High] Uncached Full-File JSONL Parsing of `~/.claude` & `~/.codex` on Every `GetQuotas`
- **Location:** `crates/hippo-daemon/src/quota.rs:467-629` (`read_codex_sessions`, `read_claude_sessions`, `collect_files_with_ext`)
- **Problem:** Every `GetQuotas` call recursively traverses all subdirectories under `~/.claude/projects` and `~/.codex/sessions`. For Codex, it collects and sorts *every* historical `.jsonl` file before taking the newest 5; for Claude, it loads every `.jsonl` file modified after `since` entirely into a `String` (`fs::read_to_string`) and allocates a full `serde_json::Value` DOM for every single line in the file (Claude session logs frequently grow to tens of megabytes).
- **Optimization:**
  - Cache per-file parsed stats keyed by `(PathBuf, modified_time, file_len)` — and for actively growing files, store the last byte offset so only newly appended bytes are scanned via a streaming `BufReader` instead of `fs::read_to_string`.
  - For Codex (`~/.codex/sessions/YYYY/MM/DD`), prune directory traversal to dates `>= since.date_naive()` and read from the tail/last lines first for `rate_limits/primary` instead of reading the whole file into a `String`.
  - Use targeted `serde::Deserialize` structs (borrowing strings or skipping unused message bodies) instead of full `serde_json::Value` trees.

#### O-05 [High] Double JSON Encoding + Base64 Bloat + Redundant Relay Parse/Re-Serialize
- **Location:** `crates/hippo-proto/src/crypto.rs:138-141, 173-176`; `crates/hippo-daemon/src/transport.rs:242-260, 323-337`; `crates/hippo-relay/src/main.rs:90-149`
- **Problem:** Every encrypted message over the relay is serialized **twice** (`HostMessage` → `EncryptedFrame` JSON string → escaped inside `RelayEnvelope::Route.payload_json` JSON string) with 33% Base64 expansion, and then `hippo-relay` parses the entire `RelayEnvelope` JSON and **re-serializes the exact same `RelayEnvelope::Route` via `serde_json::to_string`** (`main.rs:110`) instead of forwarding the original text/bytes. Furthermore, `handle_relay_connection` ignores `RelayEnvelope::PeerOffline`, so disconnected client ciphers accumulate in `sessions` forever and every `JobEvent` continues encrypting and attempting `try_send` for dead clients.
- **Optimization:**
  - In `hippo-relay`, forward the incoming `text` directly (or parse a thin header / `&serde_json::value::RawValue` for `payload_json`) without re-serializing the envelope, and remove dead `sessions` on `PeerOffline` in `hippo-daemon`.
  - Longer-term protocol v2: send `EncryptedFrame` and `RelayEnvelope` as WebSocket `Message::Binary` with a fixed header (`[kind][host_id:16][client_id:16][seq:8][ciphertext...]`), eliminating Base64, JSON escaping, and outer JSON parsing completely (~30–40% wire reduction + ~2–4× higher relay throughput).

#### O-06 [High] Inline RPC Execution & Mutex Held Across `.await` in WebSocket Read Loops
- **Location:** `crates/hippo-daemon/src/transport.rs:159-171, 320-337`
- **Problem:** Both `handle_direct_socket` and `handle_relay_connection` execute `handle_rpc(&state, req).await` inline inside the `ws_rx.next().await` loop, blocking reads of subsequent messages (`CancelJob`, `ApprovalDecision`, `Ping`) until slow RPCs complete. They also hold `cipher_shared.lock().await` / `sessions.lock().await` across `out_tx.send(...).await` (`lines 166, 332`), which stalls the live event `forwarder` task whenever the outbound queue experiences backpressure.
- **Optimization:** Spawn/dispatch non-mutating or slow RPCs concurrently (ordering outbound encryption + `out_tx.send` via a dedicated per-session writer or dropping the cipher lock immediately after `encrypt` before `out_tx.send(...).await` — or serializing encrypt+enqueue on a bounded channel without holding a shared lock across network I/O).

#### O-07 [Medium] Repeated Config/Workspace Disk Reads, Sync `canonicalize()`, & Leaked Connections/Sessions
- **Location:** `crates/hippo-daemon/src/transport.rs:400, 629, 643, 671-677`; `crates/hippo-daemon/src/ide_bridge.rs:32-36, 59-62, 110, 128-141`
- **Problem:**
  - `find_workspace` reads and TOML-parses `workspaces.toml` on every `GetTree`, `ReadFile`, `WriteFile`, `GetDiff`, `RunPrompt`, and `ListConversations`. `GetQuotas`/`SetQuotaBudget` reads and TOML-parses `config.toml` every time.
  - `ide_bridge.rs` executes `std::fs::canonicalize` on every `context_for_root` call (`ListWorkspaces` calls it $N$ times per workspace!) and never removes disconnected extension senders from `state.connections`, causing `notify_file_updated` to iterate dead channels forever.
- **Optimization:** Keep `HostConfig`, `WorkspacesConfig`, and `DevicesRegistry` in `Arc<RwLock<...>>` inside `DaemonState` (refreshing on file `mtime` change or write); canonicalize workspace roots once on registration/startup; prune dead senders in `ide_bridge.rs` on disconnect (or via `tx.is_closed()`).

#### O-08 [Medium] Mobile UI-Thread Crypto/JSON Copies, Sequential Connect RPCs & Redundant Bitmap Rendering
- **Location:** `mobile/lib/protocol/hippo_crypto.dart:123-130`; `mobile/lib/services/hippo_client.dart:541-553, 588-589, 605-617`; `mobile/android/app/src/main/kotlin/dev/hippo/hippo_app/MainActivity.kt:80-125`
- **Problem:**
  - `SessionCipher.decrypt` allocates two full buffer copies via `raw.sublist(...)` instead of zero-copy `Uint8List.sublistView(...)`, and runs decryption + `utf8.decode` + `jsonDecode` for 512 KB files/diffs directly on the UI isolate.
  - `_onSessionReady` sequentially `await`s `list_workspaces`, `list_adapters`, and `get_quotas` instead of dispatching them in parallel (`Future.wait`).
  - `quotas_snapshot` sequentially `await`s OS notification scheduling in a loop and invokes `showFiveHourOdometer`, which allocates and paints two full-DPI `ARGB_8888` Bitmaps on Android (`960×156` and `1080×432` at `3x` density) even when displayed values haven't changed.
- **Optimization:** Use `Uint8List.sublistView` in `hippo_crypto.dart`; offload AEAD/JSON decoding of payloads above ~16 KB to a background isolate (`Isolate.run`); parallelize initial RPCs; deduplicate `showFiveHourOdometer` calls by comparing a rendered state signature (`title + items`) before triggering Android `Canvas` allocations.

#### O-09 [Medium] Always-Active 1s `Timer` in Hidden `_QuotaTab` & Uncached `RegExp` Allocations
- **Location:** `mobile/lib/ui/home_shell.dart:228, 459-461, 665-669, 2168, 2188`
- **Problem:** Because `_QuotaTab` stays mounted inside `IndexedStack`, `Timer.periodic(Duration(seconds: 1), (_) => setState(() {}))` forces a full rebuild of the quota card tree every second continuously, even while the user is reading code or chatting on other tabs, or when no countdown is active. In addition, `RegExp(...)` objects in `_visibleSourceNote` and `_parseBlocks` are re-compiled on every call/line.
- **Optimization:** Move the 1s countdown ticker into a tiny leaf `_CountdownText` widget (or pause it when tab != 0 / `WidgetsBindingObserver` paused / no `resetAt` present) and hoist all `RegExp`s to `static final`.

#### O-10 [Medium] IDE Extension Rescanning `extensions.all` & `vscode.lm.selectChatModels` Every 250 ms
- **Location:** `extension/src/extension.ts:34-39, 81-89, 131-214`
- **Problem:** Every keystroke schedules `pushContextNow` after 250 ms, which iterates `vscode.extensions.all`, calls async `vscode.lm.selectChatModels({})`, loops all `textDocuments` and `getDiagnostics()` separately for every workspace folder, and re-sends identical JSON payloads even when nothing changed. Also uses synchronous `fs.readFileSync(lockPath)` and polls only via exponential backoff up to 15s on daemon restart.
- **Optimization:** Cache `aiTools` and refresh only inside `extensions.onDidChange` / `lm.onDidChangeChatModels` events; collect dirty files & diagnostics in a single pass grouped by workspace; skip `ws.send` when the serialized context matches the last sent payload per root; watch `~/.hippo/daemon.json` via `fs.watch` for instant reconnect when `hippo-daemon` restarts.

#### O-11 [Medium] Missing Release LTO/Strip, Heavy `qrcode` (`image`) Feature, & Duplicate `tailscale` Probes
- **Location:** `Cargo.toml:1-38`; `crates/hippo-daemon/src/main.rs:277, 563-587`
- **Problem:**
  1. Root `Cargo.toml` has no `[profile.release]` tuning (`lto`, `codegen-units`, `strip`).
  2. `qrcode = "0.14"` uses default features, pulling `image` and `moxcms` into `hippo-daemon` solely to render Unicode terminal blocks (`Dense1x2`), inflating `target/release/hippo` to **11 MB** and lengthening compile times.
  3. Both `hippo-daemon` and `hippo-relay` inherit `tokio = { features = ["full"] }`.
  4. `hippo pair` spawns `tailscale ip -4` twice (`detect_reachable_ipv4s()` and `has_tailscale_ipv4()`).
- **Optimization:** Add `[profile.release]` (`lto = "thin"`, `codegen-units = 1`, `strip = "symbols"`), set `qrcode = { version = "0.14", default-features = false }`, scope `tokio` features to only what each crate uses, and reuse the result of `detect_reachable_ipv4s()` instead of calling `tailscale ip -4` a second time.

---

## Prioritized Remediation Roadmap

1. **Immediate (Security Critical / High):**
   - Add signature-authenticated `RegisterHost` + connection IDs in `hippo-relay`, assert `init.client_id == outer_client_id` and stop deleting `SessionCipher` on invalid frames or replayed `HandshakeInit`s in `hippo-daemon`.
   - Fix dangling-symlink arbitrary file write in `workspace.rs` (`symlink_metadata` + `O_NOFOLLOW`) and fail-closed `LocalBiometricGuard` in `device_services.dart`.
   - Move `pairing_secret` into key-derived/encrypted verification (never plaintext in `HandshakeInit`), add `--` before CLI prompts in `runner.rs`, enforce Origin/size/auth-timeout limits in `ide_bridge.rs`, and lock down `~/.hippo` (`0700`) and file creation (`0600`).
2. **High-ROI Performance Quick Wins (1–2 Days):**
   - Remove dead `installed_map()` calls in `GetQuotas`/`SetQuotaBudget` + cache/parallelize `installed_map()` (`~40–200×` speedup on quota endpoints).
   - Add SQLite indexes + `PRAGMA synchronous = NORMAL` + in-memory `seq` + `prepare_cached` + chunk batching (`~10–50×` event write throughput).
   - Cache Codex/Claude JSONL parsing by `(mtime, size)` / tail offset and prune old date folders.
   - Delete dead `jobOutput`, narrow Flutter `ListenableBuilder` scopes, throttle/memoize `_MarkdownMessageBody`, and isolate the 1s `_QuotaTab` timer (`~10–50×` less UI work while streaming).
3. **Protocol & Architecture Polish:**
   - Binary WebSocket framing (`Message::Binary`) + zero-re-serialize pass-through in `hippo-relay` + relay rate/connection limits + `Cargo.toml` release profile & feature trimming.
