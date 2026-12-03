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

By submitting this pull request, I agree to the [Contributor License Agreement](CLA.md) (granting Adhwaith A S full perpetual rights to use, modify, relicense, and distribute this contribution) under [PolyForm Shield 1.0.0](LICENSE).
