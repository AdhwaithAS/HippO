<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/hippo-logo-dark.png" />
    <img src="docs/assets/hippo-logo.png" alt="HippO logo" width="120" />
  </picture>
</p>

<h1 align="center">HippO</h1>

<p align="center"><strong>Your workstation's AI coding agents, in your pocket.</strong><br>A self-hosted, encrypted pocket agent for Linux, macOS, and Windows.</p>

<p align="center">
  <a href="https://github.com/adhwaithAS/hippo/releases/latest"><strong>Download</strong></a> ·
  <a href="docs/assets/hippo-v1.1-launch.webm">Product Video</a> ·
  <a href="#install">Install</a> ·
  <a href="#pair-your-phone">Pair your phone</a> ·
  <a href="docs/DESIGN.md">Architecture</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

<p align="center">
  <a href="Cargo.toml"><img src="https://img.shields.io/badge/Daemon-Rust-orange.svg" alt="Built with Rust" /></a>
  <a href="mobile/pubspec.yaml"><img src="https://img.shields.io/badge/Mobile-Flutter-02569B.svg" alt="Flutter Mobile App" /></a>
  <a href=".github/workflows/ci.yml"><img src="https://github.com/adhwaithAS/hippo/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-blue.svg" alt="GPL-3.0 license" /></a>
</p>

<p align="center">
  <a href="https://www.producthunt.com/products/hippo-3?embed=true&amp;utm_source=badge-featured&amp;utm_medium=badge&amp;utm_campaign=badge-hippo-5" target="_blank" rel="noopener noreferrer"><img alt="HippO - Your workstation's AI coding agents, in your pocket | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/featured.svg?post_id=1346975&amp;theme=light&amp;t=1797081810927"></a>
</p>

HippO is a self-hosted, end-to-end encrypted pocket agent powered by a local
Rust daemon and Flutter mobile app. Prompt **Antigravity (`agy`)**, **Claude
Code (`claude`)**, **OpenAI Codex (`codex`)**, and **OpenCode (`opencode`)**
from anywhere — while your code stays strictly on your own machine behind a
workspace jail.

<p align="center">
  <a href="docs/assets/hippo-v1.1-launch.webm">
    <img src="docs/assets/hippo-v1.1-preview.webp" alt="HippO v1.1.0 product walkthrough video" width="760" />
  </a>
</p>

<table>
  <thead>
    <tr>
      <th align="center">Quotas</th>
      <th align="center">Prompt &amp; History</th>
      <th align="center">File Browser</th>
      <th align="center">Git Diff &amp; Commits</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td align="center">
        <picture>
          <source media="(prefers-color-scheme: light)" srcset="docs/assets/quotas-light.png" />
          <img src="docs/assets/quotas-dark.png" alt="Hippo mobile Quotas screen" width="210" />
        </picture>
      </td>
      <td align="center">
        <picture>
          <source media="(prefers-color-scheme: light)" srcset="docs/assets/prompt-light.png" />
          <img src="docs/assets/prompt-dark.png" alt="Hippo mobile Prompt screen" width="210" />
        </picture>
      </td>
      <td align="center">
        <picture>
          <source media="(prefers-color-scheme: light)" srcset="docs/assets/code-light.png" />
          <img src="docs/assets/code-dark.png" alt="Hippo mobile Code file browser" width="210" />
        </picture>
      </td>
      <td align="center">
        <picture>
          <source media="(prefers-color-scheme: light)" srcset="docs/assets/diff-light.png" />
          <img src="docs/assets/diff-dark.png" alt="Hippo mobile Git Diff view" width="210" />
        </picture>
      </td>
    </tr>
  </tbody>
</table>

<details>
<summary><strong>View Light &amp; Dark themes side by side</strong></summary>

|                                  Quotas                                   |                           Prompt &amp; History                            |                             File Browser                              |                        Git Diff &amp; Commits                         |
| :-----------------------------------------------------------------------: | :-----------------------------------------------------------------------: | :-------------------------------------------------------------------: | :-------------------------------------------------------------------: |
| <img src="docs/assets/quotas-light.png" alt="Quotas Light" width="190" /> | <img src="docs/assets/prompt-light.png" alt="Prompt Light" width="190" /> | <img src="docs/assets/code-light.png" alt="Code Light" width="190" /> | <img src="docs/assets/diff-light.png" alt="Diff Light" width="190" /> |
|  <img src="docs/assets/quotas-dark.png" alt="Quotas Dark" width="190" />  |  <img src="docs/assets/prompt-dark.png" alt="Prompt Dark" width="190" />  |  <img src="docs/assets/code-dark.png" alt="Code Dark" width="190" />  |  <img src="docs/assets/diff-dark.png" alt="Diff Dark" width="190" />  |

</details>

[Features](#your-agents-in-your-pocket) · [Install](#install) · [Pair your phone](#pair-your-phone) · [Guides](#guides-and-help)

## Your agents, in your pocket

| Feature                    | What you can do                                                                                                                                                                                                                                          |
| -------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **AI CLI runners**         | Stream **Antigravity (`agy`)**, **Claude Code**, **OpenAI Codex**, and **OpenCode** with persistent multi-turn history, prompt queuing, image &amp; file attachments, auto-resume on quota reset, and reconnect replay.                                  |
| **Live quotas**            | Track 5-hour and weekly buckets, all-time per-project OpenCode usage, local token/request logs, 429 rate-limit detection, custom budgets, and reset alerts.                                                                                              |
| **Safety &amp; approvals** | Run in **Read-Only**, **Ask Before Write**, or **YOLO** (default) mode, with stacked approval popups and optional biometric confirmation before edits land.                                                                                              |
| **E2EE browser preview**   | Tunnel workstation dev servers (`localhost:<port>`) over E2EE with port discovery, desktop/mobile viewport toggle, floating DOM inspector, live console/JS REPL, and screenshot-to-chat feedback.                                                        |
| **Code &amp; git diffs**   | Browse allowlisted repos (with your last opened workspace remembered), inspect syntax-highlighted code, media (image/video), and rendered `.md` files up to a configurable 16–128 MB limit, review git diffs/history, and download or edit files safely. |
| **Off-LAN access**         | Connect directly over LAN, Tailscale, or built-in Cloudflare quick tunnels (`wss://`), or route through a self-hosted `hippo-relay`.                                                                                                                     |
| **Themes**                 | Switch between **White (Light)**, **Dark**, and **Auto**, with four accent presets (**Slate Teal**, **Monochrome**, **Cobalt**, **Amber**).                                                                                                              |
| **End-to-end encrypted**   | `Ed25519` device identities, ephemeral `X25519` + `HKDF-SHA256` handshake, and `ChaCha20-Poly1305` frames with monotonic nonces.                                                                                                                         |

## What's new in v2.1.1

- **Auto-resume on quota reset**: Toggle **Auto-resume on quota reset** in Settings to automatically continue rate-limited tasks and dispatch queued prompts once quota restores, with a live countdown banner and **Cancel** action in the Prompt tab.
- **Configurable file read limit (16 MB default)**: Raised the default text and binary file read limit from 512 KB to 16 MB (and WebSocket frames to 192 MB), with 1–128 MB presets and custom input in Settings.
- **Persistent workspace &amp; YOLO default**: Remembers your last opened workspace across restarts and new workspace registrations, orders the scrollable workspace picker by recent activity, truncates long navbar workspace names cleanly, and defaults new sessions to **YOLO** mode.
- **Connectivity &amp; tunnel stability**: Fixed `rustls` crypto provider panics in Cloudflare tunnel probing/relay loops, added 30s WebSocket keepalive pings, increased handshake timeout to 10s, and fixed reconnect/teardown races.

## What's new in v2.1.0

- **Media viewer, file downloads &amp; queue controls**: Inspect images and videos inline in the Code tab, download workspace files from file/viewer menus, and collapse the prompt queue while keeping the next queued item visible.
- **Windows &amp; session history upgrades**: Silent Windows background service &amp; CLI shim discovery, Claude Code previous session history import, Windows Claude quota BOM fix, and Android screen-off wake/Wi-Fi lock stability.

## What's new in v2.0.0

- **E2EE Localhost Browser &amp; Visual Feedback**: Tunnel workstation dev ports (`localhost:<port>`) over ChaCha20-Poly1305 with automatic port discovery, desktop/mobile viewport switching, a floating DOM element inspector, live Console &amp; JS REPL sheet, collapsible toolbars, click-to-capture screenshots, and choosing a new or existing chat session on send.
- **Stacked Direct Approval Popups**: Approve or deny tool/command requests from a floating approval overlay across tabs without losing context.
- **Claude Code Live 5h &amp; Weekly Quotas**: Auto-configures Claude Code's official `statusLine` hook on daemon startup to display exact 5h &amp; weekly limits, alongside dedicated Claude and Codex logos.
- **Version-Policy Update Gate**: Checks `version-policy.json` on startup, resume, and connect (failing open when offline) with optional vs. forced update rules for the mobile app and copyable `hippo update` guidance for the workstation daemon.
- **Polish &amp; Reliability**: Fixed Android `FlutterEngineCache` reopen crash, fixed port picker controller disposal, added initial connection loading states, bottom-tab haptic feedback, and renamed **Auto-Safe** to **YOLO**.

## What's new in v1.1

- **Prompt attachments**: Upload up to 4 images (auto-compressed) and up to 4 files (`.md`, logs, code, PDF, up to 2 MB each) directly from the prompt composer.
- **Markdown viewer**: Toggle formatted `.md` / `.markdown` preview inside the mobile Code browser.
- **Per-project OpenCode usage &amp; Set Limit UI**: View full all-time OpenCode requests/tokens for the active project, updated OpenCode &amp; DeepSeek adapter logos, and a preset-driven Set Quota Limit sheet.
- **Better in-app errors &amp; Android stability**: Dismissible error banner with full copyable details dialog, updated HippO app &amp; adaptive launcher icon, and fixed Android RAM-kill reopen crash.
- **Daemon &amp; installer upgrades**: Added `hippo service restart`, prevented false-positive `cloudflared` tunnel restarts across networks, resolved Windows `.cmd` shims, and auto-installed `cloudflared` + optional TCP `7749` firewall rules.

## Install

Requires `git` and at least one supported CLI (`agy`, `claude`, `codex`, or `opencode`) signed in on your workstation.

| Platform                 | Installation                                                                                                                                                                                                                                                                                                                                                                                                             |
| ------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Linux &amp; macOS**    | `curl -fsSL https://raw.githubusercontent.com/adhwaithAS/hippo/main/install.sh \| bash` or [hippo-linux-x86_64.tar.gz](https://github.com/adhwaithAS/hippo/releases/latest/download/hippo-linux-x86_64.tar.gz)                                                                                                                                                                                                           |
| **Debian / Ubuntu**      | Download [hippo_2.1.1_amd64.deb](https://github.com/adhwaithAS/hippo/releases/latest/download/hippo_2.1.1_amd64.deb) and run `sudo dpkg -i hippo_2.1.1_amd64.deb`                                                                                                                                                                                                                                                        |
| **Windows (PowerShell)** | `irm https://raw.githubusercontent.com/adhwaithAS/hippo/main/install.ps1 \| iex` or [hippo-windows-x86_64.zip](https://github.com/adhwaithAS/hippo/releases/latest/download/hippo-windows-x86_64.zip)                                                                                                                                                                                                                    |
| **Mobile (Android)**     | [hippo-app-arm64-v8a.apk](https://github.com/adhwaithAS/hippo/releases/latest/download/hippo-app-arm64-v8a.apk) (also [armeabi-v7a](https://github.com/adhwaithAS/hippo/releases/latest/download/hippo-app-armeabi-v7a.apk), [x86_64](https://github.com/adhwaithAS/hippo/releases/latest/download/hippo-app-x86_64.apk), [SHA256SUMS.txt](https://github.com/adhwaithAS/hippo/releases/latest/download/SHA256SUMS.txt)) |
| **From source**          | Daemon: `cargo build --release -p hippo-daemon` · Mobile (Android / iOS): `cd mobile && flutter run`                                                                                                                                                                                                                                                                                                                     |

## Pair your phone

1. Download and install the **HippO** APK on your phone from [Releases](https://github.com/adhwaithAS/hippo/releases/latest).
2. On your workstation, allowlist a repository and generate a pairing QR code:

   ```sh
   hippo workspace add /path/to/your/repo
   hippo pair
   ```

3. Open **HippO** on your phone, tap **Scan Desktop QR**, and scan the QR code (or paste the `hippo://pair?d=...` URI) to connect.

`hippo` bundles reachable LAN, Tailscale, and Cloudflare quick-tunnel URLs automatically. If you prefer an outbound-only VPS relay, see [`crates/hippo-relay`](crates/hippo-relay).

## Guides and help

| You want to…                                   | Read                                                               |
| ---------------------------------------------- | ------------------------------------------------------------------ |
| Understand the architecture and security model | [Design &amp; Architecture](docs/DESIGN.md)                        |
| Inspect the E2EE handshake and RPC wire schema | [Wire Protocol](docs/PROTOCOL.md)                                  |
| Review daemon &amp; mobile performance notes   | [Performance](docs/PERFORMANCE.md)                                 |
| See how self-updates work                      | [Auto-Update](docs/AUTO_UPDATE.md)                                 |
| Self-host the stateless WebSocket relay        | [Stateless Relay](crates/hippo-relay/README.md)                    |
| Run linters, format checks, and tests          | [Justfile](justfile) &amp; [CI Workflow](.github/workflows/ci.yml) |

## Development

```sh
just check
```

Individual stacks: `just test-rust`, `just test-flutter`, `just ci-biome`, and `just lint-scripts`.

## License

Licensed under the [GNU General Public License v3.0](LICENSE) (`GPL-3.0`). Pull requests are welcome under [CLA.md](CLA.md).

## Star history

<a href="https://www.star-history.com/?repos=adhwaithAS%2Fhippo&amp;type=date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=adhwaithAS/hippo&amp;type=date&amp;theme=dark" />
    <img alt="HippO GitHub stars over time" src="https://api.star-history.com/chart?repos=adhwaithAS/hippo&amp;type=date" />
  </picture>
</a>
