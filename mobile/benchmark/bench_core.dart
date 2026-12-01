// Pure-Dart benchmarks for the CPU-heavy, UI-independent paths.
//
// Run with:
//   cd mobile
//   dart run benchmark/bench_core.dart
//
// For near-release numbers compile ahead of time:
//   dart compile exe benchmark/bench_core.dart -o /tmp/hippo_bench
//   /tmp/hippo_bench

import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:hippo_app/protocol/hippo_crypto.dart';
import 'package:hippo_app/protocol/hippo_messages.dart';
import 'package:hippo_app/ui/widgets/diff_parser.dart';

import 'bench_data.dart';
import 'bench_support.dart';

Future<void> main() async {
  printBenchHeader('core');

  final smallDiff = buildUnifiedDiff(files: 1, hunksPerFile: 4);
  final mediumDiff = buildUnifiedDiff(files: 10, hunksPerFile: 8);
  final largeDiff = buildUnifiedDiff(files: 40, hunksPerFile: 12);

  final smallBytes = utf8.encode(smallDiff).length;
  final mediumBytes = utf8.encode(mediumDiff).length;
  final largeBytes = utf8.encode(largeDiff).length;

  await bench(
    'parseUnifiedDiff small (${_kb(smallBytes)})',
    group: 'diff',
    iterations: 200,
    unitsPerIteration: smallBytes,
    unit: 'B',
    body: (_) => parseUnifiedDiff(smallDiff),
  );
  await bench(
    'parseUnifiedDiff medium (${_kb(mediumBytes)})',
    group: 'diff',
    iterations: 60,
    unitsPerIteration: mediumBytes,
    unit: 'B',
    body: (_) => parseUnifiedDiff(mediumDiff),
  );
  await bench(
    'parseUnifiedDiff large (${_kb(largeBytes)})',
    group: 'diff',
    iterations: 15,
    unitsPerIteration: largeBytes,
    unit: 'B',
    body: (_) => parseUnifiedDiff(largeDiff),
  );

  final parsedMedium = parseUnifiedDiff(mediumDiff);
  await bench(
    'buildExpandableHunkRows medium',
    group: 'diff',
    iterations: 60,
    unitsPerIteration: parsedMedium.fold<int>(
      0,
      (sum, f) => sum + f.hunks.fold<int>(0, (s, h) => s + h.lines.length),
    ),
    unit: 'line',
    body: (_) => buildExpandableHunkRows(
      fileDiff: parsedMedium.first,
      expandedCounts: const {},
    ),
  );

  final oldText = List.generate(
    60,
    (i) => 'final value$i = compute($i);',
  ).join('\n');
  final newText = List.generate(
    60,
    (i) => 'final value$i = computeNew($i);',
  ).join('\n');
  await bench(
    'computeIntralineRanges 60 lines',
    group: 'diff',
    iterations: 200,
    body: (_) => computeIntralineRanges(oldText, newText),
  );

  final fileContent = buildDartSource(5000);
  await bench(
    'splitFileLinesPreservingContent 5k lines',
    group: 'diff',
    iterations: 100,
    unitsPerIteration: 5000,
    unit: 'line',
    body: (_) => splitFileLinesPreservingContent(fileContent),
  );

  final historyJson = buildGitHistoryJson();
  final historyWire = jsonEncode(historyJson);
  final historyBytes = utf8.encode(historyWire).length;
  final commits = (historyJson['commits'] as List).length;

  await bench(
    'GitHistorySnapshot.fromJson ($commits commits, ${_kb(historyBytes)})',
    group: 'json',
    iterations: 40,
    unitsPerIteration: historyBytes,
    unit: 'B',
    body: (_) => GitHistorySnapshot.fromJson(historyJson),
  );
  await bench(
    'jsonDecode git_history (${_kb(historyBytes)})',
    group: 'json',
    iterations: 60,
    unitsPerIteration: historyBytes,
    unit: 'B',
    body: (_) => jsonDecode(historyWire),
  );
  await bench(
    'jsonEncode git_history (${_kb(historyBytes)})',
    group: 'json',
    iterations: 60,
    unitsPerIteration: historyBytes,
    unit: 'B',
    body: (_) => jsonEncode(historyJson),
  );

  final conversationJson = buildConversationJson();
  final turns = conversationJson['turns'] as List;
  final conversationBytes = utf8.encode(jsonEncode(conversationJson)).length;
  await bench(
    'ConversationTurn.fromJson x${turns.length}',
    group: 'json',
    iterations: 10,
    unitsPerIteration: conversationBytes,
    unit: 'B',
    body: (_) {
      for (final raw in turns) {
        ConversationTurn.fromJson(raw as Map<String, dynamic>);
      }
    },
  );

  // --- Crypto -----------------------------------------------------------------

  final key = SecretKey(List<int>.filled(32, 7));
  final hostId = '11111111-1111-4111-8111-111111111111';
  final clientId = '22222222-2222-4222-8222-222222222222';

  for (final size in [256, 1024, 16 * 1024, 64 * 1024]) {
    final payload = buildPayload(size);
    final sender = SessionCipher(hostId, clientId, key, key);
    final frames = <EncryptedFrame>[];
    await bench(
      'SessionCipher.encrypt ${_kb(size)}',
      group: 'crypto',
      iterations: size > 16384 ? 100 : 400,
      unitsPerIteration: size,
      unit: 'B',
      body: (_) async {
        frames.add(await sender.encrypt(payload));
        if (frames.length > 512) frames.removeAt(0);
      },
    );

    final prebuilt = <EncryptedFrame>[];
    for (var i = 0; i < 512; i++) {
      prebuilt.add(
        await _hostToClientFrame(payload, i + 1, key, hostId, clientId),
      );
    }
    var receiver = SessionCipher(hostId, clientId, key, key);
    var idx = 0;
    await bench(
      'SessionCipher.decrypt ${_kb(size)}',
      group: 'crypto',
      iterations: size > 16384 ? 100 : 400,
      unitsPerIteration: size,
      unit: 'B',
      body: (_) async {
        if (idx >= prebuilt.length) {
          receiver = SessionCipher(hostId, clientId, key, key);
          idx = 0;
        }
        await receiver.decrypt(prebuilt[idx++]);
      },
    );
  }

  final clientKeys = await generateOrLoadEd25519KeyPair(null);
  final clientPublic = await clientKeys.extractPublicKey();
  final hostPublicB64 = base64Encode(clientPublic.bytes);
  await bench(
    'startClientHandshake (X25519 + Ed25519 + HMAC)',
    group: 'crypto',
    iterations: 40,
    body: (_) async {
      await startClientHandshake(
        hostId: hostId,
        hostEd25519PkB64: hostPublicB64,
        clientId: clientId,
        clientName: 'benchmark-client',
        clientEdKeyPair: clientKeys,
        pairingSecret: 'benchmark-secret',
      );
    },
  );

  await finishBenchmarks(suite: 'core');
}

String _kb(int bytes) =>
    bytes >= 1024 ? '${(bytes / 1024).toStringAsFixed(1)}KB' : '${bytes}B';

/// Builds a host->client frame the same way the Rust daemon does, so the
/// decrypt benchmark exercises the real `SessionCipher.decrypt` path
/// (base64, MAC check, AAD reconstruction, sequence validation).
Future<EncryptedFrame> _hostToClientFrame(
  List<int> payload,
  int seq,
  SecretKey key,
  String hostId,
  String clientId,
) async {
  final aead = Chacha20.poly1305Aead();
  final nonce = List<int>.filled(12, 0);
  final seqBytes = _u64be(seq);
  for (var i = 0; i < 8; i++) {
    nonce[4 + i] = seqBytes[i];
  }
  final aad = <int>[
    ...utf8.encode('hippo-e2ee-v1'),
    ..._uuidBytes(hostId),
    ..._uuidBytes(clientId),
    ...utf8.encode('h2c'),
    ...seqBytes,
  ];
  final box = await aead.encrypt(
    payload,
    secretKey: key,
    nonce: nonce,
    aad: aad,
  );
  final combined = <int>[...box.cipherText, ...box.mac.bytes];
  return EncryptedFrame(seq: seq, ciphertextB64: base64Encode(combined));
}

List<int> _u64be(int value) {
  final out = List<int>.filled(8, 0);
  var v = value;
  for (var i = 7; i >= 0; i--) {
    out[i] = v & 0xff;
    v >>= 8;
  }
  return out;
}

List<int> _uuidBytes(String uuid) {
  final hex = uuid.replaceAll('-', '');
  return [
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ];
}
