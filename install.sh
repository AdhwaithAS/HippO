#!/usr/bin/env bash
set -euo pipefail

REPO="adhwaithAS/hippo"
INSTALL_DIR="${HIPPO_INSTALL_DIR:-$HOME/.local/bin}"
BIN_PATH="$INSTALL_DIR/hippo"

mkdir -p "$INSTALL_DIR"

if [[ -f "Cargo.toml" && -d "crates/hippo-daemon" ]]; then
  echo "Building hippo release binary from local source..."
  cargo build --release -p hippo-daemon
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

  URL="https://github.com/$REPO/releases/latest/download/$ASSET"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  echo "Downloading $URL..."
  curl -fsSL "$URL" -o "$TMP_DIR/$ASSET"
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
