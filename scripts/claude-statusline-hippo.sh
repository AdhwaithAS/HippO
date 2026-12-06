#!/usr/bin/env sh
# Claude Code statusLine hook for HippO quota tracking.
# Saves the official rate_limits payload passed on stdin to HippO's cache file.
set -eu

CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/hippo"
mkdir -p "$CACHE_DIR"
TMP_FILE="$CACHE_DIR/claude_rate_limits.json.tmp.$$"

cat >"$TMP_FILE"
mv -f "$TMP_FILE" "$CACHE_DIR/claude_rate_limits.json"
