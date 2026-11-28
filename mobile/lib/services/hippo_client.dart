import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../protocol/hippo_crypto.dart';
import '../protocol/hippo_messages.dart';
import '../theme/hippo_theme.dart';
import 'device_services.dart';

abstract class KeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class SecureKeyValueStore implements KeyValueStore {
  final FlutterSecureStorage _storage = const FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

enum ConnectionMode { direct, relay }

enum ConnectionStatus { disconnected, connecting, connected, offline }

class DomainNotifier extends ChangeNotifier {
  void emit() => notifyListeners();
}

class PromptTurn {
  final String requestId;
  String? jobId;
  final String adapter;
  final String? model;
  final String prompt;
  final StringBuffer output = StringBuffer();
  final List<String> tools = [];
  String status;
  DateTime startedAt;
  DateTime? completedAt;

  PromptTurn({
    required this.requestId,
    this.jobId,
    required this.adapter,
    this.model,
    required this.prompt,
    this.status = 'running',
    DateTime? startedAt,
    this.completedAt,
  }) : startedAt = startedAt ?? DateTime.now();

  Duration? get duration {
    final end = completedAt;
    if (end == null) return null;
    final diff = end.difference(startedAt);
    return diff.isNegative ? Duration.zero : diff;
  }
}

class QueuedPrompt {
  final String id;
  String prompt;
  ApprovalMode mode;
  final bool includeIdeContext;
  String adapterId;
  String? model;

  QueuedPrompt({
    required this.id,
    required this.prompt,
    required this.mode,
    required this.includeIdeContext,
    required this.adapterId,
    this.model,
  });
}

class HippoClient extends ChangeNotifier {
  static const int _connectionBrokenNotifId = 5006;

  final KeyValueStore _kv;
  final ResetAlertScheduler _alerts;
  final BiometricGuard _biometrics;
  final bool _allowLoopback;
  final _uuid = const Uuid();
  bool _manualDisconnect = false;

  // Granular notifiers avoid rebuilding unrelated tabs on every streaming chunk.
  final DomainNotifier connectionNotifier = DomainNotifier();
  final DomainNotifier quotaNotifier = DomainNotifier();
  final DomainNotifier chatNotifier = DomainNotifier();
  final DomainNotifier codeNotifier = DomainNotifier();
  final DomainNotifier approvalsNotifier = DomainNotifier();

  ThemeMode themeMode = ThemeMode.system;
  HippoAccentTheme accentTheme = HippoAccentTheme.monochrome;
  bool requireBiometricApproval = true;
  bool quotaResetAlertsEnabled = true;
  bool persistentFiveHourNotificationEnabled = true;
  List<String> selectedNotificationQuotaProviders = [];

  PairingBundle? pairedHost;
  ConnectionMode mode = ConnectionMode.direct;
  ConnectionStatus status = ConnectionStatus.disconnected;
  String? statusMessage;

  List<WorkspaceInfo> workspaces = [];
  String? selectedWorkspaceId;
  List<AdapterInfo> adapters = [];
  String selectedAdapterId = 'agy';
  String? selectedModel;

  String? modelLabelFor(String adapterId, String? modelId) {
    if (modelId == null) return null;
    for (final a in adapters) {
      if (a.id == adapterId) {
        for (final m in a.models) {
          if (m.id == modelId) return m.label;
        }
      }
    }
    return modelId;
  }

  String? get selectedModelLabel =>
      modelLabelFor(selectedAdapterId, selectedModel);

  List<QuotaStatus> quotas = [];
  List<TreeEntry> currentEntries = [];
  String currentTreePath = '';
  FileSnapshot? openFile;
  String? currentDiff;

  String? activeJobId;
  int _lastSeenSeq = 0;
  String activeJobStatus = 'idle';
  String? activeConversationId;
  List<ConversationSummary> conversations = [];
  final List<PromptTurn> promptHistory = [];
  final List<QueuedPrompt> promptQueue = [];
  final List<PendingApproval> pendingApprovals = [];

  @visibleForTesting
  void Function(Map<String, dynamic>)? debugOnSendRpc;

  bool get isPromptBusy =>
      activeJobStatus == 'running' || activeJobStatus == 'waiting_approval';

  String? conversationRunningStatus(String conversationId) {
    if (activeConversationId == conversationId) {
      if (activeJobStatus == 'running' ||
          activeJobStatus == 'waiting_approval') {
        return activeJobStatus;
      }
      if (activeJobStatus == 'completed' ||
          activeJobStatus == 'cancelled' ||
          activeJobStatus == 'failed') {
        return null;
      }
    }
    for (final c in conversations) {
      if (c.id == conversationId &&
          (c.activeStatus == 'running' ||
              c.activeStatus == 'waiting_approval')) {
        return c.activeStatus;
      }
    }
    return null;
  }

  bool isConversationRunning(String conversationId) =>
      conversationRunningStatus(conversationId) != null;

  void _setLocalConversationStatus(
    String? conversationId,
    String? nextStatus,
  ) {
    if (conversationId == null || conversationId.isEmpty) return;
    var changed = false;
    conversations = [
      for (final conv in conversations)
        if (conv.id == conversationId)
          (() {
            changed = true;
            return conv.copyWith(
              activeStatus: nextStatus,
              clearActiveStatus: nextStatus == null,
            );
          })()
        else
          conv,
    ];
    if (changed) {
      _emitDomains(chat: true);
    }
  }

  WebSocketChannel? _channel;
  StreamSubscription? _sub;
  Timer? _handshakeTimer;
  Timer? _streamNotifyTimer;
  SessionCipher? _cipher;
  PendingClientHandshake? _pendingHandshake;
  Map<String, dynamic>? _pendingRelayInitJson;
  String? _clientId;
  SimpleKeyPair? _clientKeyPair;
  bool _isRelay = false;
  Future<void> _sendChain = Future<void>.value();
  String? _lastFiveHourSig;

  HippoClient({
    KeyValueStore? store,
    ResetAlertScheduler? alerts,
    BiometricGuard? biometrics,
    bool allowLoopback = false,
  })  : _kv = store ?? SecureKeyValueStore(),
        _alerts = alerts ?? LocalResetAlertScheduler(),
        _biometrics = biometrics ?? LocalBiometricGuard(),
        _allowLoopback = allowLoopback;

  @override
  void dispose() {
    _handshakeTimer?.cancel();
    _streamNotifyTimer?.cancel();
    connectionNotifier.dispose();
    quotaNotifier.dispose();
    chatNotifier.dispose();
    codeNotifier.dispose();
    approvalsNotifier.dispose();
    super.dispose();
  }

  void _emitDomains({
    bool connection = false,
    bool quota = false,
    bool chat = false,
    bool code = false,
    bool approvals = false,
  }) {
    if (connection) connectionNotifier.emit();
    if (quota) quotaNotifier.emit();
    if (chat) chatNotifier.emit();
    if (code) codeNotifier.emit();
    if (approvals) approvalsNotifier.emit();
    notifyListeners();
  }

  void _scheduleStreamChatNotify() {
    if (_streamNotifyTimer?.isActive ?? false) return;
    _streamNotifyTimer = Timer(const Duration(milliseconds: 50), () {
      _emitDomains(chat: true);
    });
  }

  Future<void> init() async {
    await _alerts.init();

    final savedTheme = await _kv.read('hippo_theme_mode');
    themeMode = switch (savedTheme) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    accentTheme = HippoAccentTheme.fromKey(await _kv.read('hippo_accent'));
    requireBiometricApproval =
        (await _kv.read('hippo_biometric_approval')) != 'false';
    quotaResetAlertsEnabled = (await _kv.read('hippo_reset_alerts')) != 'false';
    persistentFiveHourNotificationEnabled =
        (await _kv.read('hippo_5h_live_notification')) != 'false';
    final savedNotifProviders = await _kv.read('hippo_5h_notif_providers');
    if (savedNotifProviders != null && savedNotifProviders.isNotEmpty) {
      try {
        selectedNotificationQuotaProviders =
            (jsonDecode(savedNotifProviders) as List)
                .map((e) => e.toString())
                .take(2)
                .toList();
      } catch (_) {
        selectedNotificationQuotaProviders = [];
      }
    }

    _clientId = await _kv.read('hippo_client_id');
    if (_clientId == null) {
      _clientId = _uuid.v4();
      await _kv.write('hippo_client_id', _clientId!);
    }
    var seedB64 = await _kv.read('hippo_client_ed25519_seed');
    if (seedB64 == null) {
      final kp = await Ed25519().newKeyPair();
      final seed = await kp.extractPrivateKeyBytes();
      seedB64 = base64Encode(seed);
      await _kv.write('hippo_client_ed25519_seed', seedB64);
      _clientKeyPair = kp;
    } else {
      _clientKeyPair = await generateOrLoadEd25519KeyPair(seedB64);
    }

    final savedHost = await _kv.read('hippo_paired_host');
    if (savedHost != null) {
      pairedHost = PairingBundle.fromJson(
        jsonDecode(savedHost) as Map<String, dynamic>,
      );
      if (pairedHost!.directUrls.isEmpty && pairedHost!.relayUrl != null) {
        mode = ConnectionMode.relay;
      }
    }
    _emitDomains(connection: true);
  }

  Future<void> setThemeMode(ThemeMode next) async {
    themeMode = next;
    await _kv.write('hippo_theme_mode', next.name);
    _emitDomains(connection: true);
  }

  Future<void> setAccentTheme(HippoAccentTheme next) async {
    accentTheme = next;
    await _kv.write('hippo_accent', next.name);
    _emitDomains(connection: true);
  }

  Future<void> setBiometricApproval(bool enabled) async {
    requireBiometricApproval = enabled;
    await _kv.write('hippo_biometric_approval', enabled.toString());
    _emitDomains(connection: true);
  }

  Future<void> setResetAlerts(bool enabled) async {
    quotaResetAlertsEnabled = enabled;
    await _kv.write('hippo_reset_alerts', enabled.toString());
    _emitDomains(connection: true);
    if (enabled) {
      await _alerts.ensurePermissions();
      for (final q in quotas) {
        if (q.resetAt != null) {
          await _alerts.scheduleResetAlert(
            provider: q.provider,
            displayName: q.displayName,
            resetAt: q.resetAt!,
          );
        }
      }
    }
  }

  Future<void> setPersistentFiveHourNotification(bool enabled) async {
    persistentFiveHourNotificationEnabled = enabled;
    await _kv.write('hippo_5h_live_notification', enabled.toString());
    _emitDomains(connection: true);
    if (enabled) {
      await _alerts.ensurePermissions();
    }
    await syncFiveHourNotification();
  }

  Future<void> pairFromUri(String uri) async {
    final bundle = PairingBundle.fromUri(uri);
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (bundle.expiresAtUnix < nowSec) {
      throw StateError('Pairing QR code has expired');
    }
    pairedHost = bundle;
    await _kv.write('hippo_paired_host', jsonEncode(bundle.toJson()));
    mode = bundle.directUrls.isNotEmpty
        ? ConnectionMode.direct
        : ConnectionMode.relay;
    _emitDomains(connection: true);
    await connect(pairingSecret: bundle.pairingSecret);
  }

  Future<void> unpair() async {
    await disconnect();
    await _kv.delete('hippo_paired_host');
    pairedHost = null;
    statusMessage = null;
    workspaces = [];
    selectedWorkspaceId = null;
    quotas = [];
    currentEntries = [];
    currentTreePath = '';
    openFile = null;
    currentDiff = null;
    activeJobId = null;
    _lastSeenSeq = 0;
    activeConversationId = null;
    conversations = [];
    promptHistory.clear();
    promptQueue.clear();
    pendingApprovals.clear();
    activeJobStatus = 'idle';
    _lastFiveHourSig = null;
    await _alerts.clearPersistentFiveHourQuota();
    await _alerts.clearEventNotification(_connectionBrokenNotifId);
    _emitDomains(
      connection: true,
      quota: true,
      chat: true,
      code: true,
      approvals: true,
    );
  }

  Future<void> switchMode(ConnectionMode next) async {
    mode = next;
    _emitDomains(connection: true);
    if (pairedHost != null) {
      await connect();
    }
  }

  static bool isLoopbackUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    final host = uri?.host.toLowerCase() ?? '';
    return host == '127.0.0.1' || host == 'localhost' || host == '::1';
  }

  Future<void> updateHostEndpoints({
    required List<String> directUrls,
    String? relayUrl,
  }) async {
    final host = pairedHost;
    if (host == null) return;
    final cleanedDirect = directUrls
        .map((u) => u.trim())
        .where((u) =>
            u.isNotEmpty &&
            !isLoopbackUrl(u) &&
            (u.startsWith('ws://') || u.startsWith('wss://')))
        .toList();
    final rawRelay = relayUrl?.trim();
    final cleanedRelay = (rawRelay != null &&
            rawRelay.isNotEmpty &&
            (rawRelay.startsWith('ws://') || rawRelay.startsWith('wss://')))
        ? rawRelay
        : null;
    final updated = PairingBundle(
      version: host.version,
      hostId: host.hostId,
      hostName: host.hostName,
      hostEd25519Pk: host.hostEd25519Pk,
      directUrls: cleanedDirect,
      relayUrl: cleanedRelay,
      pairingSecret: host.pairingSecret,
      expiresAtUnix: host.expiresAtUnix,
    );
    pairedHost = updated;
    await _kv.write('hippo_paired_host', jsonEncode(updated.toJson()));
    if (cleanedDirect.isEmpty && cleanedRelay != null) {
      mode = ConnectionMode.relay;
    }
    _emitDomains(connection: true);
    await connect();
  }

  Future<({WebSocketChannel? ws, Object? lastError})> _connectFirstDirect(
    List<String> urls,
  ) async {
    if (urls.isEmpty) return (ws: null, lastError: null);
    final completer = Completer<WebSocketChannel?>();
    var remaining = urls.length;
    Object? lastError;

    for (final rawUrl in urls) {
      final isTls = rawUrl.trim().toLowerCase().startsWith('wss://');
      final timeout = Duration(seconds: isTls ? 8 : 3);
      () async {
        WebSocketChannel? ch;
        try {
          debugPrint('HippoClient: dialing $rawUrl');
          ch = WebSocketChannel.connect(Uri.parse(rawUrl));
          // Prevent unhandled async errors if timeout or another route wins first.
          unawaited(ch.ready.catchError((_) {}));
          await ch.ready.timeout(timeout);
          if (!completer.isCompleted) {
            debugPrint('HippoClient: connected $rawUrl');
            completer.complete(ch);
            return;
          }
        } catch (e) {
          debugPrint('HippoClient: dial failed $rawUrl ($e)');
          lastError = e;
        }
        if (ch != null) {
          unawaited(ch.sink.close().catchError((_) {}));
        }
        remaining -= 1;
        if (remaining == 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }();
    }

    final winner = await completer.future;
    return (ws: winner, lastError: lastError);
  }

  Future<void> connect({String? pairingSecret}) async {
    final host = pairedHost;
    if (host == null || _clientId == null || _clientKeyPair == null) return;

    await disconnect();
    _manualDisconnect = false;
    status = ConnectionStatus.connecting;
    statusMessage = null;
    _emitDomains(connection: true);

    final nonLoopbackDirect = host.directUrls
        .where(
          (u) =>
              u.trim().isNotEmpty && (_allowLoopback || !isLoopbackUrl(u)),
        )
        .toList();
    final hasRelay = host.relayUrl != null && host.relayUrl!.trim().isNotEmpty;
    final preferRelay =
        mode == ConnectionMode.relay || nonLoopbackDirect.isEmpty;

    if (nonLoopbackDirect.isEmpty && !hasRelay) {
      status = ConnectionStatus.offline;
      quotas = [];
      adapters = [];
      statusMessage =
          'No reachable remote/LAN or relay endpoint configured. Add a LAN/Tailscale or Relay URL in Settings.';
      _emitDomains(connection: true, quota: true, chat: true);
      return;
    }

    WebSocketChannel? connectedWs;
    bool connectedViaRelay = false;
    Object? lastError;

    if (!preferRelay && nonLoopbackDirect.isNotEmpty) {
      statusMessage = nonLoopbackDirect.length == 1
          ? 'Connecting to ${nonLoopbackDirect.first}...'
          : 'Connecting to workstation (${nonLoopbackDirect.length} routes)...';
      _emitDomains(connection: true);
      final directRes = await _connectFirstDirect(nonLoopbackDirect);
      connectedWs = directRes.ws;
      lastError = directRes.lastError;
    }

    if (connectedWs == null && hasRelay) {
      final relayUrl = host.relayUrl!.trim();
      statusMessage = 'Connecting via relay...';
      _emitDomains(connection: true);
      try {
        final ws = WebSocketChannel.connect(Uri.parse(relayUrl));
        unawaited(ws.ready.catchError((_) {}));
        await ws.ready.timeout(const Duration(seconds: 8));
        connectedWs = ws;
        connectedViaRelay = true;
      } catch (e) {
        lastError = e;
      }
    }

    _isRelay = connectedViaRelay;

    if (connectedWs == null) {
      final tried = [
        if (!preferRelay) ...nonLoopbackDirect,
        if (hasRelay) host.relayUrl!.trim(),
      ];
      status = ConnectionStatus.offline;
      quotas = [];
      adapters = [];
      statusMessage = 'Cannot reach host (${tried.join(', ')}): $lastError';
      _notifyConnectionBroken('Could not reach host');
      _emitDomains(connection: true, quota: true, chat: true);
      return;
    }

    _channel = connectedWs;
    try {
      final effectiveSecret = (pairingSecret ?? host.pairingSecret).trim();
      final hs = await startClientHandshake(
        hostId: host.hostId,
        hostEd25519PkB64: host.hostEd25519Pk,
        clientId: _clientId!,
        clientName: 'Hippo Flutter',
        clientEdKeyPair: _clientKeyPair!,
        pairingSecret: effectiveSecret.isEmpty ? null : effectiveSecret,
      );
      _pendingHandshake = hs.pending;
      _pendingRelayInitJson = _isRelay ? hs.initJson : null;

      _handshakeTimer?.cancel();
      _handshakeTimer = Timer(const Duration(seconds: 10), () {
        if (_pendingHandshake != null &&
            status == ConnectionStatus.connecting) {
          _notifyConnectionBroken('Handshake timed out');
          _closeTransportOnly();
          status = ConnectionStatus.offline;
          statusMessage = 'Handshake timed out waiting for desktop response';
          _emitDomains(connection: true);
        }
      });

      _sub = connectedWs.stream.listen(
        _onRawMessage,
        onError: (e) {
          debugPrint('HippoClient: socket error ($e)');
          _handshakeTimer?.cancel();
          status = ConnectionStatus.offline;
          statusMessage = e.toString();
          _notifyConnectionBroken('Connection error: $e');
          _emitDomains(connection: true);
        },
        onDone: () {
          debugPrint('HippoClient: socket closed (status=$status, msg=$statusMessage)');
          _handshakeTimer?.cancel();
          if (status == ConnectionStatus.connected ||
              status == ConnectionStatus.connecting) {
            status = ConnectionStatus.disconnected;
            statusMessage ??= 'Connection closed';
            _notifyConnectionBroken('Workstation connection lost');
            _emitDomains(connection: true);
          }
        },
      );

      if (!_isRelay) {
        connectedWs.sink.add(
          jsonEncode({'kind': 'handshake_init', ...hs.initJson}),
        );
      }
    } catch (e) {
      _handshakeTimer?.cancel();
      status = ConnectionStatus.offline;
      statusMessage = 'Connect failed: $e';
      _notifyConnectionBroken('Connection failed: $e');
      _emitDomains(connection: true);
    }
  }

  void _notifyConnectionBroken(String reason) {
    if (_manualDisconnect || pairedHost == null) return;
    final hostName = pairedHost?.hostName ?? 'workstation';
    _alerts.showEventNotification(
      id: _connectionBrokenNotifId,
      title: 'Disconnected from $hostName',
      body: '$reason. Tap to reconnect.',
    );
  }

  Future<void> _closeTransportOnly() async {
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    _streamNotifyTimer?.cancel();
    _streamNotifyTimer = null;
    await _sub?.cancel();
    _sub = null;
    await _channel?.sink.close();
    _channel = null;
    _cipher = null;
    _pendingHandshake = null;
    _pendingRelayInitJson = null;
    _sendChain = Future<void>.value();
    quotas = [];
    adapters = [];
    status = ConnectionStatus.disconnected;
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    await _closeTransportOnly();
    _emitDomains(connection: true, quota: true, chat: true);
  }

  Future<void> _onRawMessage(dynamic raw) async {
    if (raw is! String) return;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;

      if (_isRelay) {
        final type = map['type'] as String?;
        if (type == 'challenge') {
          final nonceB64 = map['nonce_b64'] as String?;
          final host = pairedHost;
          final ch = _channel;
          final kp = _clientKeyPair;
          final initJson = _pendingRelayInitJson;
          if (nonceB64 != null &&
              host != null &&
              ch != null &&
              kp != null &&
              _clientId != null) {
            final clientPkBytes = (await kp.extractPublicKey()).bytes;
            final sigB64 = await signRelayClientAuth(
              hostId: host.hostId,
              clientId: _clientId!,
              clientEdKeyPair: kp,
              nonceB64: nonceB64,
            );
            ch.sink.add(
              jsonEncode({
                'type': 'register_client',
                'host_id': host.hostId,
                'client_id': _clientId!,
                'client_ed25519_pk': base64Encode(clientPkBytes),
                'signature_b64': sigB64,
              }),
            );
            if (initJson != null) {
              _pendingRelayInitJson = null;
              ch.sink.add(
                jsonEncode({
                  'type': 'route',
                  'host_id': host.hostId,
                  'client_id': _clientId!,
                  'kind': 'handshake_init',
                  'payload_json': jsonEncode(initJson),
                }),
              );
            }
          }
          return;
        }
        if (type == 'peer_offline') {
          _handshakeTimer?.cancel();
          status = ConnectionStatus.offline;
          statusMessage = 'Desktop host offline on relay';
          _notifyConnectionBroken('Desktop host went offline on relay');
          _emitDomains(connection: true);
          return;
        }
        if (type == 'route') {
          final kind = map['kind'] as String?;
          final inner =
              jsonDecode(map['payload_json'] as String) as Map<String, dynamic>;
          if (kind == 'handshake_ack' && _pendingHandshake != null) {
            _cipher = await finishClientHandshake(_pendingHandshake!, inner);
            _pendingHandshake = null;
            _handshakeTimer?.cancel();
            await _onSessionReady();
          } else if (kind == 'encrypted_frame' && _cipher != null) {
            try {
              await _decryptAndDispatch(EncryptedFrame.fromJson(inner));
            } catch (_) {
              // Ignore malformed or spoofed relay frames without breaking active session.
            }
          }
        }
        return;
      }

      final kind = map['kind'] as String?;
      if (kind == 'handshake_ack' && _pendingHandshake != null) {
        _cipher = await finishClientHandshake(_pendingHandshake!, map);
        _pendingHandshake = null;
        _handshakeTimer?.cancel();
        await _onSessionReady();
      } else if (kind == 'rejected') {
        _handshakeTimer?.cancel();
        status = ConnectionStatus.disconnected;
        statusMessage = 'Rejected: ${map['reason']}';
        _notifyConnectionBroken('Connection rejected: ${map['reason']}');
        _emitDomains(connection: true);
      } else if (kind == 'frame' && _cipher != null) {
        await _decryptAndDispatch(EncryptedFrame.fromJson(map));
      }
    } catch (e) {
      _handshakeTimer?.cancel();
      status = ConnectionStatus.offline;
      statusMessage = 'Handshake/protocol error: $e';
      _notifyConnectionBroken('Protocol error: $e');
      _emitDomains(connection: true);
    }
  }

  Future<void> _onSessionReady() async {
    status = ConnectionStatus.connected;
    statusMessage = null;
    if (pairedHost != null && pairedHost!.pairingSecret.isNotEmpty) {
      pairedHost = pairedHost!.withoutPairingSecret();
      await _kv.write('hippo_paired_host', jsonEncode(pairedHost!.toJson()));
    }
    await _alerts.clearEventNotification(_connectionBrokenNotifId);
    _emitDomains(connection: true);
    await Future.wait([
      sendRpc({'type': 'list_workspaces'}),
      sendRpc({'type': 'list_adapters'}),
      sendRpc({'type': 'get_quotas'}),
      if (selectedWorkspaceId != null) loadConversations(),
      if (activeJobId != null)
        sendRpc({
          'type': 'resume_job',
          'job_id': activeJobId,
          'last_seen_seq': _lastSeenSeq,
        }),
    ]);
  }

  Future<void> sendRpc(Map<String, dynamic> msg) {
    // Serialize encryption + WebSocket write to guarantee monotonic send_seq ordering.
    final next = _sendChain.then((_) => _sendRpcSerialized(msg));
    _sendChain = next.catchError((_) {});
    return next;
  }

  Future<void> _sendRpcSerialized(Map<String, dynamic> msg) async {
    debugOnSendRpc?.call(msg);
    final c = _cipher;
    final ch = _channel;
    final host = pairedHost;
    if (c == null || ch == null || host == null) return;

    final frame = await c.encrypt(utf8.encode(jsonEncode(msg)));
    if (_isRelay) {
      ch.sink.add(
        jsonEncode({
          'type': 'route',
          'host_id': host.hostId,
          'client_id': _clientId!,
          'kind': 'encrypted_frame',
          'payload_json': jsonEncode(frame.toJson()),
        }),
      );
    } else {
      ch.sink.add(jsonEncode({'kind': 'frame', ...frame.toJson()}));
    }
  }

  Future<void> _decryptAndDispatch(EncryptedFrame frame) async {
    final pt = await _cipher!.decrypt(frame);
    final Map<String, dynamic> msg;
    if (pt.length > 32768) {
      msg = await Isolate.run(
        () => jsonDecode(utf8.decode(pt)) as Map<String, dynamic>,
      );
    } else {
      msg = jsonDecode(utf8.decode(pt)) as Map<String, dynamic>;
    }
    await _handleDecodedMessage(msg);
  }

  @visibleForTesting
  Future<void> handleServerMessageForTest(Map<String, dynamic> msg) =>
      _handleDecodedMessage(msg);

  Future<void> _handleDecodedMessage(Map<String, dynamic> msg) async {
    switch (msg['type'] as String?) {
      case 'workspaces_list':
        workspaces = (msg['workspaces'] as List)
            .map((e) => WorkspaceInfo.fromJson(e as Map<String, dynamic>))
            .toList();
        if (selectedWorkspaceId == null && workspaces.isNotEmpty) {
          selectedWorkspaceId = workspaces.first.id;
          unawaited(loadTree(''));
          unawaited(loadConversations());
        }
        _emitDomains(connection: true);
        break;
      case 'adapters_list':
        adapters = (msg['adapters'] as List)
            .map((e) => AdapterInfo.fromJson(e as Map<String, dynamic>))
            .toList();
        final firstAvailable = adapters.where((a) => a.available).firstOrNull;
        if (firstAvailable != null) {
          selectedAdapterId = firstAvailable.id;
        }
        _emitDomains(chat: true);
        break;
      case 'quotas_snapshot':
        quotas = (msg['quotas'] as List)
            .map((e) => QuotaStatus.fromJson(e as Map<String, dynamic>))
            .toList();
        _emitDomains(quota: true);
        if (quotaResetAlertsEnabled) {
          unawaited(
            Future.wait([
              for (final q in quotas)
                if (q.resetAt != null)
                  _alerts.scheduleResetAlert(
                    provider: q.provider,
                    displayName: q.displayName,
                    resetAt: q.resetAt!,
                  ),
            ]),
          );
        }
        unawaited(syncFiveHourNotification());
        break;
      case 'tree_listing':
        currentTreePath = msg['path'] as String? ?? '';
        currentEntries = (msg['entries'] as List)
            .map((e) => TreeEntry.fromJson(e as Map<String, dynamic>))
            .toList();
        _emitDomains(code: true);
        break;
      case 'file_content':
        openFile = FileSnapshot(
          workspaceId: msg['workspace_id'] as String,
          path: msg['path'] as String,
          content: msg['content'] as String,
          sha256: msg['sha256'] as String,
          dirtyInIde: msg['dirty_in_ide'] as bool? ?? false,
          truncated: msg['truncated'] as bool? ?? false,
        );
        _emitDomains(code: true);
        break;
      case 'file_write_result':
        if (openFile != null && openFile!.path == msg['path']) {
          openFile = FileSnapshot(
            workspaceId: openFile!.workspaceId,
            path: openFile!.path,
            content: openFile!.content,
            sha256: msg['new_sha256'] as String,
            dirtyInIde: false,
            truncated: openFile!.truncated,
          );
          statusMessage = 'Saved ${openFile!.path}';
        }
        _emitDomains(connection: true, code: true);
        break;
      case 'diff_result':
        currentDiff = msg['diff'] as String? ?? '';
        _emitDomains(code: true);
        break;
      case 'job_accepted':
        activeJobId = msg['job_id'] as String;
        final acceptedConvId = msg['conversation_id'] as String?;
        if (acceptedConvId != null && acceptedConvId.isNotEmpty) {
          activeConversationId = acceptedConvId;
          _setLocalConversationStatus(acceptedConvId, 'running');
        }
        _lastSeenSeq = 0;
        activeJobStatus = 'running';
        final reqId = msg['request_id'] as String?;
        for (final t in promptHistory.reversed) {
          if (t.requestId == reqId) {
            t.jobId = activeJobId;
            break;
          }
        }
        unawaited(loadConversations());
        _emitDomains(chat: true);
        break;
      case 'conversations_list':
        if (msg['workspace_id'] == selectedWorkspaceId) {
          conversations = (msg['conversations'] as List)
              .map(
                (e) => ConversationSummary.fromJson(e as Map<String, dynamic>),
              )
              .toList();
        }
        _emitDomains(chat: true);
        break;
      case 'conversation_loaded':
        activeConversationId = msg['conversation_id'] as String?;
        final loadedAdapter = msg['adapter'] as String?;
        if (loadedAdapter != null && loadedAdapter.isNotEmpty) {
          selectedAdapterId = loadedAdapter;
        }
        final turns = (msg['turns'] as List)
            .map((e) => ConversationTurn.fromJson(e as Map<String, dynamic>))
            .toList();
        promptHistory
          ..clear()
          ..addAll(
            turns.map((t) {
              final pt = PromptTurn(
                requestId: t.jobId,
                jobId: t.jobId,
                adapter: t.adapter,
                prompt: t.prompt,
                status: t.status,
                startedAt: t.startedAt,
                completedAt: t.completedAt,
              );
              pt.output.write(t.output);
              pt.tools.addAll(t.tools);
              return pt;
            }),
          );
        activeJobStatus = turns.isNotEmpty ? turns.last.status : 'idle';
        activeJobId =
            (turns.isNotEmpty &&
                    (turns.last.status == 'running' ||
                        turns.last.status == 'waiting_approval'))
                ? turns.last.jobId
                : null;
        _emitDomains(chat: true);
        break;
      case 'job_event_envelope':
        final seq = msg['seq'] as int? ?? 0;
        if (seq > _lastSeenSeq) {
          _lastSeenSeq = seq;
          final ev = msg['event'] as Map<String, dynamic>;
          final tsRaw = msg['timestamp'];
          final parsedTs = tsRaw is String && tsRaw.isNotEmpty
              ? DateTime.tryParse(tsRaw)?.toLocal()
              : null;
          _handleJobEvent(
            msg['job_id'] as String,
            ev,
            eventTimestamp: parsedTs,
          );
        }
        break;
      case 'session_reset':
        activeConversationId = null;
        promptHistory.clear();
        activeJobId = null;
        _lastSeenSeq = 0;
        activeJobStatus = 'idle';
        if (statusMessage == 'Started a new chat') {
          statusMessage = null;
        }
        _emitDomains(connection: true, chat: true);
        break;
      case 'error':
        statusMessage = '${msg['code']}: ${msg['message']}';
        if (activeJobId == null &&
            promptHistory.isNotEmpty &&
            promptHistory.last.status == 'running') {
          promptHistory.last.status = 'failed';
          promptHistory.last.completedAt ??= DateTime.now();
          activeJobStatus = 'failed';
        }
        _emitDomains(connection: true, chat: true);
        break;
    }
  }

  PromptTurn? _turnForJob(String jobId) {
    for (final t in promptHistory.reversed) {
      if (t.jobId == jobId) return t;
    }
    return promptHistory.isNotEmpty ? promptHistory.last : null;
  }

  void _handleJobEvent(
    String jobId,
    Map<String, dynamic> ev, {
    DateTime? eventTimestamp,
  }) {
    final turn = _turnForJob(jobId);
    switch (ev['kind'] as String?) {
      case 'output_chunk':
        final text = ev['text'] as String? ?? '';
        turn?.output.write(text);
        _scheduleStreamChatNotify();
        break;
      case 'tool_use':
        final toolName = ev['tool_name'] as String? ?? 'tool';
        turn?.tools.add(toolName);
        _streamNotifyTimer?.cancel();
        _emitDomains(chat: true);
        break;
      case 'approval_required':
        final title = ev['title'] as String;
        pendingApprovals.add(
          PendingApproval(
            approvalId: ev['approval_id'] as String,
            jobId: jobId,
            title: title,
            commandOrDiff: ev['command_or_diff'] as String,
          ),
        );
        turn?.output.writeln('\n[Approval Required] $title');
        _alerts.showEventNotification(
          id: (ev['approval_id'] as String).hashCode,
          title: 'Approval required',
          body: title,
        );
        _streamNotifyTimer?.cancel();
        _emitDomains(chat: true, approvals: true);
        break;
      case 'status_changed':
        final st = ev['status'] as String? ?? activeJobStatus;
        activeJobStatus = st;
        turn?.status = st;
        if (st == 'completed' || st == 'cancelled' || st == 'failed') {
          turn?.completedAt ??= eventTimestamp ?? DateTime.now();
          _setLocalConversationStatus(activeConversationId, null);
          if (st == 'completed' && promptQueue.isNotEmpty) {
            unawaited(dispatchNextQueuedPrompt());
          }
        } else if (st == 'running' || st == 'waiting_approval') {
          _setLocalConversationStatus(activeConversationId, st);
        }
        _streamNotifyTimer?.cancel();
        _emitDomains(chat: true);
        break;
      case 'completed':
        final exitCode = ev['exit_code'];
        turn?.completedAt ??= eventTimestamp ?? DateTime.now();
        if (turn != null && turn.output.isEmpty && exitCode != 0) {
          turn.output.writeln('Process exited with code $exitCode.');
        }
        _alerts.showEventNotification(
          id: jobId.hashCode,
          title: '${turn?.adapter ?? 'AI'} finished',
          body: exitCode == 0
              ? 'Task completed.'
              : 'Exited with code $exitCode.',
        );
        unawaited(sendRpc({'type': 'get_quotas'}));
        unawaited(loadConversations());
        _streamNotifyTimer?.cancel();
        _emitDomains(chat: true);
        break;
      case 'error':
        final msg = ev['message'] as String? ?? 'unknown error';
        turn?.output.writeln('\n[Error] $msg');
        _alerts.showEventNotification(
          id: jobId.hashCode,
          title: '${turn?.adapter ?? 'AI'} error',
          body: msg,
        );
        _streamNotifyTimer?.cancel();
        _emitDomains(chat: true);
        break;
    }
  }

  Future<void> selectWorkspace(String workspaceId) async {
    if (selectedWorkspaceId == workspaceId) return;
    selectedWorkspaceId = workspaceId;
    activeConversationId = null;
    activeJobId = null;
    _lastSeenSeq = 0;
    promptHistory.clear();
    promptQueue.clear();
    conversations = [];
    activeJobStatus = 'idle';
    _emitDomains(connection: true, chat: true, code: true);
    await Future.wait([loadTree(''), loadConversations()]);
  }

  Future<void> loadConversations() async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    await sendRpc({'type': 'list_conversations', 'workspace_id': wsId});
  }

  Future<void> loadConversation(String conversationId) async {
    activeJobId = null;
    _lastSeenSeq = 0;
    activeJobStatus = 'idle';
    promptQueue.clear();
    await sendRpc({
      'type': 'load_conversation',
      'conversation_id': conversationId,
    });
  }

  Future<void> renameConversation(String conversationId, String title) async {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    conversations = [
      for (final conv in conversations)
        if (conv.id == conversationId)
          conv.copyWith(title: trimmed)
        else
          conv,
    ];
    _emitDomains(chat: true);
    await sendRpc({
      'type': 'rename_conversation',
      'conversation_id': conversationId,
      'title': trimmed,
    });
  }

  Future<void> deleteConversation(String conversationId) async {
    conversations =
        conversations.where((conv) => conv.id != conversationId).toList();
    if (activeConversationId == conversationId) {
      activeConversationId = null;
      activeJobId = null;
      _lastSeenSeq = 0;
      promptHistory.clear();
      promptQueue.clear();
      activeJobStatus = 'idle';
    }
    _emitDomains(chat: true);
    await sendRpc({
      'type': 'delete_conversation',
      'conversation_id': conversationId,
    });
  }

  Future<void> startNewChat() async {
    activeConversationId = null;
    activeJobId = null;
    _lastSeenSeq = 0;
    promptHistory.clear();
    promptQueue.clear();
    activeJobStatus = 'idle';
    if (statusMessage == 'Started a new chat') {
      statusMessage = null;
    }
    _emitDomains(chat: true);
    await resetSession();
  }

  QueuedPrompt enqueuePrompt({
    required String prompt,
    required ApprovalMode mode,
    required bool includeIdeContext,
    String? adapterId,
    String? model,
  }) {
    final item = QueuedPrompt(
      id: _uuid.v4(),
      prompt: prompt.trim(),
      mode: mode,
      includeIdeContext: includeIdeContext,
      adapterId: adapterId ?? selectedAdapterId,
      model: model,
    );
    promptQueue.add(item);
    _emitDomains(chat: true);
    return item;
  }

  void updateQueuedPrompt(
    String id, {
    String? prompt,
    ApprovalMode? mode,
  }) {
    for (final item in promptQueue) {
      if (item.id == id) {
        if (prompt != null && prompt.trim().isNotEmpty) {
          item.prompt = prompt.trim();
        }
        if (mode != null) {
          item.mode = mode;
        }
        _emitDomains(chat: true);
        return;
      }
    }
  }

  void updateQueuedPromptModel(String id, String? modelId) {
    for (final item in promptQueue) {
      if (item.id == id) {
        item.model = modelId;
        _emitDomains(chat: true);
        return;
      }
    }
  }

  void deleteQueuedPrompt(String id) {
    final before = promptQueue.length;
    promptQueue.removeWhere((item) => item.id == id);
    if (promptQueue.length != before) {
      _emitDomains(chat: true);
    }
  }

  void reorderQueuedPrompts(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= promptQueue.length) return;
    if (newIndex > oldIndex) newIndex -= 1;
    if (newIndex < 0 || newIndex >= promptQueue.length || newIndex == oldIndex) {
      return;
    }
    final moved = promptQueue.removeAt(oldIndex);
    promptQueue.insert(newIndex, moved);
    _emitDomains(chat: true);
  }

  Future<void> dispatchNextQueuedPrompt() async {
    if (isPromptBusy || promptQueue.isEmpty) return;
    final next = promptQueue.removeAt(0);
    _emitDomains(chat: true);
    await runPrompt(
      next.prompt,
      next.mode,
      next.includeIdeContext,
      adapterOverride: next.adapterId,
      modelOverride: next.model,
      useModelOverride: true,
    );
  }

  Future<void> runPrompt(
    String prompt,
    ApprovalMode approvalMode,
    bool includeIdeContext, {
    String? adapterOverride,
    String? modelOverride,
    bool useModelOverride = false,
  }) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    final effectiveAdapter = adapterOverride ?? selectedAdapterId;
    final effectiveModel = useModelOverride ? modelOverride : selectedModel;
    final reqId = _uuid.v4();
    promptHistory.add(
      PromptTurn(
        requestId: reqId,
        adapter: effectiveAdapter,
        model: effectiveModel,
        prompt: prompt,
      ),
    );
    activeJobStatus = 'running';
    _emitDomains(chat: true);
    await sendRpc({
      'type': 'run_prompt',
      'request_id': reqId,
      'workspace_id': wsId,
      'adapter': effectiveAdapter,
      'model': effectiveModel,
      'conversation_id': activeConversationId,
      'prompt': prompt,
      'mode': approvalMode.wireValue,
      'include_ide_context': includeIdeContext,
    });
  }

  Future<void> setQuotaBudget({
    required String provider,
    int? maxRequests,
    int? windowHours,
  }) async {
    await sendRpc({
      'type': 'set_quota_budget',
      'provider': provider,
      'max_requests': maxRequests,
      'window_hours': windowHours,
    });
  }

  Future<void> cancelActiveJob() async {
    if (activeJobId == null) return;
    await sendRpc({'type': 'cancel_job', 'job_id': activeJobId});
  }

  Future<void> resetSession() async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    await sendRpc({
      'type': 'reset_session',
      'workspace_id': wsId,
      'adapter': selectedAdapterId,
    });
  }

  Future<bool> decideApproval(PendingApproval item, bool approved) async {
    if (approved && requireBiometricApproval) {
      final ok = await _biometrics.confirmApproval(item.title);
      if (!ok) return false;
    }
    pendingApprovals.removeWhere((a) => a.approvalId == item.approvalId);
    _emitDomains(approvals: true);
    await sendRpc({
      'type': 'approval_decision',
      'approval_id': item.approvalId,
      'approved': approved,
      'reason': null,
    });
    return true;
  }

  Future<void> loadTree(String path) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    await sendRpc({'type': 'get_tree', 'workspace_id': wsId, 'path': path});
  }

  Future<void> readFile(String path) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    await sendRpc({'type': 'read_file', 'workspace_id': wsId, 'path': path});
  }

  /// Resolves a `file://` URI (with optional `#L...` anchor) or workspace-relative path
  /// and opens it in the workstation file view. Returns `null` if no matching workspace exists.
  ({String workspaceId, String relPath, bool isDir})? resolveFileTarget(
    String rawTarget,
  ) {
    var target = rawTarget.trim();
    final hashIdx = target.indexOf('#');
    if (hashIdx != -1) {
      target = target.substring(0, hashIdx);
    }
    if (target.isEmpty) return null;

    if (target.startsWith('http://') || target.startsWith('https://')) {
      return null;
    }

    if (target.startsWith('file://')) {
      var decoded = Uri.decodeFull(target.substring('file://'.length));
      if (decoded.startsWith('localhost/')) {
        decoded = decoded.substring('localhost'.length);
      }
      if (decoded.length >= 3 && decoded[0] == '/' && decoded[2] == ':') {
        decoded = decoded.substring(1);
      }
      decoded = decoded.replaceAll('\\', '/');
      if (decoded.length > 1 && decoded.endsWith('/')) {
        decoded = decoded.substring(0, decoded.length - 1);
      }

      WorkspaceInfo? bestWs;
      var bestLen = -1;
      for (final w in workspaces) {
        var root = w.rootPath.replaceAll('\\', '/');
        if (root.length > 1 && root.endsWith('/')) {
          root = root.substring(0, root.length - 1);
        }
        final exact = decoded == root;
        final nested = decoded.startsWith('$root/');
        if (exact || nested) {
          if (root.length > bestLen ||
              (root.length == bestLen && w.id == selectedWorkspaceId)) {
            bestWs = w;
            bestLen = root.length;
          }
        }
      }
      if (bestWs == null) return null;
      final rel = decoded.length == bestLen
          ? ''
          : decoded.substring(bestLen + 1);
      return (workspaceId: bestWs.id, relPath: rel, isDir: rel.isEmpty);
    }

    if (target.contains('://')) return null;
    final wsId = selectedWorkspaceId;
    if (wsId == null) return null;
    var rel = target.replaceAll('\\', '/');
    while (rel.startsWith('./')) {
      rel = rel.substring(2);
    }
    if (rel.startsWith('/')) return null;
    return (workspaceId: wsId, relPath: rel, isDir: rel.isEmpty);
  }

  Future<bool> openFileFromLink(String rawTarget) async {
    final resolved = resolveFileTarget(rawTarget);
    if (resolved == null) return false;
    if (selectedWorkspaceId != resolved.workspaceId) {
      await selectWorkspace(resolved.workspaceId);
    }
    if (resolved.isDir) {
      openFile = null;
      _emitDomains(code: true);
      await loadTree(resolved.relPath);
    } else {
      openFile = null;
      _emitDomains(code: true);
      await readFile(resolved.relPath);
    }
    return true;
  }

  Future<void> saveOpenFile(String content, {bool forceDirty = false}) async {
    final f = openFile;
    if (f == null) return;
    openFile = FileSnapshot(
      workspaceId: f.workspaceId,
      path: f.path,
      content: content,
      sha256: f.sha256,
      dirtyInIde: f.dirtyInIde,
      truncated: f.truncated,
    );
    await sendRpc({
      'type': 'write_file',
      'workspace_id': f.workspaceId,
      'path': f.path,
      'content': content,
      'base_sha256': f.sha256,
      'force_dirty': forceDirty,
    });
  }

  Future<void> loadDiff() async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    await sendRpc({'type': 'get_diff', 'workspace_id': wsId});
  }

  List<QuotaStatus> get availableFiveHourQuotas =>
      quotas.where(_isFiveHourQuota).toList();

  String shortQuotaLabel(QuotaStatus q) => _shortFiveHourLabel(q);

  Future<void> toggleNotificationQuotaProvider(String provider) async {
    final next = [...selectedNotificationQuotaProviders];
    if (next.contains(provider)) {
      next.remove(provider);
    } else {
      if (next.length >= 2) {
        next.removeAt(0);
      }
      next.add(provider);
    }
    selectedNotificationQuotaProviders = next;
    await _kv.write('hippo_5h_notif_providers', jsonEncode(next));
    _emitDomains(connection: true);
    await syncFiveHourNotification();
  }

  Future<void> syncFiveHourNotification() async {
    if (!persistentFiveHourNotificationEnabled || pairedHost == null) {
      _lastFiveHourSig = null;
      await _alerts.clearPersistentFiveHourQuota();
      return;
    }
    final allFiveHour = quotas.where(_isFiveHourQuota).toList();
    if (allFiveHour.isEmpty) {
      return;
    }

    var chosen = <QuotaStatus>[];
    if (selectedNotificationQuotaProviders.isNotEmpty) {
      for (final id in selectedNotificationQuotaProviders) {
        final match = allFiveHour.where((q) => q.provider == id).firstOrNull;
        if (match != null && !chosen.contains(match)) {
          chosen.add(match);
        }
      }
    }
    if (chosen.isEmpty) {
      chosen = allFiveHour.take(2).toList();
    } else if (chosen.length > 2) {
      chosen = chosen.take(2).toList();
    }

    final titleParts = <String>[];
    final bodyLines = <String>[];
    final items = <FiveHourQuotaItem>[];
    for (final q in chosen) {
      final label = _shortFiveHourLabel(q);
      final reset = _shortCountdown(q.resetAt);
      items.add(
        FiveHourQuotaItem(
          label: label,
          percent: q.remainingPercent,
          requests: q.usedRequestsWindow,
          resetText: reset,
        ),
      );
      if (q.remainingPercent != null) {
        final pct = q.remainingPercent!.round();
        titleParts.add('$label $pct%');
        bodyLines.add(
          reset != null
              ? '$label: $pct% left (resets in $reset)'
              : '$label: $pct% left',
        );
      } else {
        titleParts.add('$label ${q.usedRequestsWindow} reqs');
        bodyLines.add('$label: ${q.usedRequestsWindow} reqs (5h window)');
      }
    }

    final title = '5h Limits: ${titleParts.join(' • ')}';
    final body = bodyLines.join('\n');
    final sig = '$title|$body';
    if (_lastFiveHourSig == sig) {
      return;
    }
    _lastFiveHourSig = sig;

    await _alerts.updatePersistentFiveHourQuota(
      title: title,
      body: body,
      items: items,
    );
  }

  static bool _isFiveHourQuota(QuotaStatus q) {
    final p = q.provider.toLowerCase();
    final d = q.displayName.toLowerCase();
    if (p.endsWith('5h') || d.contains('5h')) return true;
    if (p == 'claude' || p == 'codex') {
      return q.remainingPercent != null || q.usedRequestsWindow > 0;
    }
    return false;
  }

  static String _shortFiveHourLabel(QuotaStatus q) {
    if (q.provider == 'agy:gemini-5h') return 'Gemini';
    if (q.provider == 'agy:3p-5h') return 'Claude/GPT';
    return q.displayName
        .replaceAll('Antigravity ', '')
        .replaceAll(' • 5h Limit', '')
        .replaceAll(' • 5h limit', '')
        .trim();
  }

  static String? _shortCountdown(DateTime? resetAt) {
    if (resetAt == null) return null;
    final diff = resetAt.difference(DateTime.now());
    if (diff.isNegative) return 'now';
    if (diff.inDays > 0) return '${diff.inDays}d ${diff.inHours % 24}h';
    if (diff.inHours > 0) return '${diff.inHours}h ${diff.inMinutes % 60}m';
    return '${diff.inMinutes}m';
  }
}
