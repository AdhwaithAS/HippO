// Shared timing harness for Hippo benchmarks.
// ignore_for_file: avoid_print
//
// Every case is warmed up, then measured over several independent rounds.
// The median round is reported so a single GC pause or scheduler hiccup does
// not dominate the result.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

class BenchResult {
  final String name;
  final String group;
  final double microsPerOp;
  final double unitsPerOp;
  final String unit;
  final int iterations;
  final int rounds;

  const BenchResult({
    required this.name,
    required this.group,
    required this.microsPerOp,
    required this.unitsPerOp,
    required this.unit,
    required this.iterations,
    required this.rounds,
  });

  double get opsPerSecond => microsPerOp <= 0 ? 0 : 1e6 / microsPerOp;

  double get unitsPerSecond =>
      microsPerOp <= 0 ? 0 : unitsPerOp * 1e6 / microsPerOp;

  Map<String, Object?> toJson() => {
    'name': name,
    'group': group,
    'micros_per_op': microsPerOp,
    'ops_per_second': opsPerSecond,
    'units_per_op': unitsPerOp,
    'unit': unit,
    'units_per_second': unitsPerSecond,
    'iterations': iterations,
    'rounds': rounds,
  };
}

final List<BenchResult> benchResults = <BenchResult>[];

/// Measures [body] and stores a [BenchResult].
///
/// [unitsPerIteration] lets a case report throughput (bytes, lines, messages)
/// instead of just operations per second.
Future<void> bench(
  String name, {
  String group = 'core',
  int iterations = 30,
  int rounds = 5,
  int warmup = 3,
  num unitsPerIteration = 1,
  String unit = 'op',
  required FutureOr<void> Function(int iteration) body,
}) async {
  for (var i = 0; i < warmup; i++) {
    await body(i);
  }

  final samples = <double>[];
  for (var r = 0; r < rounds; r++) {
    final sw = Stopwatch()..start();
    for (var i = 0; i < iterations; i++) {
      await body(i);
    }
    sw.stop();
    samples.add(sw.elapsedMicroseconds / iterations);
  }
  samples.sort();
  final median = samples[samples.length ~/ 2];

  final result = BenchResult(
    name: name,
    group: group,
    microsPerOp: median,
    unitsPerOp: unitsPerIteration.toDouble(),
    unit: unit,
    iterations: iterations,
    rounds: rounds,
  );
  benchResults.add(result);
  stdout.writeln(_formatRow(result));
}

String _formatRow(BenchResult r) {
  final micros = r.microsPerOp >= 1000
      ? '${(r.microsPerOp / 1000).toStringAsFixed(2)} ms'
      : '${r.microsPerOp.toStringAsFixed(1)} us';
  final throughput = r.unit == 'op'
      ? '${_compact(r.opsPerSecond)} op/s'
      : '${_compact(r.unitsPerSecond)} ${r.unit}/s';
  return '${r.group.padRight(8)} | ${r.name.padRight(46)} | '
      '${micros.padLeft(10)} | ${throughput.padLeft(18)}';
}

String _compact(double value) {
  if (value >= 1e9) return '${(value / 1e9).toStringAsFixed(2)}G';
  if (value >= 1e6) return '${(value / 1e6).toStringAsFixed(2)}M';
  if (value >= 1e3) return '${(value / 1e3).toStringAsFixed(1)}k';
  return value.toStringAsFixed(1);
}

void printBenchHeader(String title) {
  stdout.writeln('\n== $title ==');
  stdout.writeln(
    'group    | case                                           |     median | '
    '        throughput',
  );
  stdout.writeln('-' * 104);
}

/// Persists results next to the benchmark when `BENCH_OUT` is set, and always
/// prints a machine-readable block that scripts can grep.
Future<void> finishBenchmarks({String suite = 'core'}) async {
  printBenchHeader('summary');
  for (final r in benchResults) {
    stdout.writeln(_formatRow(r));
  }

  final payload = jsonEncode({
    'suite': suite,
    'timestamp': DateTime.now().toUtc().toIso8601String(),
    'dart_version': Platform.version,
    'debug_mode': !bool.fromEnvironment('dart.vm.product'),
    'results': [for (final r in benchResults) r.toJson()],
  });
  stdout.writeln('\nBENCH_JSON_BEGIN');
  stdout.writeln(payload);
  stdout.writeln('BENCH_JSON_END');

  final out = Platform.environment['BENCH_OUT'];
  if (out != null && out.isNotEmpty) {
    final file = File(out);
    await file.parent.create(recursive: true);
    await file.writeAsString(
      const JsonEncoder.withIndent(
        '  ',
      ).convert(jsonDecode(payload) as Map<String, dynamic>),
    );
    stdout.writeln('wrote $out');
  }
}

/// Returns the median of [values] (used by UI benchmarks).
double medianOf(Iterable<num> values) {
  final sorted = values.map((v) => v.toDouble()).toList()..sort();
  if (sorted.isEmpty) return 0;
  return sorted[sorted.length ~/ 2];
}

/// Percentile helper for frame timings.
double percentileOf(Iterable<num> values, double p) {
  final sorted = values.map((v) => v.toDouble()).toList()..sort();
  if (sorted.isEmpty) return 0;
  final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
  return sorted[idx];
}

double jankRatio(Iterable<double> frameMs, {double budgetMs = 16.67}) {
  final frames = frameMs.toList();
  if (frames.isEmpty) return 0;
  final janky = frames.where((ms) => ms > budgetMs).length;
  return janky / frames.length;
}

/// Printing helper shared by the flutter-test benchmark suites.
void printFrameStats(String label, Iterable<double> frameMs) {
  final list = frameMs.where((v) => v.isFinite && v > 0).toList();
  if (list.isEmpty) {
    print('$label: no frames captured');
    return;
  }
  final p50 = percentileOf(list, 0.50);
  final p90 = percentileOf(list, 0.90);
  final p99 = percentileOf(list, 0.99);
  final worst = list.reduce(math.max);
  print(
    '$label: frames=${list.length} '
    'p50=${p50.toStringAsFixed(2)}ms '
    'p90=${p90.toStringAsFixed(2)}ms '
    'p99=${p99.toStringAsFixed(2)}ms '
    'worst=${worst.toStringAsFixed(2)}ms '
    'janky=${(jankRatio(list) * 100).toStringAsFixed(1)}%',
  );
}
