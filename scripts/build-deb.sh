#!/usr/bin/env bash
set -euo pipefail

VERSION="0.1.0"
ARCH="$(dpkg --print-architecture)"
PKG_DIR="target/deb-pkg"
if [[ -z "${HIPPO_BIN_PATH:-}" ]]; then
  cargo build --release -p hippo-daemon
  BIN_PATH="target/release/hippo"
else
  BIN_PATH="$HIPPO_BIN_PATH"
fi

rm -rf "$PKG_DIR"
mkdir -p "$PKG_DIR/DEBIAN" "$PKG_DIR/usr/local/bin" dist

cp "$BIN_PATH" "$PKG_DIR/usr/local/bin/hippo"
chmod 755 "$PKG_DIR/usr/local/bin/hippo"

cat > "$PKG_DIR/DEBIAN/control" <<EOF
Package: hippo
Version: ${VERSION}
Section: devel
Priority: optional
Architecture: ${ARCH}
Depends: curl, ca-certificates
Maintainer: Adhwaith AS <https://github.com/AdhwaithAS/hippo>
Description: Hippo AI coding workstation host daemon
 Always-on E2EE daemon enabling mobile prompt execution, diff review,
 quick code edits, and quota reset tracking for local AI coding CLIs.
EOF

cat > "$PKG_DIR/DEBIAN/postinst" <<'EOF'
#!/usr/bin/env bash
set -e

if [ "$1" = "configure" ]; then
  if ! command -v cloudflared >/dev/null 2>&1 && [ ! -x /usr/local/bin/cloudflared ]; then
    ARCH="$(dpkg --print-architecture)"
    case "$ARCH" in
      amd64) CF_BIN="cloudflared-linux-amd64" ;;
      arm64) CF_BIN="cloudflared-linux-arm64" ;;
      armhf) CF_BIN="cloudflared-linux-arm" ;;
      *) CF_BIN="" ;;
    esac
    if [ -n "$CF_BIN" ]; then
      echo "Installing cloudflared ($CF_BIN)..."
      if curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/${CF_BIN}" -o /usr/local/bin/cloudflared.tmp; then
        chmod 755 /usr/local/bin/cloudflared.tmp
        mv /usr/local/bin/cloudflared.tmp /usr/local/bin/cloudflared
        echo "Installed /usr/local/bin/cloudflared."
      else
        rm -f /usr/local/bin/cloudflared.tmp
        echo "Warning: could not download cloudflared. Install it manually for remote wss:// access."
      fi
    fi
  fi
fi

exit 0
EOF
chmod 755 "$PKG_DIR/DEBIAN/postinst"

OUT="dist/hippo_${VERSION}_${ARCH}.deb"
dpkg-deb --build "$PKG_DIR" "$OUT"
echo "Built $OUT"
