## Summary

Describe what changed and why.

## Component(s)

- [ ] Rust daemon / proto / relay (`crates/`)
- [ ] Flutter mobile app (`mobile/`)
- [ ] Docs / scripts (`docs/`, `docs-site/`, `scripts/`)

## Verification

- [ ] `cargo fmt --all -- --check && cargo clippy --workspace --all-targets -- -D warnings && cargo test --workspace`
- [ ] `cd mobile && dart format --output=none --set-exit-if-changed lib test && dart analyze && flutter test`
- [ ] Docs / scripts checks pass (`biome ci`, `shellcheck`, `shfmt`)

## Contributor License Agreement

By submitting this pull request, I agree that my contribution is governed by the [LICENSE](LICENSE) (Adhwaith A S retains full rights to use, modify, relicense, and distribute submitted contributions as part of HippO).
