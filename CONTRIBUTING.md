# Contributing to HippO

Contributions to the Rust daemon, protocol/crypto crates, stateless relay,
Flutter mobile app, and documentation are welcome. Open an issue before
starting large protocol or architectural changes so we can align on design
first.

## Repository Layout

| Path                                         | Stack           | Responsibility                                                                                                                                                                       |
| -------------------------------------------- | --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| [`crates/hippo-proto`](crates/hippo-proto)   | Rust            | Versioned RPC types, relay envelopes, pairing bundle URI codec, and `Ed25519` / `X25519` / `ChaCha20-Poly1305` crypto.                                                               |
| [`crates/hippo-daemon`](crates/hippo-daemon) | Rust            | Host daemon & CLI (`hippo`), workspace path jail, `git diff` wrapper, AI CLI runners (`agy`, `claude`, `codex`, `opencode`), quota engine, SQLite store, and Cloudflare tunnel loop. |
| [`crates/hippo-relay`](crates/hippo-relay)   | Rust            | Optional stateless Docker-ready WebSocket forwarder (`0.0.0.0:8443`) for off-LAN access.                                                                                             |
| [`mobile`](mobile)                           | Flutter         | Android and iOS mobile app (`hippo_app`) built on the 8px `HippoSpacing` scale.                                                                                                      |
| [`docs-site`](docs-site)                     | HTML / CSS / JS | Zero-build static documentation site deployed via GitHub Pages.                                                                                                                      |
| [`scripts`](scripts)                         | Shell           | Packaging helpers (`build-deb.sh`) and workstation install scripts (`install.sh`, `install.ps1`).                                                                                    |

## Prerequisites

- **Rust** (`stable`) with `rustfmt` and `clippy` components (`rustup component add rustfmt clippy`)
- **Flutter** (`stable`, Dart SDK `^3.9.2`) for mobile work
- **Optional helpers:** [`just`](https://github.com/casey/just), `shellcheck`, `shfmt`, [`biome`](https://biomejs.dev/), and [`pre-commit`](https://pre-commit.com/)

## Local Checks & Pre-commit Hooks

Enable local pre-commit checks in one of two ways:

```sh
# Option 1: Built-in zero-dependency Git hooks (recommended)
just install-hooks

# Option 2: Python pre-commit framework
pre-commit install
```

Both run fast checks on staged files before every commit (Rust `fmt` + `clippy`, Dart `format` + `analyze`, shell script lint/format, and Biome checks on docs).

You can also run the full test and lint suite locally via [`justfile`](justfile):

```sh
# Run all checks (Rust + Flutter + Docs + Scripts)
just check
```

Or per stack:

```sh
# Rust workspace (hippo-proto, hippo-daemon, hippo-relay)
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace

# Flutter mobile app
cd mobile
flutter pub get
dart format --output=none --set-exit-if-changed lib test
dart analyze
flutter test

# Docs & docs-site
biome ci biome.json README.md CONTRIBUTING.md docs docs-site

# Shell scripts
shellcheck install.sh scripts/build-deb.sh
shfmt -d -i 2 -ci install.sh scripts/build-deb.sh
```

## Development Notes

- **Adding a CLI adapter:** Extend `AdapterKind` in `crates/hippo-daemon/src/runner.rs` with argument generation, output parsing, and quota hooks, plus unit tests covering both streaming output and error handling.
- **Mobile UI changes:** Follow the 8px `HippoSpacing` tokens and semantic color roles in `mobile/lib/theme/hippo_theme.dart` so changes render cleanly in both Light and Dark themes.
- **Safety boundaries:** Never weaken workspace path canonicalization (`WorkspaceManager`), frame nonce monotonicity (`SessionCipher`), or `base_sha256` file write checks.

## Pull Requests & Licensing

1. Branch off `main` and keep changes focused on a single feature or fix.
2. Make sure `cargo test --workspace`, `flutter test`, and formatting/lint checks pass before pushing.
3. Use clear commit messages (for example, `feat(daemon): ...`, `fix(mobile): ...`, `docs: ...`).
4. By opening a pull request, you agree to the [Contributor License Agreement](CLA.md) (Adhwaith A S retains full rights over submitted changes) and the [PolyForm Shield License 1.0.0](LICENSE).

## Security Disclosures

Please do **not** open public GitHub issues for security vulnerabilities. Follow [SECURITY.md](SECURITY.md) to report issues privately via GitHub Security Advisories.
