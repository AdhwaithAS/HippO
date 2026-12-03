set shell := ["bash", "-euo", "pipefail", "-c"]

scripts := "install.sh scripts/build-deb.sh .githooks/pre-commit"

# List available tasks
default:
    @just --list

# Install local git pre-commit hooks
install-hooks:
    chmod +x .githooks/pre-commit
    git config core.hooksPath .githooks

# Run all linters, format checks, and test suites
check: lint format-check test

# Run all linters across Rust, Flutter, Biome targets, and shell scripts
lint: lint-rust lint-flutter lint-biome lint-scripts

# Check formatting across Rust, Flutter, Biome targets, and shell scripts
format-check: fmt-rust-check fmt-flutter-check fmt-biome-check fmt-scripts-check

# Format all codebases in place
format: fmt-rust fmt-flutter fmt-biome fmt-scripts

# Run all test suites
test: test-rust test-flutter

# --- Rust (cargo clippy + cargo fmt) ---

# Lint Rust workspace with clippy
lint-rust:
    cargo clippy --workspace --all-targets -- -D warnings

# Format Rust workspace
fmt-rust:
    cargo fmt --all

# Check Rust formatting
fmt-rust-check:
    cargo fmt --all -- --check

# Run Rust workspace tests
test-rust:
    cargo test --workspace

# --- Flutter / Dart (dart analyze + dart format) ---

# Analyze Flutter mobile app
lint-flutter:
    cd mobile && dart analyze

# Format Flutter mobile app
fmt-flutter:
    cd mobile && dart format lib test

# Check Flutter formatting
fmt-flutter-check:
    cd mobile && dart format --output=none --set-exit-if-changed lib test

# Run Flutter tests
test-flutter:
    cd mobile && flutter test

# --- Extension, Docs & Docs Site (Biome) ---

_biome *args:
    @if command -v biome >/dev/null 2>&1; then \
      biome {{args}}; \
    elif [ -x ./extension/node_modules/.bin/biome ]; then \
      ./extension/node_modules/.bin/biome {{args}}; \
    else \
      npx --yes @biomejs/biome {{args}}; \
    fi

# Lint extension, docs, and docs-site with Biome
lint-biome: (_biome "lint" ".")

# Format extension, docs, and docs-site with Biome
fmt-biome: (_biome "format" "--write" ".")

# Check formatting of extension, docs, and docs-site with Biome
fmt-biome-check: (_biome "format" ".")

# Run Biome lint, format, and import organization checks
ci-biome: (_biome "ci" ".")

# Build and test VS Code / Antigravity extension
test-extension:
    cd extension && npm run build && npm test

# --- Shell Scripts (shellcheck + shfmt) ---

# Lint shell scripts with shellcheck
lint-scripts:
    shellcheck {{scripts}}

# Format shell scripts with shfmt
fmt-scripts:
    shfmt -w -i 2 -ci {{scripts}}

# Check shell script formatting with shfmt
fmt-scripts-check:
    shfmt -d -i 2 -ci {{scripts}}
