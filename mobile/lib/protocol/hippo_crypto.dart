import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';

const List<int> _handshakeDomain = [
  0x68, 0x69, 0x70, 0x70, 0x6f, 0x2d, 0x68, 0x61, 0x6e,
  0x64, 0x73, 0x68, 0x61, 0x6b, 0x65, 0x2d, 0x76, 0x31,
]; // "hippo-handshake-v1"
final List<int> _pairProofDomain = utf8.encode('hippo-pair-proof-v1');
final List<int> _relayClientDomain = utf8.encode('hippo-relay-client-v1');
final List<int> _e2eeAadDomain = utf8.encode('hippo-e2ee-v1');
final List<int> _dirC2H = utf8.encode('c2h');
final List<int> _dirH2C = utf8.encode('h2c');
final List<int> _infoC2H = utf8.encode('hippo-e2ee-v1-c2h');
final List<int> _infoH2C = utf8.encode('hippo-e2ee-v1-h2c');

bool _isValidWsUrl(String raw) {
  final t = raw.trim();
  return t.startsWith('ws://') || t.startsWith('wss://');
}

class PairingBundle {
  final int version;
  final String hostId;
  final String hostName;
  final String hostEd25519Pk;
  final List<String> directUrls;
  final String? relayUrl;
  final String pairingSecret;
  final int expiresAtUnix;

  PairingBundle({
    required this.version,
    required this.hostId,
    required this.hostName,
    required this.hostEd25519Pk,
    required this.directUrls,
    required this.relayUrl,
    required this.pairingSecret,
    required this.expiresAtUnix,
  });

  PairingBundle withoutPairingSecret() => PairingBundle(
        version: version,
        hostId: hostId,
        hostName: hostName,
        hostEd25519Pk: hostEd25519Pk,
        directUrls: directUrls,
        relayUrl: relayUrl,
        pairingSecret: '',
        expiresAtUnix: expiresAtUnix,
      );

  void validate() {
    if (version != 1) {
      throw const FormatException('Unsupported Hippo pairing version');
    }
    _uuidBytes(hostId);
    final pk = base64Decode(hostEd25519Pk);
    if (pk.length != 32) {
      throw const FormatException('Invalid host public key length');
    }
    for (final u in directUrls) {
      if (!_isValidWsUrl(u)) {
        throw FormatException('Invalid direct WebSocket URL: $u');
      }
    }
    if (relayUrl != null &&
        relayUrl!.trim().isNotEmpty &&
        !_isValidWsUrl(relayUrl!)) {
      throw FormatException('Invalid relay WebSocket URL: $relayUrl');
    }
  }

  factory PairingBundle.fromUri(String uri) {
    const prefix = 'hippo://pair?d=';
    final trimmed = uri.trim();
    if (!trimmed.startsWith(prefix)) {
      throw const FormatException('Invalid Hippo pairing URI');
    }
    final raw = base64Decode(trimmed.substring(prefix.length).trim());
    final map = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
    final bundle = PairingBundle(
      version: map['version'] as int,
      hostId: map['host_id'] as String,
      hostName: map['host_name'] as String,
      hostEd25519Pk: map['host_ed25519_pk'] as String,
      directUrls: (map['direct_urls'] as List).cast<String>(),
      relayUrl: map['relay_url'] as String?,
      pairingSecret: map['pairing_secret'] as String? ?? '',
      expiresAtUnix: map['expires_at_unix'] as int,
    );
    bundle.validate();
    return bundle;
  }

  Map<String, dynamic> toJson() => {
        'version': version,
        'host_id': hostId,
        'host_name': hostName,
        'host_ed25519_pk': hostEd25519Pk,
        'direct_urls': directUrls,
        'relay_url': relayUrl,
        'pairing_secret': pairingSecret,
        'expires_at_unix': expiresAtUnix,
      };

  factory PairingBundle.fromJson(Map<String, dynamic> map) => PairingBundle(
        version: map['version'] as int,
        hostId: map['host_id'] as String,
        hostName: map['host_name'] as String,
        hostEd25519Pk: map['host_ed25519_pk'] as String,
        directUrls: (map['direct_urls'] as List).cast<String>(),
        relayUrl: map['relay_url'] as String?,
        pairingSecret: map['pairing_secret'] as String? ?? '',
        expiresAtUnix: map['expires_at_unix'] as int,
      );
}

class EncryptedFrame {
  final int seq;
  final String ciphertextB64;

  EncryptedFrame({required this.seq, required this.ciphertextB64});

  Map<String, dynamic> toJson() => {
        'seq': seq,
        'ciphertext_b64': ciphertextB64,
      };

  factory EncryptedFrame.fromJson(Map<String, dynamic> map) => EncryptedFrame(
        seq: map['seq'] as int,
        ciphertextB64: map['ciphertext_b64'] as String,
      );
}

class SessionCipher {
  final List<int> _hostIdBytes;
  final List<int> _clientIdBytes;
  final SecretKey _c2hKey;
  final SecretKey _h2cKey;
  final Chacha20 _aead = Chacha20.poly1305Aead();
  int _sendSeq = 0;
  int _recvSeq = 0;

  SessionCipher(
    String hostId,
    String clientId,
    this._c2hKey,
    this._h2cKey,
  )   : _hostIdBytes = _uuidBytes(hostId),
        _clientIdBytes = _uuidBytes(clientId);

  Future<EncryptedFrame> encrypt(List<int> plaintext) async {
    _sendSeq += 1;
    final seq = _sendSeq;
    final nonce = _makeNonce(seq);
    final aad = _makeAad(_dirC2H, seq);
    final box = await _aead.encrypt(
      plaintext,
      secretKey: _c2hKey,
      nonce: nonce,
      aad: aad,
    );
    final combined = Uint8List(box.cipherText.length + box.mac.bytes.length)
      ..setAll(0, box.cipherText)
      ..setAll(box.cipherText.length, box.mac.bytes);
    return EncryptedFrame(
      seq: seq,
      ciphertextB64: base64Encode(combined),
    );
  }

  Future<List<int>> decrypt(EncryptedFrame frame) async {
    if (frame.seq <= _recvSeq) {
      throw StateError('Replay or out-of-order seq: ${frame.seq} <= $_recvSeq');
    }
    final raw = base64Decode(frame.ciphertextB64);
    if (raw.length < 16) {
      throw StateError('Ciphertext too short');
    }
    final ct = Uint8List.sublistView(raw, 0, raw.length - 16);
    final mac = Mac(Uint8List.sublistView(raw, raw.length - 16));
    final box = SecretBox(ct, nonce: _makeNonce(frame.seq), mac: mac);
    final aad = _makeAad(_dirH2C, frame.seq);
    final pt = await _aead.decrypt(box, secretKey: _h2cKey, aad: aad);
    _recvSeq = frame.seq;
    return pt;
  }

  List<int> _makeAad(List<int> dir, int seq) {
    return <int>[
      ..._e2eeAadDomain,
      ..._hostIdBytes,
      ..._clientIdBytes,
      ...dir,
      ..._u64be(seq),
    ];
  }

  static List<int> _makeNonce(int seq) {
    final out = Uint8List(12);
    out.setAll(4, _u64be(seq));
    return out;
  }
}

class PendingClientHandshake {
  final String hostId;
  final String clientId;
  final String clientName;
  final List<int> clientEdPkBytes;
  final SimplePublicKey hostEd25519Pk;
  final SimpleKeyPair clientEphKeyPair;
  final List<int> clientEphPkBytes;
  final List<int> clientNonce;
  final int timestampUnix;

  PendingClientHandshake({
    required this.hostId,
    required this.clientId,
    required this.clientName,
    required this.clientEdPkBytes,
    required this.hostEd25519Pk,
    required this.clientEphKeyPair,
    required this.clientEphPkBytes,
    required this.clientNonce,
    required this.timestampUnix,
  });
}

class ClientHandshakeResult {
  final Map<String, dynamic> initJson;
  final PendingClientHandshake pending;

  ClientHandshakeResult(this.initJson, this.pending);
}

Future<SimpleKeyPair> generateOrLoadEd25519KeyPair(String? seedB64) async {
  final ed = Ed25519();
  if (seedB64 != null && seedB64.isNotEmpty) {
    return ed.newKeyPairFromSeed(base64Decode(seedB64));
  }
  return ed.newKeyPair();
}

Future<String> signRelayClientAuth({
  required String hostId,
  required String clientId,
  required SimpleKeyPair clientEdKeyPair,
  required String nonceB64,
}) async {
  final nonce = base64Decode(nonceB64);
  if (nonce.length != 32) {
    throw const FormatException('Invalid relay challenge nonce length');
  }
  final msg = <int>[
    ..._relayClientDomain,
    ..._uuidBytes(hostId),
    ..._uuidBytes(clientId),
    ...nonce,
  ];
  final sig = await Ed25519().sign(msg, keyPair: clientEdKeyPair);
  return base64Encode(sig.bytes);
}

Future<ClientHandshakeResult> startClientHandshake({
  required String hostId,
  required String hostEd25519PkB64,
  required String clientId,
  required String clientName,
  required SimpleKeyPair clientEdKeyPair,
  String? pairingSecret,
}) async {
  final x25519 = X25519();
  final ed = Ed25519();

  final ephKeyPair = await x25519.newKeyPair();
  final ephPk = await ephKeyPair.extractPublicKey();
  final clientEdPk = await clientEdKeyPair.extractPublicKey();

  final rng = Random.secure();
  final clientNonce = List<int>.generate(16, (_) => rng.nextInt(256));
  final timestampUnix = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  final transcript = _handshakeInitTranscript(
    hostId: hostId,
    clientId: clientId,
    clientEdPk: clientEdPk.bytes,
    clientName: clientName,
    clientEphPk: ephPk.bytes,
    clientNonce: clientNonce,
    timestampUnix: timestampUnix,
  );
  final sig = await ed.sign(transcript, keyPair: clientEdKeyPair);

  String? pairingProofB64;
  if (pairingSecret != null && pairingSecret.isNotEmpty) {
    final hmac = Hmac.sha256();
    final mac = await hmac.calculateMac(
      <int>[..._pairProofDomain, ...transcript],
      secretKey: SecretKey(utf8.encode(pairingSecret)),
    );
    pairingProofB64 = base64Encode(mac.bytes);
  }

  final initJson = <String, dynamic>{
    'host_id': hostId,
    'client_id': clientId,
    'client_name': clientName,
    'client_ed25519_pk': base64Encode(clientEdPk.bytes),
    'client_ephemeral_x25519_pk': base64Encode(ephPk.bytes),
    'client_nonce_b64': base64Encode(clientNonce),
    'timestamp_unix': timestampUnix,
    'pairing_proof_b64': pairingProofB64,
    'signature_b64': base64Encode(sig.bytes),
  };

  final pending = PendingClientHandshake(
    hostId: hostId,
    clientId: clientId,
    clientName: clientName,
    clientEdPkBytes: clientEdPk.bytes,
    hostEd25519Pk: SimplePublicKey(
      base64Decode(hostEd25519PkB64),
      type: KeyPairType.ed25519,
    ),
    clientEphKeyPair: ephKeyPair,
    clientEphPkBytes: ephPk.bytes,
    clientNonce: clientNonce,
    timestampUnix: timestampUnix,
  );

  return ClientHandshakeResult(initJson, pending);
}

Future<SessionCipher> finishClientHandshake(
  PendingClientHandshake pending,
  Map<String, dynamic> ackJson,
) async {
  if (ackJson['host_id'] != pending.hostId ||
      ackJson['client_id'] != pending.clientId) {
    throw StateError('HandshakeAck host/client mismatch');
  }

  final hostEphBytes =
      base64Decode(ackJson['host_ephemeral_x25519_pk'] as String);
  final hostNonce = base64Decode(ackJson['host_nonce_b64'] as String);
  final sigBytes = base64Decode(ackJson['signature_b64'] as String);

  final transcript = <int>[
    ..._handshakeInitTranscript(
      hostId: pending.hostId,
      clientId: pending.clientId,
      clientEdPk: pending.clientEdPkBytes,
      clientName: pending.clientName,
      clientEphPk: pending.clientEphPkBytes,
      clientNonce: pending.clientNonce,
      timestampUnix: pending.timestampUnix,
    ),
    ...hostEphBytes,
    ...hostNonce,
  ];

  final ed = Ed25519();
  final ok = await ed.verify(
    transcript,
    signature: Signature(sigBytes, publicKey: pending.hostEd25519Pk),
  );
  if (!ok) {
    throw StateError('Invalid host signature in HandshakeAck');
  }

  final x25519 = X25519();
  final shared = await x25519.sharedSecretKey(
    keyPair: pending.clientEphKeyPair,
    remotePublicKey: SimplePublicKey(hostEphBytes, type: KeyPairType.x25519),
  );

  final salt = <int>[...pending.clientNonce, ...hostNonce];
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final c2h = await hkdf.deriveKey(
    secretKey: shared,
    nonce: salt,
    info: _infoC2H,
  );
  final h2c = await hkdf.deriveKey(
    secretKey: shared,
    nonce: salt,
    info: _infoH2C,
  );
  return SessionCipher(pending.hostId, pending.clientId, c2h, h2c);
}

List<int> _handshakeInitTranscript({
  required String hostId,
  required String clientId,
  required List<int> clientEdPk,
  required String clientName,
  required List<int> clientEphPk,
  required List<int> clientNonce,
  required int timestampUnix,
}) {
  final nameBytes = utf8.encode(clientName);
  return <int>[
    ..._handshakeDomain,
    ..._uuidBytes(hostId),
    ..._uuidBytes(clientId),
    ...clientEdPk,
    ..._u32be(nameBytes.length),
    ...nameBytes,
    ...clientEphPk,
    ...clientNonce,
    ..._u64be(timestampUnix),
  ];
}

List<int> _u32be(int v) => <int>[
      (v >> 24) & 0xff,
      (v >> 16) & 0xff,
      (v >> 8) & 0xff,
      v & 0xff,
    ];

List<int> _u64be(int v) {
  final hi = (v ~/ 0x100000000) & 0xffffffff;
  final lo = v & 0xffffffff;
  return <int>[
    (hi >> 24) & 0xff,
    (hi >> 16) & 0xff,
    (hi >> 8) & 0xff,
    hi & 0xff,
    (lo >> 24) & 0xff,
    (lo >> 16) & 0xff,
    (lo >> 8) & 0xff,
    lo & 0xff,
  ];
}

List<int> _uuidBytes(String uuid) {
  final hex = uuid.replaceAll('-', '');
  if (hex.length != 32) {
    throw FormatException('Invalid UUID: $uuid');
  }
  return List<int>.generate(
    16,
    (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16),
  );
}
