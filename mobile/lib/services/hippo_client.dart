import 'dart:async';
import 'dart:convert';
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

class PromptTurn {
  final String requestId;
  String? jobId;
  final String adapter;
  final String? model;
  final String prompt;
  final StringBuffer output = StringBuffer();
  final List<String> tools = [];
  String status;

  PromptTurn({
    required this.requestId,
    this.jobId,
    required this.adapter,
    this.model,
    required this.prompt,
    this.status = 'running',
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

  String? get selectedModelLabel {
    final mId = selectedModel;
    if (mId == null) return null;
    for (final a in adapters) {
      if (a.id == selectedAdapterId) {
        for (final m in a.models) {
          if (m.id == mId) return m.label;
        }
      }
    }
    return mId;
  }

  List<QuotaStatus> quotas = [];
  List<TreeEntry> currentEntries = [];
  String currentTreePath = '';
  FileSnapshot? openFile;
  String? currentDiff;

  String? activeJobId;
  int _lastSeenSeq = 0;
  final StringBuffer jobOutput = StringBuffer();
  String activeJobStatus = 'idle';
  String? activeConversationId;
  List<ConversationSummary> conversations = [];
  final List<PromptTurn> promptHistory = [];
  final List<PendingApproval> pendingApprovals = [];

  WebSocketChannel? _channel;
  StreamSubscription? _sub;
  Timer? _handshakeTimer;
  SessionCipher? _cipher;
  PendingClientHandshake? _pendingHandshake;
  String? _clientId;
  SimpleKeyPair? _clientKeyPair;
  bool _isRelay = false;

  HippoClient({
    KeyValueStore? store,
    ResetAlertScheduler? alerts,
    BiometricGuard? biometrics,
    bool allowLoopback = false,
  }) : _kv = store ?? SecureKeyValueStore(),
       _alerts = alerts ?? LocalResetAlertScheduler(),
       _biometrics = biometrics ?? LocalBiometricGuard(),
       _allowLoopback = allowLoopback;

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
    notifyListeners();
  }

  Future<void> setThemeMode(ThemeMode next) async {
    themeMode = next;
    await _kv.write('hippo_theme_mode', next.name);
    notifyListeners();
  }

  Future<void> setAccentTheme(HippoAccentTheme next) async {
    accentTheme = next;
    await _kv.write('hippo_accent', next.name);
    notifyListeners();
  }

  Future<void> setBiometricApproval(bool enabled) async {
    requireBiometricApproval = enabled;
    await _kv.write('hippo_biometric_approval', enabled.toString());
    notifyListeners();
  }

  Future<void> setResetAlerts(bool enabled) async {
    quotaResetAlertsEnabled = enabled;
    await _kv.write('hippo_reset_alerts', enabled.toString());
    notifyListeners();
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
    notifyListeners();
    if (enabled) {
      await _alerts.ensurePermissions();
    }
    await syncFiveHourNotification();
  }

  Future<void> pairFromUri(String uri) async {
    final bundle = PairingBundle.fromUri(uri);
    pairedHost = bundle;
    await _kv.write('hippo_paired_host', jsonEncode(bundle.toJson()));
    mode = bundle.directUrls.isNotEmpty
        ? ConnectionMode.direct
        : ConnectionMode.relay;
    notifyListeners();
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
    jobOutput.clear();
    activeConversationId = null;
    conversations = [];
    promptHistory.clear();
    pendingApprovals.clear();
    activeJobStatus = 'idle';
    await _alerts.clearPersistentFiveHourQuota();
    await _alerts.clearEventNotification(_connectionBrokenNotifId);
    notifyListeners();
  }

  Future<void> switchMode(ConnectionMode next) async {
    mode = next;
    notifyListeners();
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
        .where((u) => u.isNotEmpty && !isLoopbackUrl(u))
        .toList();
    final cleanedRelay = relayUrl != null && relayUrl.trim().isNotEmpty
        ? relayUrl.trim()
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
    notifyListeners();
    await connect();
  }

  Future<void> connect({String? pairingSecret}) async {
    final host = pairedHost;
    if (host == null || _clientId == null || _clientKeyPair == null) return;

    await disconnect();
    _manualDisconnect = false;
    status = ConnectionStatus.connecting;
    statusMessage = null;
    notifyListeners();

    final nonLoopbackDirect = host.directUrls
        .where(
          (u) =>
              u.trim().isNotEmpty && (_allowLoopback || !isLoopbackUrl(u)),
        )
        .toList();
    final hasRelay = host.relayUrl != null && host.relayUrl!.trim().isNotEmpty;
    final preferRelay =
        mode == ConnectionMode.relay || nonLoopbackDirect.isEmpty;

    final attempts = <({String url, bool isRelay})>[
      if (!preferRelay)
        for (final u in nonLoopbackDirect) (url: u, isRelay: false),
      if (hasRelay) (url: host.relayUrl!.trim(), isRelay: true),
    ];

    if (attempts.isEmpty) {
      status = ConnectionStatus.offline;
      quotas = [];
      adapters = [];
      statusMessage =
          'No reachable remote/LAN or relay endpoint configured. Add a LAN/Tailscale or Relay URL in Settings.';
      notifyListeners();
      return;
    }

    WebSocketChannel? connectedWs;
    bool connectedViaRelay = false;
    Object? lastError;

    for (final attempt in attempts) {
      statusMessage = attempt.isRelay
          ? 'Connecting via relay...'
          : 'Connecting to ${attempt.url}...';
      notifyListeners();
      try {
        final ws = WebSocketChannel.connect(Uri.parse(attempt.url));
        await ws.ready.timeout(const Duration(seconds: 3));
        connectedWs = ws;
        connectedViaRelay = attempt.isRelay;
        break;
      } catch (e) {
        lastError = e;
      }
    }

    _isRelay = connectedViaRelay;

    if (connectedWs == null) {
      status = ConnectionStatus.offline;
      quotas = [];
      adapters = [];
      statusMessage =
          'Cannot reach host (${attempts.map((a) => a.url).join(', ')}): $lastError';
      _notifyConnectionBroken('Could not reach host');
      notifyListeners();
      return;
    }

    _channel = connectedWs;
    try {
      final hs = await startClientHandshake(
        hostId: host.hostId,
        hostEd25519PkB64: host.hostEd25519Pk,
        clientId: _clientId!,
        clientName: 'Hippo Flutter',
        clientEdKeyPair: _clientKeyPair!,
        pairingSecret: pairingSecret ?? host.pairingSecret,
      );
      _pendingHandshake = hs.pending;

      _handshakeTimer?.cancel();
      _handshakeTimer = Timer(const Duration(seconds: 6), () {
        if (_pendingHandshake != null &&
            status == ConnectionStatus.connecting) {
          _notifyConnectionBroken('Handshake timed out');
          _closeTransportOnly();
          status = ConnectionStatus.offline;
          statusMessage = 'Handshake timed out waiting for desktop response';
          notifyListeners();
        }
      });

      _sub = connectedWs.stream.listen(
        _onRawMessage,
        onError: (e) {
          _handshakeTimer?.cancel();
          status = ConnectionStatus.offline;
          statusMessage = e.toString();
          _notifyConnectionBroken('Connection error: $e');
          notifyListeners();
        },
        onDone: () {
          _handshakeTimer?.cancel();
          if (status == ConnectionStatus.connected ||
              status == ConnectionStatus.connecting) {
            status = ConnectionStatus.disconnected;
            statusMessage ??= 'Connection closed';
            _notifyConnectionBroken('Workstation connection lost');
            notifyListeners();
          }
        },
      );

      if (_isRelay) {
        connectedWs.sink.add(
          jsonEncode({
            'type': 'route',
            'host_id': host.hostId,
            'client_id': _clientId!,
            'kind': 'handshake_init',
            'payload_json': jsonEncode(hs.initJson),
          }),
        );
      } else {
        connectedWs.sink.add(
          jsonEncode({'kind': 'handshake_init', ...hs.initJson}),
        );
      }
    } catch (e) {
      _handshakeTimer?.cancel();
      status = ConnectionStatus.offline;
      statusMessage = 'Connect failed: $e';
      _notifyConnectionBroken('Connection failed: $e');
      notifyListeners();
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
    await _sub?.cancel();
    _sub = null;
    await _channel?.sink.close();
    _channel = null;
    _cipher = null;
    _pendingHandshake = null;
    quotas = [];
    adapters = [];
    status = ConnectionStatus.disconnected;
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    await _closeTransportOnly();
    notifyListeners();
  }

  Future<void> _onRawMessage(dynamic raw) async {
    if (raw is! String) return;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;

      if (_isRelay) {
        final type = map['type'] as String?;
        if (type == 'peer_offline') {
          _handshakeTimer?.cancel();
          status = ConnectionStatus.offline;
          statusMessage = 'Desktop host offline on relay';
          _notifyConnectionBroken('Desktop host went offline on relay');
          notifyListeners();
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
            await _decryptAndDispatch(EncryptedFrame.fromJson(inner));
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
        notifyListeners();
      } else if (kind == 'frame' && _cipher != null) {
        await _decryptAndDispatch(EncryptedFrame.fromJson(map));
      }
    } catch (e) {
      _handshakeTimer?.cancel();
      status = ConnectionStatus.offline;
      statusMessage = 'Handshake/protocol error: $e';
      _notifyConnectionBroken('Protocol error: $e');
      notifyListeners();
    }
  }

  Future<void> _onSessionReady() async {
    status = ConnectionStatus.connected;
    statusMessage = null;
    await _alerts.clearEventNotification(_connectionBrokenNotifId);
    notifyListeners();
    await sendRpc({'type': 'list_workspaces'});
    await sendRpc({'type': 'list_adapters'});
    await sendRpc({'type': 'get_quotas'});
    if (selectedWorkspaceId != null) {
      await loadConversations();
    }
    if (activeJobId != null) {
      await sendRpc({
        'type': 'resume_job',
        'job_id': activeJobId,
        'last_seen_seq': _lastSeenSeq,
      });
    }
  }

  Future<void> sendRpc(Map<String, dynamic> msg) async {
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
    final msg = jsonDecode(utf8.decode(pt)) as Map<String, dynamic>;
    switch (msg['type'] as String?) {
      case 'workspaces_list':
        workspaces = (msg['workspaces'] as List)
            .map((e) => WorkspaceInfo.fromJson(e as Map<String, dynamic>))
            .toList();
        if (selectedWorkspaceId == null && workspaces.isNotEmpty) {
          selectedWorkspaceId = workspaces.first.id;
          await loadTree('');
          await loadConversations();
        }
        break;
      case 'adapters_list':
        adapters = (msg['adapters'] as List)
            .map((e) => AdapterInfo.fromJson(e as Map<String, dynamic>))
            .toList();
        final firstAvailable = adapters.where((a) => a.available).firstOrNull;
        if (firstAvailable != null) {
          selectedAdapterId = firstAvailable.id;
        }
        break;
      case 'quotas_snapshot':
        quotas = (msg['quotas'] as List)
            .map((e) => QuotaStatus.fromJson(e as Map<String, dynamic>))
            .toList();
        if (quotaResetAlertsEnabled) {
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
        await syncFiveHourNotification();
        break;
      case 'tree_listing':
        currentTreePath = msg['path'] as String? ?? '';
        currentEntries = (msg['entries'] as List)
            .map((e) => TreeEntry.fromJson(e as Map<String, dynamic>))
            .toList();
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
        break;
      case 'diff_result':
        currentDiff = msg['diff'] as String? ?? '';
        break;
      case 'job_accepted':
        activeJobId = msg['job_id'] as String;
        final acceptedConvId = msg['conversation_id'] as String?;
        if (acceptedConvId != null && acceptedConvId.isNotEmpty) {
          activeConversationId = acceptedConvId;
        }
        _lastSeenSeq = 0;
        jobOutput.clear();
        activeJobStatus = 'running';
        final reqId = msg['request_id'] as String?;
        for (final t in promptHistory.reversed) {
          if (t.requestId == reqId) {
            t.jobId = activeJobId;
            break;
          }
        }
        loadConversations();
        break;
      case 'conversations_list':
        if (msg['workspace_id'] == selectedWorkspaceId) {
          conversations = (msg['conversations'] as List)
              .map(
                (e) => ConversationSummary.fromJson(e as Map<String, dynamic>),
              )
              .toList();
        }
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
              );
              pt.output.write(t.output);
              pt.tools.addAll(t.tools);
              return pt;
            }),
          );
        activeJobStatus = turns.isNotEmpty ? turns.last.status : 'idle';
        break;
      case 'job_event_envelope':
        final seq = msg['seq'] as int? ?? 0;
        if (seq > _lastSeenSeq) {
          _lastSeenSeq = seq;
          final ev = msg['event'] as Map<String, dynamic>;
          _handleJobEvent(msg['job_id'] as String, ev);
        }
        break;
      case 'session_reset':
        activeConversationId = null;
        promptHistory.clear();
        activeJobId = null;
        _lastSeenSeq = 0;
        jobOutput.clear();
        activeJobStatus = 'idle';
        statusMessage = 'Started a new chat';
        break;
      case 'error':
        statusMessage = '${msg['code']}: ${msg['message']}';
        break;
    }
    notifyListeners();
  }

  PromptTurn? _turnForJob(String jobId) {
    for (final t in promptHistory.reversed) {
      if (t.jobId == jobId) return t;
    }
    return promptHistory.isNotEmpty ? promptHistory.last : null;
  }

  void _handleJobEvent(String jobId, Map<String, dynamic> ev) {
    final turn = _turnForJob(jobId);
    switch (ev['kind'] as String?) {
      case 'output_chunk':
        final text = ev['text'] as String? ?? '';
        jobOutput.write(text);
        turn?.output.write(text);
        break;
      case 'tool_use':
        final toolName = ev['tool_name'] as String? ?? 'tool';
        jobOutput.writeln('\n[Tool: $toolName] ${ev['summary'] ?? ''}');
        turn?.tools.add(toolName);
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
        break;
      case 'status_changed':
        final st = ev['status'] as String? ?? activeJobStatus;
        activeJobStatus = st;
        turn?.status = st;
        break;
      case 'completed':
        final exitCode = ev['exit_code'];
        jobOutput.writeln('\n--- Completed (exit=$exitCode) ---');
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
        sendRpc({'type': 'get_quotas'});
        loadConversations();
        break;
      case 'error':
        final msg = ev['message'] as String? ?? 'unknown error';
        jobOutput.writeln('\n[Error] $msg');
        turn?.output.writeln('\n[Error] $msg');
        _alerts.showEventNotification(
          id: jobId.hashCode,
          title: '${turn?.adapter ?? 'AI'} error',
          body: msg,
        );
        break;
    }
  }

  Future<void> selectWorkspace(String workspaceId) async {
    if (selectedWorkspaceId == workspaceId) return;
    selectedWorkspaceId = workspaceId;
    activeConversationId = null;
    activeJobId = null;
    _lastSeenSeq = 0;
    jobOutput.clear();
    promptHistory.clear();
    conversations = [];
    activeJobStatus = 'idle';
    notifyListeners();
    await loadTree('');
    await loadConversations();
  }

  Future<void> loadConversations() async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    await sendRpc({'type': 'list_conversations', 'workspace_id': wsId});
  }

  Future<void> loadConversation(String conversationId) async {
    activeJobId = null;
    _lastSeenSeq = 0;
    jobOutput.clear();
    activeJobStatus = 'idle';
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
          ConversationSummary(
            id: conv.id,
            workspaceId: conv.workspaceId,
            adapter: conv.adapter,
            title: trimmed,
            updatedAt: conv.updatedAt,
            messageCount: conv.messageCount,
          )
        else
          conv,
    ];
    notifyListeners();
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
      jobOutput.clear();
      promptHistory.clear();
      activeJobStatus = 'idle';
    }
    notifyListeners();
    await sendRpc({
      'type': 'delete_conversation',
      'conversation_id': conversationId,
    });
  }

  Future<void> startNewChat() async {
    activeConversationId = null;
    activeJobId = null;
    _lastSeenSeq = 0;
    jobOutput.clear();
    promptHistory.clear();
    activeJobStatus = 'idle';
    notifyListeners();
    await resetSession();
  }

  Future<void> runPrompt(
    String prompt,
    ApprovalMode approvalMode,
    bool includeIdeContext,
  ) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    final reqId = _uuid.v4();
    promptHistory.add(
      PromptTurn(
        requestId: reqId,
        adapter: selectedAdapterId,
        model: selectedModel,
        prompt: prompt,
      ),
    );
    notifyListeners();
    await sendRpc({
      'type': 'run_prompt',
      'request_id': reqId,
      'workspace_id': wsId,
      'adapter': selectedAdapterId,
      'model': selectedModel,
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
    notifyListeners();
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
      notifyListeners();
      await loadTree(resolved.relPath);
    } else {
      openFile = null;
      notifyListeners();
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
    notifyListeners();
    await syncFiveHourNotification();
  }

  Future<void> syncFiveHourNotification() async {
    if (!persistentFiveHourNotificationEnabled || pairedHost == null) {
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

    await _alerts.updatePersistentFiveHourQuota(
      title: '5h Limits: ${titleParts.join(' • ')}',
      body: bodyLines.join('\n'),
      items: items,
    );
  }

  static bool _isFiveHourQuota(QuotaStatus q) {
    final p = q.provider.toLowerCase();
    final d = q.displayName.toLowerCase();
    if (p.endsWith('5h') || d.contains('5h')) return true;
    // Claude Code and OpenAI Codex default to a 5h rolling window.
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
