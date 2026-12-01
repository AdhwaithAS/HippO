#!/usr/bin/env bash
# Runs the host-side benchmark suites (core Dart, Flutter widgets, Rust proto).
# Device benchmarks are separate — see README.md.
set -euo pipefail

cd "$(dirname "$0")/../.."
ROOT="$PWD"

export PATH="${FLUTTER_ROOT:-$HOME/flutter}/bin:$PATH"

echo "== core (Dart JIT) =="
(cd "$ROOT/mobile" && dart run benchmark/bench_core.dart)

echo
echo "== widgets (Flutter debug) =="
(cd "$ROOT/mobile" && flutter test benchmark/bench_ui_test.dart -r expanded)

echo
echo "== rust proto (release) =="
(cd "$ROOT" && cargo run --release -p hippo-proto --example bench)

echo
echo "Done. For on-device frame timings run the flutter drive command in README.md."
