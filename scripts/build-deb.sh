#!/usr/bin/env bash
set -euo pipefail

VERSION="$(grep -m1 '^version = ' Cargo.toml | sed 's/version = "\(.*\)"/\1/')"
ARCH="$(dpkg --print-architecture)"
PKG_DIR="target/deb-pkg"
if [[ -z "${HIPPO_BIN_PATH:-}" ]]; then
  cargo build --release --locked -p hippo-daemon
  BIN_PATH="target/release/hippo"
else
  BIN_PATH="$HIPPO_BIN_PATH"
fi

rm -rf "$PKG_DIR"
mkdir -p "$PKG_DIR/DEBIAN" "$PKG_DIR/usr/local/bin" dist

cp "$BIN_PATH" "$PKG_DIR/usr/local/bin/hippo"
chmod 755 "$PKG_DIR/usr/local/bin/hippo"

cat >"$PKG_DIR/DEBIAN/control" <<EOF
Package: hippo
Version: ${VERSION}
Section: devel
Priority: optional
Architecture: ${ARCH}
Depends: ca-certificates
Maintainer: Adhwaith AS <https://github.com/AdhwaithAS/hippo>
Description: Hippo AI coding workstation host daemon
 Always-on E2EE daemon enabling mobile prompt execution, diff review,
 quick code edits, and quota reset tracking for local AI coding CLIs.
EOF

cat >"$PKG_DIR/DEBIAN/postinst" <<'EOF'
#!/usr/bin/env bash
set -e

if [ "$1" = "configure" ]; then
  if ! command -v cloudflared >/dev/null 2>&1 && [ ! -x /usr/local/bin/cloudflared ]; then
    echo "Optional: install cloudflared from Cloudflare's official signed repository for remote wss:// quick tunnels."
  fi
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    TARGET_UID="$(id -u "$SUDO_USER" 2>/dev/null || true)"
    if [ -n "$TARGET_UID" ] && [ -S "/run/user/${TARGET_UID}/bus" ]; then
      su -s /bin/sh "$SUDO_USER" -c \
        "XDG_RUNTIME_DIR=/run/user/${TARGET_UID} DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/${TARGET_UID}/bus systemctl --user try-restart hippo.service" \
        >/dev/null 2>&1 || true
    fi
  fi
fi

exit 0
EOF
chmod 755 "$PKG_DIR/DEBIAN/postinst"

OUT="dist/hippo_${VERSION}_${ARCH}.deb"
dpkg-deb --build "$PKG_DIR" "$OUT"
echo "Built $OUT"
