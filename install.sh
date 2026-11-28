#!/usr/bin/env bash
set -euo pipefail

REPO="adhwaithAS/hippo"
INSTALL_DIR="${HIPPO_INSTALL_DIR:-$HOME/.local/bin}"
BIN_PATH="$INSTALL_DIR/hippo"

mkdir -p "$INSTALL_DIR"

if [[ -f "Cargo.toml" && -d "crates/hippo-daemon" ]]; then
  echo "Building hippo release binary from local source..."
  cargo build --release --locked -p hippo-daemon
  cp target/release/hippo "$BIN_PATH"
else
  OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
  ARCH="$(uname -m)"
  case "$OS/$ARCH" in
    linux/x86_64)   ASSET="hippo-linux-x86_64.tar.gz" ;;
    linux/aarch64)  ASSET="hippo-linux-aarch64.tar.gz" ;;
    darwin/arm64)   ASSET="hippo-macos-aarch64.tar.gz" ;;
    darwin/x86_64)  ASSET="hippo-macos-x86_64.tar.gz" ;;
    *)
      echo "Unsupported platform: $OS/$ARCH" >&2
      exit 1
      ;;
  esac

  BASE_URL="https://github.com/$REPO/releases/latest/download"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  echo "Downloading $BASE_URL/$ASSET and SHA256SUMS.txt..."
  curl -fsSL "$BASE_URL/$ASSET" -o "$TMP_DIR/$ASSET"
  curl -fsSL "$BASE_URL/SHA256SUMS.txt" -o "$TMP_DIR/SHA256SUMS.txt"

  EXPECTED_SHA="$(awk -v f="$ASSET" '$2 == f || $2 == ("./" f) { print $1; exit }' "$TMP_DIR/SHA256SUMS.txt")"
  if [[ -z "$EXPECTED_SHA" ]]; then
    echo "Error: $ASSET checksum not found in SHA256SUMS.txt" >&2
    exit 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    ACTUAL_SHA="$(sha256sum "$TMP_DIR/$ASSET" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    ACTUAL_SHA="$(shasum -a 256 "$TMP_DIR/$ASSET" | awk '{print $1}')"
  else
    echo "Error: sha256sum or shasum is required to verify download integrity" >&2
    exit 1
  fi
  if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
    echo "Checksum verification failed for $ASSET!" >&2
    exit 1
  fi

  tar -xzf "$TMP_DIR/$ASSET" -C "$TMP_DIR"
  install -m 755 "$TMP_DIR/hippo" "$BIN_PATH"
fi

chmod +x "$BIN_PATH"
echo "Installed hippo to $BIN_PATH"

"$BIN_PATH" init
"$BIN_PATH" service install

if [[ ":$PATH:" != *":$INSTALL_DIR:"* ]]; then
  echo ""
  echo "Add $INSTALL_DIR to your PATH (for example in ~/.bashrc or ~/.zshrc):"
  echo "  export PATH=\"$INSTALL_DIR:\$PATH\""
fi

echo ""
echo "Next: register a repo and pair your phone:"
echo "  hippo workspace add /path/to/your/repo"
echo "  hippo pair"
