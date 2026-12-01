# Hippo benchmarks

Three complementary suites:

| Suite | File | Measures | Runs on |
| --- | --- | --- | --- |
| `core` | `bench_core.dart` | diff parsing, intraline diff, JSON model parsing, AEAD encrypt/decrypt, handshake | Dart VM (JIT) or AOT |
| `ui` | `bench_ui_test.dart` | syntax highlighting, markdown streaming, code-viewer first frame/rebuild, diff-detail rebuild, app-shell rebuild per stream tick | `flutter test` (debug/JIT) |
| `device` | `../integration_test/perf_test.dart` | real frame build/raster timings while scrolling a 5k-line file, toggling diff wrap, streaming markdown | emulator/phone, profile mode |
| `rust` | `../../crates/hippo-proto/examples/bench.rs` | daemon-side AEAD, handshake, git-history/conversation JSON | `cargo run --release` |

## Run

```bash
# Everything except the device run
./benchmark/run_all.sh

# Pure Dart (fastest iteration)
cd mobile && dart run benchmark/bench_core.dart

# Widgets (relative debug-mode numbers)
cd mobile && flutter test benchmark/bench_ui_test.dart

# Rust protocol hot paths
cargo run --release -p hippo-proto --example bench

# Real device frame timings (profile mode)
cd mobile && flutter drive \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/perf_test.dart \
  -d emulator-5554 --profile
```

Pass `BENCH_OUT=/path/results.json` to `bench_core.dart` to persist machine-readable
results. `bench_ui_test.dart` prints one summary line per case; the device suite
writes `mobile/build/integration_response_data.json`.

## Notes

- `bench_core.dart` is JIT by default. For release-like numbers compile it:
  `dart compile exe benchmark/bench_core.dart -o /tmp/bench_core && /tmp/bench_core`.
- Widget-test numbers run in **debug mode**; use them to compare before/after a
  change, not as absolute device numbers. Device numbers are in the integration
  test.
- The benchmark data is generated in `bench_data.dart`, so runs are deterministic
  and results are comparable across commits.
- `benchmark/` is intentionally outside `test/`, so `flutter test` and CI stay
  fast and do not run timing-sensitive benchmarks on shared runners.
