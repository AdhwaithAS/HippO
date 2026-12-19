#!/usr/bin/env bash
set -euo pipefail

REPO="adhwaithAS/hippo"
INSTALL_DIR="${HIPPO_INSTALL_DIR:-$HOME/.local/bin}"
BIN_PATH="$INSTALL_DIR/hippo"

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "Note: Please run this installer in administrator mode (sudo) so firewall and system setup can complete automatically."
  if [[ -t 1 && -r /dev/tty ]]; then
    read -r -p "Continue without administrator privileges? [y/N] " _ans </dev/tty || _ans=""
    case "${_ans}" in
      [yY] | [yY][eE][sS]) ;;
      *)
        echo "Re-run with administrator privileges (e.g. using sudo)."
        exit 1
        ;;
    esac
  fi
fi

mkdir -p "$INSTALL_DIR"

if [[ -f "Cargo.toml" && -d "crates/hippo-daemon" ]]; then
  echo "Building hippo release binary from local source..."
  cargo build --release --locked -p hippo-daemon
  cp target/release/hippo "$BIN_PATH"
else
  OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
  ARCH="$(uname -m)"
  case "$OS/$ARCH" in
    linux/x86_64) ASSET="hippo-linux-x86_64.tar.gz" ;;
    linux/aarch64) ASSET="hippo-linux-aarch64.tar.gz" ;;
    darwin/arm64) ASSET="hippo-macos-aarch64.tar.gz" ;;
    darwin/x86_64) ASSET="hippo-macos-x86_64.tar.gz" ;;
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

install_cloudflared() {
  if command -v cloudflared >/dev/null 2>&1 || [[ -x "$INSTALL_DIR/cloudflared" ]] || [[ -x "/usr/local/bin/cloudflared" ]]; then
    return 0
  fi
  local os arch cf_url cf_tmp
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  arch="$(uname -m)"
  cf_tmp="$(mktemp -d)"
  echo "Installing cloudflared for off-LAN quick tunnels..."
  case "$os/$arch" in
    linux/x86_64)
      cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64"
      if curl -fsSL "$cf_url" -o "$cf_tmp/cloudflared"; then
        install -m 755 "$cf_tmp/cloudflared" "$INSTALL_DIR/cloudflared"
        echo "Installed cloudflared to $INSTALL_DIR/cloudflared"
      else
        echo "Warning: could not download cloudflared automatically. Install it manually for off-LAN quick tunnels." >&2
      fi
      ;;
    linux/aarch64 | linux/arm64)
      cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-arm64"
      if curl -fsSL "$cf_url" -o "$cf_tmp/cloudflared"; then
        install -m 755 "$cf_tmp/cloudflared" "$INSTALL_DIR/cloudflared"
        echo "Installed cloudflared to $INSTALL_DIR/cloudflared"
      else
        echo "Warning: could not download cloudflared automatically. Install it manually for off-LAN quick tunnels." >&2
      fi
      ;;
    darwin/arm64)
      cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-arm64.tgz"
      if curl -fsSL "$cf_url" -o "$cf_tmp/cloudflared.tgz" && tar -xzf "$cf_tmp/cloudflared.tgz" -C "$cf_tmp"; then
        install -m 755 "$cf_tmp/cloudflared" "$INSTALL_DIR/cloudflared"
        echo "Installed cloudflared to $INSTALL_DIR/cloudflared"
      else
        echo "Warning: could not download cloudflared automatically. Install it manually for off-LAN quick tunnels." >&2
      fi
      ;;
    darwin/x86_64)
      cf_url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-amd64.tgz"
      if curl -fsSL "$cf_url" -o "$cf_tmp/cloudflared.tgz" && tar -xzf "$cf_tmp/cloudflared.tgz" -C "$cf_tmp"; then
        install -m 755 "$cf_tmp/cloudflared" "$INSTALL_DIR/cloudflared"
        echo "Installed cloudflared to $INSTALL_DIR/cloudflared"
      else
        echo "Warning: could not download cloudflared automatically. Install it manually for off-LAN quick tunnels." >&2
      fi
      ;;
    *)
      echo "Warning: automatic cloudflared install not supported for $os/$arch." >&2
      ;;
  esac
  rm -rf "$cf_tmp"
}

install_cloudflared

"$BIN_PATH" init
"$BIN_PATH" service install

configure_firewall() {
  local os
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  if [[ "$os" != "linux" ]]; then
    return 0
  fi

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    if [[ $EUID -eq 0 ]]; then
      ufw allow 7749/tcp >/dev/null 2>&1 && echo "Allowed TCP port 7749 in ufw."
    elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
      sudo ufw allow 7749/tcp >/dev/null 2>&1 && echo "Allowed TCP port 7749 in ufw."
    else
      echo "Tip: ufw is active. Run 'sudo ufw allow 7749/tcp' for direct LAN/Wi-Fi access."
    fi
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -q "running"; then
    if [[ $EUID -eq 0 ]]; then
      firewall-cmd --add-port=7749/tcp --permanent >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 && echo "Allowed TCP port 7749 in firewalld."
    elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
      sudo firewall-cmd --add-port=7749/tcp --permanent >/dev/null 2>&1 && sudo firewall-cmd --reload >/dev/null 2>&1 && echo "Allowed TCP port 7749 in firewalld."
    else
      echo "Tip: firewalld is active. Run 'sudo firewall-cmd --add-port=7749/tcp --permanent && sudo firewall-cmd --reload' for direct LAN/Wi-Fi access."
    fi
  fi
}

configure_firewall

if [[ ":$PATH:" != *":$INSTALL_DIR:"* ]]; then
  echo ""
  echo "Add $INSTALL_DIR to your PATH (for example in ~/.bashrc or ~/.zshrc):"
  echo "  export PATH=\"$INSTALL_DIR:\$PATH\""
fi

echo ""
echo "Next: register a repo and pair your phone:"
echo "  hippo workspace add /path/to/your/repo"
echo "  hippo pair"
