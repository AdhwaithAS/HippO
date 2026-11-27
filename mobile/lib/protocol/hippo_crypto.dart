import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';

const List<int> _handshakeDomain = [
  0x68, 0x69, 0x70, 0x70, 0x6f, 0x2d, 0x68, 0x61, 0x6e,
  0x64, 0x73, 0x68, 0x61, 0x6b, 0x65, 0x2d, 0x76, 0x31,
]; // "hippo-handshake-v1"
final List<int> _infoC2H = utf8.encode('hippo-e2ee-v1-c2h');
final List<int> _infoH2C = utf8.encode('hippo-e2ee-v1-h2c');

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

  factory PairingBundle.fromUri(String uri) {
    const prefix = 'hippo://pair?d=';
    if (!uri.startsWith(prefix)) {
      throw const FormatException('Invalid Hippo pairing URI');
    }
    final raw = base64Decode(uri.substring(prefix.length).trim());
    final map = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
    return PairingBundle(
      version: map['version'] as int,
      hostId: map['host_id'] as String,
      hostName: map['host_name'] as String,
      hostEd25519Pk: map['host_ed25519_pk'] as String,
      directUrls: (map['direct_urls'] as List).cast<String>(),
      relayUrl: map['relay_url'] as String?,
      pairingSecret: map['pairing_secret'] as String,
      expiresAtUnix: map['expires_at_unix'] as int,
    );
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
        pairingSecret: map['pairing_secret'] as String,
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
  final SecretKey _c2hKey;
  final SecretKey _h2cKey;
  final Chacha20 _aead = Chacha20.poly1305Aead();
  int _sendSeq = 0;
  int _recvSeq = 0;

  SessionCipher(this._c2hKey, this._h2cKey);

  Future<EncryptedFrame> encrypt(List<int> plaintext) async {
    _sendSeq += 1;
    final nonce = _makeNonce(_sendSeq);
    final box = await _aead.encrypt(
      plaintext,
      secretKey: _c2hKey,
      nonce: nonce,
    );
    final combined = Uint8List(box.cipherText.length + box.mac.bytes.length)
      ..setAll(0, box.cipherText)
      ..setAll(box.cipherText.length, box.mac.bytes);
    return EncryptedFrame(
      seq: _sendSeq,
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
    final ct = raw.sublist(0, raw.length - 16);
    final mac = Mac(raw.sublist(raw.length - 16));
    final box = SecretBox(ct, nonce: _makeNonce(frame.seq), mac: mac);
    final pt = await _aead.decrypt(box, secretKey: _h2cKey);
    _recvSeq = frame.seq;
    return pt;
  }

  static List<int> _makeNonce(int seq) {
    final bd = ByteData(12);
    bd.setUint64(4, seq, Endian.big);
    return bd.buffer.asUint8List();
  }
}

class PendingClientHandshake {
  final String hostId;
  final String clientId;
  final SimplePublicKey hostEd25519Pk;
  final SimpleKeyPair clientEphKeyPair;
  final List<int> clientEphPkBytes;
  final List<int> clientNonce;

  PendingClientHandshake({
    required this.hostId,
    required this.clientId,
    required this.hostEd25519Pk,
    required this.clientEphKeyPair,
    required this.clientEphPkBytes,
    required this.clientNonce,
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

  final transcript = _handshakeInitTranscript(
    hostId: hostId,
    clientId: clientId,
    clientEphPk: ephPk.bytes,
    clientNonce: clientNonce,
  );
  final sig = await ed.sign(transcript, keyPair: clientEdKeyPair);

  final initJson = <String, dynamic>{
    'host_id': hostId,
    'client_id': clientId,
    'client_name': clientName,
    'client_ed25519_pk': base64Encode(clientEdPk.bytes),
    'client_ephemeral_x25519_pk': base64Encode(ephPk.bytes),
    'client_nonce_b64': base64Encode(clientNonce),
    'pairing_secret': pairingSecret,
    'signature_b64': base64Encode(sig.bytes),
  };

  final pending = PendingClientHandshake(
    hostId: hostId,
    clientId: clientId,
    hostEd25519Pk: SimplePublicKey(
      base64Decode(hostEd25519PkB64),
      type: KeyPairType.ed25519,
    ),
    clientEphKeyPair: ephKeyPair,
    clientEphPkBytes: ephPk.bytes,
    clientNonce: clientNonce,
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
      clientEphPk: pending.clientEphPkBytes,
      clientNonce: pending.clientNonce,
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
  return SessionCipher(c2h, h2c);
}

List<int> _handshakeInitTranscript({
  required String hostId,
  required String clientId,
  required List<int> clientEphPk,
  required List<int> clientNonce,
}) {
  return <int>[
    ..._handshakeDomain,
    ..._uuidBytes(hostId),
    ..._uuidBytes(clientId),
    ...clientEphPk,
    ...clientNonce,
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
