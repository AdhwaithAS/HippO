import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';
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
  final List<PromptImageAttachment> images;
  final List<PromptFileAttachment> files;

  QueuedPrompt({
    required this.id,
    required this.prompt,
    required this.mode,
    required this.includeIdeContext,
    required this.adapterId,
    this.model,
    this.images = const [],
    this.files = const [],
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'prompt': prompt,
    'mode': mode.wireValue,
    'include_ide_context': includeIdeContext,
    'adapter_id': adapterId,
    'model': model,
    if (images.isNotEmpty) 'images': images.map((e) => e.toJson()).toList(),
    if (files.isNotEmpty) 'files': files.map((e) => e.toJson()).toList(),
  };

  factory QueuedPrompt.fromJson(Map<String, dynamic> map) => QueuedPrompt(
    id: map['id'] as String,
    prompt: map['prompt'] as String,
    mode: ApprovalModeWire.fromWire(map['mode'] as String?),
    includeIdeContext: map['include_ide_context'] as bool? ?? true,
    adapterId: map['adapter_id'] as String? ?? 'agy',
    model: map['model'] as String?,
    images: (map['images'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(PromptImageAttachment.fromJson)
        .toList(),
    files: (map['files'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(PromptFileAttachment.fromJson)
        .toList(),
  );
}

class HippoClient extends ChangeNotifier {
  static const int _connectionBrokenNotifId = 5006;
  static const int maxPinnedConversations = 3;
  static const Duration quotaPollInterval = Duration(minutes: 5);
  static const Duration quotaResetGrace = Duration(seconds: 30);
  static const Duration quotaResetCatchUpWindow = Duration(hours: 48);
  static const String _quotaSnapshotKey = 'hippo_quota_snapshot';
  static const String _quotaResetNotifiedKey = 'hippo_quota_reset_notified';
  static const Duration keepalivePingInterval = Duration(seconds: 45);
  static const Duration keepalivePongTimeout = Duration(seconds: 15);
  static const Duration resumePongTimeout = Duration(seconds: 4);
  static const int defaultFileReadLimitMb = 16;
  static const int minFileReadLimitMb = 1;
  static const int maxFileReadLimitMb = 128;
  static const List<int> _reconnectBackoffSeconds = [1, 2, 5, 10, 20, 30];

  final KeyValueStore _kv;
  final ResetAlertScheduler _alerts;
  final BiometricGuard _biometrics;
  final BackgroundWorkerController _worker;
  final FileSaver _fileSaver;
  final bool _allowLoopback;
  final _uuid = const Uuid();
  bool _manualDisconnect = false;

  // Granular notifiers avoid rebuilding unrelated tabs on every streaming chunk.
  final DomainNotifier connectionNotifier = DomainNotifier();
  final DomainNotifier quotaNotifier = DomainNotifier();
  final DomainNotifier chatNotifier = DomainNotifier();
  final DomainNotifier codeNotifier = DomainNotifier();
  final DomainNotifier approvalsNotifier = DomainNotifier();
  final DomainNotifier browserNotifier = DomainNotifier();

  /// Stable merged listeners for widgets that need more than one domain.
  /// (Creating `Listenable.merge` inside `build` rewires listeners every frame.)
  late final Listenable settingsNotifier = Listenable.merge([
    connectionNotifier,
    quotaNotifier,
    approvalsNotifier,
  ]);
  late final Listenable chatPickerNotifier = Listenable.merge([
    chatNotifier,
    connectionNotifier,
  ]);
  late final Listenable quotaTabNotifier = Listenable.merge([
    quotaNotifier,
    connectionNotifier,
  ]);

  ThemeMode themeMode = ThemeMode.system;
  HippoAccentTheme accentTheme = HippoAccentTheme.monochrome;
  bool requireBiometricApproval = true;
  bool quotaResetAlertsEnabled = true;
  bool persistentFiveHourNotificationEnabled = true;
  bool backgroundWorkerEnabled = true;
  bool desktopTaskAlertsEnabled = true;
  bool autoResumeOnQuotaReset = false;
  bool _pendingAutoResumeSync = false;
  List<PendingQuotaResumeInfo> pendingQuotaResumes = [];
  int fileReadLimitMb = defaultFileReadLimitMb;
  int get fileReadLimitBytes => fileReadLimitMb * 1024 * 1024;
  List<String> selectedNotificationQuotaProviders = [];

  PairingBundle? pairedHost;
  ConnectionMode mode = ConnectionMode.direct;
  ConnectionStatus status = ConnectionStatus.disconnected;
  String? statusMessage;
  bool statusIsError = false;

  void _setStatusMessage(String? message, {bool isError = false}) {
    statusMessage = message;
    statusIsError = message != null && isError;
  }

  void clearStatusMessage() {
    if (statusMessage == null && !statusIsError) return;
    statusMessage = null;
    statusIsError = false;
    _emitDomains(connection: true);
  }

  static const String _lastWorkspaceKey = 'hippo_last_workspace_id';
  static const String _toolOrderKey = 'hippo_tool_order';
  static const List<String> defaultToolOrder = [
    'agy',
    'claude',
    'claude-desktop',
    'codex',
    'opencode',
  ];

  List<String> toolOrder = List<String>.of(defaultToolOrder);

  int toolOrderRank(String adapterOrProviderId) {
    final baseId = adapterOrProviderId.split(':').first.trim().toLowerCase();
    final idx = toolOrder.indexOf(baseId);
    if (idx >= 0) return idx;
    final defaultIdx = defaultToolOrder.indexOf(baseId);
    return defaultIdx >= 0
        ? toolOrder.length + defaultIdx
        : toolOrder.length + defaultToolOrder.length;
  }

  List<AdapterInfo> get orderedAdapters {
    final indexed = adapters.indexed.toList();
    indexed.sort((a, b) {
      final byRank = toolOrderRank(a.$2.id).compareTo(toolOrderRank(b.$2.id));
      return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
    });
    return [for (final entry in indexed) entry.$2];
  }

  List<WorkspaceInfo> workspaces = [];
  String? selectedWorkspaceId;
  String? _lastSelectedWorkspaceId;
  final Map<String, int> _workspaceFirstSeen = {};
  final Map<String, int> _workspaceLastUsed = {};

  /// Workspaces ordered for the picker: recently used first, then newly
  /// registered ones, keeping the daemon order for everything else.
  List<WorkspaceInfo> get orderedWorkspaces {
    final indexed = workspaces.indexed.toList();
    indexed.sort((a, b) {
      final rankA = _workspaceActivityRank(a.$2.id);
      final rankB = _workspaceActivityRank(b.$2.id);
      final byRank = rankB.compareTo(rankA);
      return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
    });
    return [for (final entry in indexed) entry.$2];
  }

  int _workspaceActivityRank(String workspaceId) {
    final lastUsed = _workspaceLastUsed[workspaceId] ?? 0;
    final firstSeen = _workspaceFirstSeen[workspaceId] ?? 0;
    return lastUsed > firstSeen ? lastUsed : firstSeen;
  }

  String? daemonVersion;
  List<AdapterInfo> adapters = [];
  String selectedAdapterId = 'agy';
  String? selectedModel;
  ApprovalMode selectedSafetyMode = ApprovalMode.autoSafe;
  final Map<String, ({String adapter, String? model, ApprovalMode mode})>
  _sessionSettings = {};
  final Map<String, ({String adapter, String? model, ApprovalMode mode})>
  _pendingRequestSettings = {};
  final Map<String, List<QueuedPrompt>> _sessionQueues = {};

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
  bool quotasLoading = false;
  bool workspacesLoading = false;
  bool conversationsLoading = false;
  List<TreeEntry> currentEntries = [];
  String currentTreePath = '';
  bool treeLoading = false;
  FileSnapshot? openFile;
  bool fileLoading = false;
  int? openFileTargetLine;
  int? openFileTargetEndLine;
  String? currentDiff;
  GitHistorySnapshot? gitHistory;
  bool gitHistoryLoading = false;
  bool _daemonSupportsGitHistory = false;
  final Map<String, DiffFileDetail> diffFileCache = {};
  String? loadingDiffFileKey;
  ({String code, String message})? lastCodeError;
  String? _pendingSavePath;
  String? _pendingSaveContent;

  String? activeJobId;
  int _lastSeenSeq = 0;
  String activeJobStatus = 'idle';
  String? activeConversationId;
  List<ConversationSummary> conversations = [];
  List<String> pinnedConversationIds = [];
  final List<PromptTurn> promptHistory = [];
  final List<QueuedPrompt> promptQueue = [];
  final List<PendingApproval> pendingApprovals = [];

  List<PreviewPortInfo> previewPorts = [];
  bool previewPortsLoading = false;
  int? selectedPreviewPort;
  int previewReloadSeq = 0;
  final Map<String, Completer<ProxyHttpResponse>> _pendingProxyRequests = {};
  final Map<String, Completer<FileBytesChunk>> _pendingFileBytesRequests = {};
  String? downloadingFilePath;
  double? fileDownloadProgress;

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

  void _setLocalConversationStatus(String? conversationId, String? nextStatus) {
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
  Timer? _quotaPollTimer;
  Timer? _pingTimer;
  Timer? _pongTimeoutTimer;
  Timer? _reconnectTimer;
  Timer? _quotaRestoreTimer;
  Timer? _quotaResetRefreshTimer;
  Timer? _fiveHourRefreshTimer;
  final Set<String> _exhaustedQuotaAdapters = {};
  final Map<String, String> _notifiedQuotaResets = {};

  QuotaLifecycleScheduler? get _quotaLifecycle =>
      _alerts is QuotaLifecycleScheduler
      ? _alerts as QuotaLifecycleScheduler
      : null;
  SessionCipher? _cipher;
  PendingClientHandshake? _pendingHandshake;
  Map<String, dynamic>? _pendingRelayInitJson;
  String? _clientId;
  SimpleKeyPair? _clientKeyPair;
  bool _isRelay = false;
  Future<void> _sendChain = Future<void>.value();
  String? _lastFiveHourSig;
  int _reconnectAttempts = 0;
  int _connectEpoch = 0;
  DateTime? _connectStartedAt;
  DateTime? _pongDeadline;
  bool _notifiedConnectionLost = false;
  DateTime? _lastQuotaPollAt;
  bool _backgroundTimersActive = false;

  HippoClient({
    KeyValueStore? store,
    ResetAlertScheduler? alerts,
    BiometricGuard? biometrics,
    BackgroundWorkerController? worker,
    FileSaver? fileSaver,
    bool allowLoopback = false,
  }) : _kv = store ?? SecureKeyValueStore(),
       _alerts = alerts ?? LocalResetAlertScheduler(),
       _biometrics = biometrics ?? LocalBiometricGuard(),
       _worker = worker ?? LocalBackgroundWorkerController(),
       _fileSaver = fileSaver ?? LocalFileSaver(),
       _allowLoopback = allowLoopback;

  @override
  void dispose() {
    _handshakeTimer?.cancel();
    _streamNotifyTimer?.cancel();
    _cancelBackgroundTimers();
    _reconnectTimer?.cancel();
    _quotaRestoreTimer?.cancel();
    _quotaResetRefreshTimer?.cancel();
    _fiveHourRefreshTimer?.cancel();
    connectionNotifier.dispose();
    quotaNotifier.dispose();
    chatNotifier.dispose();
    codeNotifier.dispose();
    approvalsNotifier.dispose();
    browserNotifier.dispose();
    _failPendingProxyRequests('Client disposed');
    super.dispose();
  }

  void _emitDomains({
    bool connection = false,
    bool quota = false,
    bool chat = false,
    bool code = false,
    bool approvals = false,
    bool browser = false,
  }) {
    if (connection) connectionNotifier.emit();
    if (quota) quotaNotifier.emit();
    if (chat) chatNotifier.emit();
    if (code) codeNotifier.emit();
    if (approvals) approvalsNotifier.emit();
    if (browser) browserNotifier.emit();
    // Deliberately no root notifyListeners(): the root notifier rebuilds every
    // listener (the whole app) on each 50 ms chat stream tick. Widgets listen to
    // the domain notifiers above instead.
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
    backgroundWorkerEnabled =
        (await _kv.read('hippo_background_worker')) != 'false';
    desktopTaskAlertsEnabled =
        (await _kv.read('hippo_desktop_task_alerts')) != 'false';
    autoResumeOnQuotaReset =
        (await _kv.read('hippo_auto_resume_quota')) == 'true';
    final savedReadLimit = int.tryParse(
      (await _kv.read('hippo_file_read_limit_mb')) ?? '',
    );
    fileReadLimitMb = savedReadLimit != null
        ? savedReadLimit.clamp(minFileReadLimitMb, maxFileReadLimitMb)
        : defaultFileReadLimitMb;
    final savedToolOrder = await _kv.read(_toolOrderKey);
    if (savedToolOrder != null && savedToolOrder.isNotEmpty) {
      try {
        final decoded = (jsonDecode(savedToolOrder) as List)
            .map((e) => e.toString().trim().toLowerCase())
            .where((e) => e.isNotEmpty)
            .toList();
        toolOrder = _normalizeToolOrder(decoded);
      } catch (_) {
        toolOrder = List<String>.of(defaultToolOrder);
      }
    }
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
    final savedPinned = await _kv.read('hippo_pinned_conversations');
    if (savedPinned != null && savedPinned.isNotEmpty) {
      try {
        pinnedConversationIds = (jsonDecode(savedPinned) as List)
            .map((e) => e.toString())
            .where((id) => id.isNotEmpty)
            .take(maxPinnedConversations)
            .toList();
      } catch (_) {
        pinnedConversationIds = [];
      }
    }
    final savedWorkspaceActivity = await _kv.read('hippo_workspace_activity');
    if (savedWorkspaceActivity != null && savedWorkspaceActivity.isNotEmpty) {
      try {
        final raw = jsonDecode(savedWorkspaceActivity) as Map<String, dynamic>;
        void readEpochMap(String key, Map<String, int> target) {
          final values = raw[key];
          if (values is! Map) return;
          for (final entry in values.entries) {
            final value = entry.value;
            if (value is num) target[entry.key.toString()] = value.toInt();
          }
        }

        readEpochMap('first_seen', _workspaceFirstSeen);
        readEpochMap('last_used', _workspaceLastUsed);
      } catch (_) {
        _workspaceFirstSeen.clear();
        _workspaceLastUsed.clear();
      }
    }
    final savedLastWorkspaceId = await _kv.read(_lastWorkspaceKey);
    if (savedLastWorkspaceId != null && savedLastWorkspaceId.isNotEmpty) {
      _lastSelectedWorkspaceId = savedLastWorkspaceId;
    } else if (_workspaceLastUsed.isNotEmpty) {
      String? latestId;
      var latestTs = -1;
      for (final entry in _workspaceLastUsed.entries) {
        if (entry.value > latestTs) {
          latestTs = entry.value;
          latestId = entry.key;
        }
      }
      _lastSelectedWorkspaceId = latestId;
    }
    final savedSessionSettings = await _kv.read('hippo_session_settings');
    if (savedSessionSettings != null && savedSessionSettings.isNotEmpty) {
      try {
        final rawMap = jsonDecode(savedSessionSettings) as Map<String, dynamic>;
        for (final entry in rawMap.entries) {
          final v = entry.value;
          if (v is Map<String, dynamic>) {
            _sessionSettings[entry.key] = (
              adapter: v['adapter'] as String? ?? '',
              model: v['model'] as String?,
              mode: ApprovalModeWire.fromWire(v['mode'] as String?),
            );
          }
        }
      } catch (_) {
        _sessionSettings.clear();
      }
    }
    final savedSessionQueues = await _kv.read('hippo_session_queues');
    if (savedSessionQueues != null && savedSessionQueues.isNotEmpty) {
      try {
        final rawMap = jsonDecode(savedSessionQueues) as Map<String, dynamic>;
        for (final entry in rawMap.entries) {
          final v = entry.value;
          if (v is List) {
            final items = v
                .whereType<Map<String, dynamic>>()
                .map(QueuedPrompt.fromJson)
                .toList();
            if (items.isNotEmpty) {
              _sessionQueues[entry.key] = items;
            }
          }
        }
      } catch (_) {
        _sessionQueues.clear();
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
      try {
        pairedHost = PairingBundle.fromJson(
          jsonDecode(savedHost) as Map<String, dynamic>,
        );
        if (pairedHost!.directUrls.isEmpty && pairedHost!.relayUrl != null) {
          mode = ConnectionMode.relay;
        }
      } catch (e) {
        debugPrint('HippoClient.init: clearing corrupted saved host: $e');
        await _kv.delete('hippo_paired_host');
      }
    }
    await _restoreQuotaSnapshot();
    await _loadNotifiedQuotaResets();
    unawaited(_checkElapsedQuotaResets());
    unawaited(syncFiveHourNotification());
    unawaited(_syncBackgroundWorker());
    _emitDomains(connection: true, quota: true);
  }

  void _setLastSelectedWorkspace(String workspaceId) {
    _lastSelectedWorkspaceId = workspaceId;
    unawaited(_kv.write(_lastWorkspaceKey, workspaceId));
  }

  WorkspaceInfo _preferredInitialWorkspace() {
    final lastId = _lastSelectedWorkspaceId;
    if (lastId != null) {
      for (final workspace in workspaces) {
        if (workspace.id == lastId) return workspace;
      }
    }
    return orderedWorkspaces.first;
  }

  void _markWorkspaceUsed(String workspaceId) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _workspaceFirstSeen.putIfAbsent(workspaceId, () => now);
    _workspaceLastUsed[workspaceId] = now;
    unawaited(_persistWorkspaceActivity());
  }

  Future<void> _persistWorkspaceActivity() async {
    await _kv.write(
      'hippo_workspace_activity',
      jsonEncode({
        'first_seen': _workspaceFirstSeen,
        'last_used': _workspaceLastUsed,
      }),
    );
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
      await _quotaLifecycle?.requestExactAlarmPermission();
      for (final q in quotas) {
        if (q.resetAt != null) {
          await _alerts.scheduleResetAlert(
            provider: q.provider,
            displayName: q.displayName,
            resetAt: q.resetAt!,
          );
        }
      }
    } else {
      await _quotaLifecycle?.cancelResetAlerts();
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

  Future<void> setBackgroundWorker(bool enabled) async {
    backgroundWorkerEnabled = enabled;
    await _kv.write('hippo_background_worker', enabled.toString());
    _emitDomains(connection: true);
    if (enabled) {
      await _alerts.ensurePermissions();
    }
    await _syncBackgroundWorker();
    if (!enabled && persistentFiveHourNotificationEnabled) {
      _lastFiveHourSig = null;
      await syncFiveHourNotification();
    }
  }

  Future<void> setDesktopTaskAlerts(bool enabled) async {
    desktopTaskAlertsEnabled = enabled;
    await _kv.write('hippo_desktop_task_alerts', enabled.toString());
    _emitDomains(connection: true);
    if (enabled) {
      await _alerts.ensurePermissions();
    }
  }

  Future<void> setAutoResumeOnQuotaReset(bool enabled) async {
    autoResumeOnQuotaReset = enabled;
    await _kv.write('hippo_auto_resume_quota', enabled.toString());
    if (!enabled) {
      pendingQuotaResumes = [];
      _quotaRestoreTimer?.cancel();
      _quotaRestoreTimer = null;
    } else {
      _scheduleQuotaRestorePoll();
    }
    _emitDomains(connection: true, chat: true);
    if (_channel != null && status == ConnectionStatus.connected) {
      _pendingAutoResumeSync = false;
      await sendRpc({
        'type': 'set_auto_resume_on_quota_reset',
        'enabled': enabled,
      });
    } else {
      _pendingAutoResumeSync = true;
    }
  }

  Future<void> cancelQuotaResume(String id) async {
    pendingQuotaResumes = pendingQuotaResumes
        .where((item) => item.id != id)
        .toList();
    _emitDomains(chat: true);
    await sendRpc({'type': 'cancel_quota_resume', 'id': id});
  }

  List<String> _normalizeToolOrder(List<String> raw) {
    final seen = <String>{};
    final next = <String>[];
    for (final id in raw) {
      final clean = id.trim().toLowerCase();
      if (clean.isNotEmpty && seen.add(clean)) {
        next.add(clean);
      }
    }
    for (final id in defaultToolOrder) {
      if (seen.add(id)) {
        next.add(id);
      }
    }
    return next;
  }

  Future<void> setToolOrder(List<String> nextOrder) async {
    toolOrder = _normalizeToolOrder(nextOrder);
    await _kv.write(_toolOrderKey, jsonEncode(toolOrder));
    _emitDomains(connection: true, quota: true, chat: true);
  }

  Future<void> resetToolOrder() => setToolOrder(defaultToolOrder);

  Future<void> setFileReadLimitMb(int mb) async {
    final clamped = mb.clamp(minFileReadLimitMb, maxFileReadLimitMb);
    if (clamped == fileReadLimitMb &&
        (await _kv.read('hippo_file_read_limit_mb')) == clamped.toString()) {
      return;
    }
    fileReadLimitMb = clamped;
    await _kv.write('hippo_file_read_limit_mb', clamped.toString());
    _emitDomains(connection: true, code: true);
  }

  Future<void> increaseFileReadLimit({int stepMb = 16}) =>
      setFileReadLimitMb(fileReadLimitMb + stepMb);

  String _workerStatusLabel() {
    final hostName = pairedHost?.hostName;
    return switch (status) {
      ConnectionStatus.connected =>
        hostName != null
            ? 'HippO • Connected ($hostName)'
            : 'HippO • Connected',
      ConnectionStatus.connecting => 'HippO • Connecting...',
      ConnectionStatus.disconnected ||
      ConnectionStatus.offline => 'HippO • Reconnecting...',
    };
  }

  Future<void> _syncBackgroundWorker() async {
    if (pairedHost != null && backgroundWorkerEnabled && !_manualDisconnect) {
      await _worker.start(statusText: _workerStatusLabel());
    } else {
      await _worker.stop();
    }
  }

  void onAppPaused() {
    unawaited(_persistQuotaSnapshot());
    unawaited(_syncBackgroundWorker());
  }

  void onAppResumed() {
    unawaited(_syncBackgroundWorker());
    if (pairedHost == null || _manualDisconnect) return;
    unawaited(_checkElapsedQuotaResets());
    unawaited(syncFiveHourNotification());
    if (status == ConnectionStatus.connecting) {
      final started = _connectStartedAt;
      if (started != null &&
          DateTime.now().difference(started) >= const Duration(seconds: 2)) {
        _reconnectTimer?.cancel();
        _reconnectAttempts = 0;
        unawaited(connect(isAutoReconnect: true));
      }
      return;
    }
    if (status != ConnectionStatus.connected) {
      _reconnectTimer?.cancel();
      _reconnectAttempts = 0;
      unawaited(connect(isAutoReconnect: true));
      return;
    }
    _sendKeepalivePing(timeout: resumePongTimeout);
    final lastPoll = _lastQuotaPollAt;
    if (lastPoll == null ||
        DateTime.now().difference(lastPoll) >= quotaPollInterval) {
      _pollQuotasIfConnected();
    }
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
    await _kv.delete(_lastWorkspaceKey);
    pairedHost = null;
    _setStatusMessage(null);
    workspaces = [];
    selectedWorkspaceId = null;
    _lastSelectedWorkspaceId = null;
    daemonVersion = null;
    quotas = [];
    quotasLoading = false;
    workspacesLoading = false;
    conversationsLoading = false;
    currentEntries = [];
    currentTreePath = '';
    treeLoading = false;
    openFile = null;
    fileLoading = false;
    openFileTargetLine = null;
    openFileTargetEndLine = null;
    currentDiff = null;
    gitHistory = null;
    gitHistoryLoading = false;
    _daemonSupportsGitHistory = false;
    diffFileCache.clear();
    loadingDiffFileKey = null;
    lastCodeError = null;
    _pendingSavePath = null;
    _pendingSaveContent = null;
    _resetChatState();
    conversations = [];
    pinnedConversationIds = [];
    _sessionSettings.clear();
    _pendingRequestSettings.clear();
    _sessionQueues.clear();
    await _kv.delete('hippo_pinned_conversations');
    await _kv.delete('hippo_session_settings');
    await _kv.delete('hippo_session_queues');
    pendingApprovals.clear();
    pendingQuotaResumes = [];
    _exhaustedQuotaAdapters.clear();
    _quotaRestoreTimer?.cancel();
    _quotaRestoreTimer = null;
    previewPorts = [];
    previewPortsLoading = false;
    _failPendingProxyRequests('Session cleared');
    _lastFiveHourSig = null;
    _quotaResetRefreshTimer?.cancel();
    _quotaResetRefreshTimer = null;
    _notifiedQuotaResets.clear();
    await _kv.delete(_quotaSnapshotKey);
    await _kv.delete(_quotaResetNotifiedKey);
    await _quotaLifecycle?.scheduleQuotaRefresh(null);
    await _quotaLifecycle?.cancelResetAlerts();
    await _alerts.clearPersistentFiveHourQuota();
    await _alerts.clearEventNotification(_connectionBrokenNotifId);
    _emitDomains(
      connection: true,
      quota: true,
      chat: true,
      code: true,
      approvals: true,
      browser: true,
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
        .where((u) => u.isNotEmpty && !isLoopbackUrl(u) && isValidWsUrl(u))
        .toList();
    final rawRelay = relayUrl?.trim();
    final cleanedRelay =
        (rawRelay != null && rawRelay.isNotEmpty && isValidWsUrl(rawRelay))
        ? rawRelay
        : null;
    final updated = host.copyWith(
      directUrls: cleanedDirect,
      relayUrl: () => cleanedRelay,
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
    List<String> urls, {
    required bool Function() isCancelled,
  }) async {
    final uniqueUrls = <String>[];
    for (final raw in urls) {
      final trimmed = raw.trim();
      if (trimmed.isNotEmpty && !uniqueUrls.contains(trimmed)) {
        uniqueUrls.add(trimmed);
      }
    }
    if (uniqueUrls.isEmpty || isCancelled()) {
      return (ws: null, lastError: null);
    }

    final completer = Completer<WebSocketChannel?>();
    WebSocketChannel? winnerChannel;
    var remaining = uniqueUrls.length;
    final errors = <String, String>{};

    void closeUnusedChannel(WebSocketChannel ch) {
      unawaited(
        ch.ready
            .then((_) {
              if (!identical(winnerChannel, ch)) {
                unawaited(
                  ch.sink
                      .close()
                      .timeout(const Duration(seconds: 1), onTimeout: () {})
                      .catchError((_) {}),
                );
              }
            })
            .catchError((_) {}),
      );
    }

    for (final rawUrl in uniqueUrls) {
      final isTls = rawUrl.toLowerCase().startsWith('wss://');
      final timeout = Duration(seconds: isTls ? 6 : 5);
      () async {
        WebSocketChannel? ch;
        try {
          if (isCancelled()) return;
          debugPrint('HippoClient: dialing $rawUrl');
          ch = WebSocketChannel.connect(Uri.parse(rawUrl));
          // Prevent unhandled async error if ch.ready fails after timeout.
          unawaited(ch.ready.catchError((_) {}));
          await ch.ready.timeout(timeout);
          if (!isCancelled() && !completer.isCompleted) {
            winnerChannel = ch;
            debugPrint('HippoClient: connected $rawUrl');
            completer.complete(ch);
            return;
          }
          closeUnusedChannel(ch);
        } catch (e) {
          debugPrint('HippoClient: dial failed $rawUrl ($e)');
          errors[rawUrl] = e.toString();
          if (ch != null) {
            closeUnusedChannel(ch);
          }
        } finally {
          remaining -= 1;
          if (remaining == 0 && !completer.isCompleted) {
            completer.complete(null);
          }
        }
      }();
    }

    final winner = await completer.future;
    final summary = errors.isEmpty
        ? null
        : errors.entries.map((e) => '${e.key} (${e.value})').join('; ');
    return (ws: winner, lastError: summary);
  }

  Future<void> connect({
    String? pairingSecret,
    bool isAutoReconnect = false,
  }) async {
    final host = pairedHost;
    if (host == null || _clientId == null || _clientKeyPair == null) return;

    final epoch = ++_connectEpoch;
    _manualDisconnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (!isAutoReconnect) {
      _reconnectAttempts = 0;
      _notifiedConnectionLost = false;
    }

    await _closeTransportOnly(preserveData: true, expectedEpoch: epoch);
    if (epoch != _connectEpoch || _manualDisconnect) return;

    status = ConnectionStatus.connecting;
    _connectStartedAt = DateTime.now();
    _setStatusMessage(null);
    unawaited(_syncBackgroundWorker());
    _emitDomains(connection: true);

    final nonLoopbackDirect = host.directUrls
        .where(
          (u) => u.trim().isNotEmpty && (_allowLoopback || !isLoopbackUrl(u)),
        )
        .toList();
    final hasRelay = host.relayUrl != null && host.relayUrl!.trim().isNotEmpty;
    final preferRelay =
        mode == ConnectionMode.relay || nonLoopbackDirect.isEmpty;

    if (nonLoopbackDirect.isEmpty && !hasRelay) {
      status = ConnectionStatus.offline;
      _connectStartedAt = null;
      quotas = [];
      adapters = [];
      _setStatusMessage(
        'No reachable remote/LAN or relay endpoint configured. Add a LAN/Tailscale or Relay URL in Settings.',
        isError: true,
      );
      _emitDomains(connection: true, quota: true, chat: true);
      return;
    }

    WebSocketChannel? connectedWs;
    bool connectedViaRelay = false;
    Object? lastError;

    if (!preferRelay && nonLoopbackDirect.isNotEmpty) {
      _setStatusMessage(
        nonLoopbackDirect.length == 1
            ? 'Connecting to ${nonLoopbackDirect.first}...'
            : 'Connecting to workstation (${nonLoopbackDirect.length} routes)...',
      );
      _emitDomains(connection: true);
      final directRes = await _connectFirstDirect(
        nonLoopbackDirect,
        isCancelled: () => epoch != _connectEpoch || _manualDisconnect,
      );
      if (epoch != _connectEpoch || _manualDisconnect) {
        if (directRes.ws != null) {
          unawaited(
            directRes.ws!.sink
                .close()
                .timeout(const Duration(seconds: 1), onTimeout: () {})
                .catchError((_) {}),
          );
        }
        return;
      }
      connectedWs = directRes.ws;
      lastError = directRes.lastError;
    }

    if (connectedWs == null && hasRelay) {
      final relayUrl = host.relayUrl!.trim();
      _setStatusMessage('Connecting via relay...');
      _emitDomains(connection: true);
      try {
        final ws = WebSocketChannel.connect(Uri.parse(relayUrl));
        unawaited(
          ws.ready
              .then((_) {
                if (epoch != _connectEpoch || _manualDisconnect) {
                  unawaited(
                    ws.sink
                        .close()
                        .timeout(const Duration(seconds: 1), onTimeout: () {})
                        .catchError((_) {}),
                  );
                }
              })
              .catchError((_) {}),
        );
        await ws.ready.timeout(const Duration(seconds: 8));
        if (epoch != _connectEpoch || _manualDisconnect) {
          unawaited(
            ws.sink
                .close()
                .timeout(const Duration(seconds: 1), onTimeout: () {})
                .catchError((_) {}),
          );
          return;
        }
        connectedWs = ws;
        connectedViaRelay = true;
      } catch (e) {
        lastError = e;
      }
    }

    if (epoch != _connectEpoch || _manualDisconnect) {
      if (connectedWs != null) {
        unawaited(connectedWs.sink.close().catchError((_) {}));
      }
      return;
    }

    _isRelay = connectedViaRelay;

    if (connectedWs == null) {
      final tried = [
        if (!preferRelay) ...nonLoopbackDirect,
        if (hasRelay) host.relayUrl!.trim(),
      ];
      _handleUnexpectedDisconnect(
        'Cannot reach host (${tried.join(', ')}): $lastError',
        notifReason: 'Could not reach host',
        offline: true,
        clearCachedData: !isAutoReconnect && quotas.isEmpty,
      );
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
      if (epoch != _connectEpoch || _manualDisconnect) {
        unawaited(connectedWs.sink.close().catchError((_) {}));
        return;
      }
      _pendingHandshake = hs.pending;
      _pendingRelayInitJson = _isRelay ? hs.initJson : null;

      _handshakeTimer?.cancel();
      _handshakeTimer = Timer(const Duration(seconds: 10), () {
        if (epoch == _connectEpoch &&
            !_manualDisconnect &&
            _pendingHandshake != null &&
            status == ConnectionStatus.connecting) {
          unawaited(
            _closeTransportOnly(preserveData: true, expectedEpoch: epoch),
          );
          _handleUnexpectedDisconnect(
            'Handshake timed out waiting for desktop response',
            notifReason: 'Handshake timed out',
            offline: true,
          );
        }
      });

      _sub = connectedWs.stream.listen(
        (raw) => _onRawMessage(raw, epoch),
        onError: (e) {
          if (epoch != _connectEpoch || _manualDisconnect) return;
          debugPrint('HippoClient: socket error ($e)');
          unawaited(
            _closeTransportOnly(preserveData: true, expectedEpoch: epoch),
          );
          _handleUnexpectedDisconnect(
            e.toString(),
            notifReason: 'Connection error: $e',
            offline: true,
          );
        },
        onDone: () {
          if (epoch != _connectEpoch || _manualDisconnect) return;
          debugPrint(
            'HippoClient: socket closed (status=$status, msg=$statusMessage)',
          );
          final wasActive =
              status == ConnectionStatus.connected ||
              status == ConnectionStatus.connecting;
          unawaited(
            _closeTransportOnly(preserveData: true, expectedEpoch: epoch),
          );
          if (wasActive) {
            _handleUnexpectedDisconnect(
              statusMessage ?? 'Connection closed',
              notifReason: 'Workstation connection lost',
              offline: false,
            );
          }
        },
      );

      if (!_isRelay) {
        connectedWs.sink.add(
          jsonEncode({'kind': 'handshake_init', ...hs.initJson}),
        );
      }
    } catch (e) {
      if (epoch != _connectEpoch || _manualDisconnect) return;
      _handshakeTimer?.cancel();
      _cancelBackgroundTimers();
      _handleUnexpectedDisconnect(
        'Connect failed: $e',
        notifReason: 'Connection failed: $e',
        offline: true,
      );
    }
  }

  void _handleUnexpectedDisconnect(
    String message, {
    required String notifReason,
    required bool offline,
    bool clearCachedData = false,
  }) {
    _cancelBackgroundTimers();
    _connectStartedAt = null;
    if (clearCachedData) {
      quotas = [];
      quotasLoading = false;
      adapters = [];
    }
    status = offline ? ConnectionStatus.offline : ConnectionStatus.disconnected;
    _setStatusMessage(message, isError: true);
    _scheduleReconnect();
    unawaited(_worker.updateStatus(_workerStatusLabel()));
    _notifyConnectionBroken(notifReason);
    _emitDomains(
      connection: true,
      quota: clearCachedData,
      chat: clearCachedData,
    );
  }

  void _scheduleReconnect() {
    if (_manualDisconnect || pairedHost == null) return;
    if (_reconnectTimer?.isActive ?? false) return;
    final idx = _reconnectAttempts.clamp(
      0,
      _reconnectBackoffSeconds.length - 1,
    );
    final delay = Duration(seconds: _reconnectBackoffSeconds[idx]);
    _reconnectAttempts += 1;
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (!_manualDisconnect && pairedHost != null) {
        unawaited(connect(isAutoReconnect: true));
      }
    });
  }

  void _cancelBackgroundTimers() {
    _backgroundTimersActive = false;
    _quotaPollTimer?.cancel();
    _quotaPollTimer = null;
    _pingTimer?.cancel();
    _pingTimer = null;
    _pongTimeoutTimer?.cancel();
    _pongTimeoutTimer = null;
    _pongDeadline = null;
    _fiveHourRefreshTimer?.cancel();
    _fiveHourRefreshTimer = null;
    _quotaResetRefreshTimer?.cancel();
    _quotaResetRefreshTimer = null;
  }

  void _startBackgroundTimers() {
    _cancelBackgroundTimers();
    _backgroundTimersActive = true;
    _pingTimer = Timer.periodic(
      keepalivePingInterval,
      (_) => _sendKeepalivePing(),
    );
    _quotaPollTimer = Timer.periodic(
      quotaPollInterval,
      (_) => _pollQuotasIfConnected(),
    );
    unawaited(_scheduleQuotaResetRefresh());
    // Keep the ongoing quota notification countdown fresh while the engine is
    // alive in the background (including when the app UI is closed).
    _fiveHourRefreshTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (persistentFiveHourNotificationEnabled && quotas.isNotEmpty) {
        unawaited(syncFiveHourNotification());
      }
    });
  }

  void _sendKeepalivePing({Duration timeout = keepalivePongTimeout}) {
    if (status != ConnectionStatus.connected || _channel == null) return;
    final candidateDeadline = DateTime.now().add(timeout);
    final currentDeadline = _pongDeadline;
    if (!(_pongTimeoutTimer?.isActive ?? false) ||
        currentDeadline == null ||
        candidateDeadline.isBefore(currentDeadline)) {
      _pongTimeoutTimer?.cancel();
      _pongDeadline = candidateDeadline;
      _pongTimeoutTimer = Timer(timeout, _onKeepaliveTimeout);
    }
    unawaited(sendRpc({'type': 'ping'}));
  }

  void _onKeepaliveTimeout() {
    if (_manualDisconnect || status != ConnectionStatus.connected) return;
    final epoch = _connectEpoch;
    debugPrint('HippoClient: keepalive pong timed out; reconnecting');
    unawaited(_closeTransportOnly(preserveData: true, expectedEpoch: epoch));
    _handleUnexpectedDisconnect(
      'Connection timed out',
      notifReason: 'Workstation timed out',
      offline: false,
    );
  }

  Future<void> requestQuotas() {
    final wsId = selectedWorkspaceId;
    return sendRpc({'type': 'get_quotas', 'workspace_id': ?wsId});
  }

  void _pollQuotasIfConnected() {
    if (status != ConnectionStatus.connected || _channel == null) return;
    _lastQuotaPollAt = DateTime.now();
    unawaited(requestQuotas());
  }

  Future<void> _persistQuotaSnapshot() async {
    if (quotas.isEmpty) return;
    try {
      await _kv.write(
        _quotaSnapshotKey,
        jsonEncode({
          'saved_at': DateTime.now().toUtc().toIso8601String(),
          'quotas': quotas.map((q) => q.toJson()).toList(),
        }),
      );
    } catch (e) {
      debugPrint('HippoClient: failed to persist quota snapshot: $e');
    }
  }

  Future<void> _restoreQuotaSnapshot() async {
    try {
      final raw = await _kv.read(_quotaSnapshotKey);
      if (raw == null || raw.isEmpty) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final restored = (map['quotas'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(QuotaStatus.fromJson)
          .toList();
      if (restored.isEmpty) return;
      quotas = restored;
      if (quotaResetAlertsEnabled) {
        for (final q in quotas) {
          final reset = q.resetAt;
          if (reset != null) {
            unawaited(
              _alerts.scheduleResetAlert(
                provider: q.provider,
                displayName: q.displayName,
                resetAt: reset,
              ),
            );
          }
        }
      }
      _emitDomains(quota: true);
    } catch (e) {
      debugPrint('HippoClient: ignoring corrupt quota snapshot cache: $e');
    }
  }

  Future<void> _loadNotifiedQuotaResets() async {
    try {
      final raw = await _kv.read(_quotaResetNotifiedKey);
      if (raw == null || raw.isEmpty) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      _notifiedQuotaResets
        ..clear()
        ..addEntries(
          map.entries.map((e) => MapEntry(e.key, e.value.toString())),
        );
    } catch (_) {
      _notifiedQuotaResets.clear();
    }
  }

  Future<void> _saveNotifiedQuotaResets() async {
    try {
      await _kv.write(_quotaResetNotifiedKey, jsonEncode(_notifiedQuotaResets));
    } catch (_) {}
  }

  Future<void> _checkElapsedQuotaResets() async {
    if (quotas.isEmpty) return;
    final now = DateTime.now();
    var changed = false;
    var notifiedChanged = false;
    final updated = <QuotaStatus>[];
    for (final q in quotas) {
      final reset = q.resetAt;
      if (reset == null) {
        updated.add(q);
        continue;
      }
      if (reset.add(quotaResetGrace).isAfter(now)) {
        updated.add(q);
        continue;
      }

      final rem = q.remainingPercent;
      if (rem != null && rem > 5) {
        // Snapshot already shows an active window; drop the stale reset time.
        updated.add(q.copyWith(clearResetAt: true));
        changed = true;
        continue;
      }

      final resetIso = reset.toUtc().toIso8601String();
      final elapsed = now.difference(reset);
      final recentlyElapsed = elapsed <= quotaResetCatchUpWindow;
      final alreadyNotified = _notifiedQuotaResets[q.provider] == resetIso;
      if (recentlyElapsed && !alreadyNotified) {
        _notifiedQuotaResets[q.provider] = resetIso;
        notifiedChanged = true;
        if (quotaResetAlertsEnabled) {
          await _alerts.showEventNotification(
            id: ('quota_restored:${q.provider}').hashCode,
            title: '${_shortFiveHourLabel(q)} quota restored',
            body:
                'The quota window reset while HippO was away. Tap to refresh the latest limits.',
          );
        }
      }

      // The 5-hour window is fresh again; clear the stale exhausted display
      // until the next snapshot from the workstation arrives.
      updated.add(
        q.copyWith(
          remainingPercent: 100,
          usedRequestsWindow: 0,
          estimatedTokensWindow: 0,
          clearResetAt: true,
        ),
      );
      changed = true;
    }

    if (changed) {
      quotas = updated;
      _lastFiveHourSig = null;
      _emitDomains(quota: true);
      await _persistQuotaSnapshot();
      await syncFiveHourNotification();
    }
    if (notifiedChanged) {
      await _saveNotifiedQuotaResets();
    }
    await _scheduleQuotaResetRefresh();
  }

  Future<void> _scheduleQuotaResetRefresh() async {
    _quotaResetRefreshTimer?.cancel();
    _quotaResetRefreshTimer = null;
    final now = DateTime.now();
    DateTime? earliest;
    for (final q in quotas) {
      final reset = q.resetAt;
      if (reset == null || !reset.isAfter(now)) continue;
      if (earliest == null || reset.isBefore(earliest)) {
        earliest = reset;
      }
    }
    if (earliest == null) {
      await _quotaLifecycle?.scheduleQuotaRefresh(null);
      return;
    }
    await _quotaLifecycle?.scheduleQuotaRefresh(earliest);
    if (!_backgroundTimersActive) return;
    final wait = earliest.difference(now) + const Duration(seconds: 2);
    if (wait > const Duration(days: 30)) return;
    _quotaResetRefreshTimer = Timer(wait, () {
      _quotaResetRefreshTimer = null;
      unawaited(_checkElapsedQuotaResets());
      if (status == ConnectionStatus.connected) {
        unawaited(requestQuotas());
      } else if (pairedHost != null && !_manualDisconnect) {
        unawaited(connect(isAutoReconnect: true));
      }
    });
  }

  void _notifyConnectionBroken(String reason) {
    if (_manualDisconnect || pairedHost == null || _notifiedConnectionLost) {
      return;
    }
    _notifiedConnectionLost = true;
    final hostName = pairedHost?.hostName ?? 'workstation';
    _alerts.showEventNotification(
      id: _connectionBrokenNotifId,
      title: 'Disconnected from $hostName',
      body: '$reason. Tap to reconnect.',
    );
  }

  Future<void> _closeTransportOnly({
    bool preserveData = false,
    int? expectedEpoch,
  }) async {
    if (expectedEpoch != null && expectedEpoch != _connectEpoch) return;
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    _streamNotifyTimer?.cancel();
    _streamNotifyTimer = null;
    _cancelBackgroundTimers();
    final sub = _sub;
    _sub = null;
    final ch = _channel;
    _channel = null;
    _cipher = null;
    _pendingHandshake = null;
    _pendingRelayInitJson = null;
    _sendChain = Future<void>.value();
    _failPendingProxyRequests('Connection closed');
    if (!preserveData) {
      quotas = [];
      quotasLoading = false;
      workspacesLoading = false;
      conversationsLoading = false;
      daemonVersion = null;
      adapters = [];
    }
    if (expectedEpoch == null || expectedEpoch == _connectEpoch) {
      status = ConnectionStatus.disconnected;
    }
    if (sub != null) {
      await sub
          .cancel()
          .timeout(const Duration(seconds: 1), onTimeout: () {})
          .catchError((_) {});
    }
    if (ch != null) {
      await ch.sink
          .close()
          .timeout(const Duration(seconds: 1), onTimeout: () {})
          .catchError((_) {});
    }
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _connectEpoch += 1;
    _connectStartedAt = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempts = 0;
    _notifiedConnectionLost = false;
    _quotaResetRefreshTimer?.cancel();
    _quotaResetRefreshTimer = null;
    await _quotaLifecycle?.scheduleQuotaRefresh(null);
    await _closeTransportOnly();
    await _worker.stop();
    _emitDomains(connection: true, quota: true, chat: true);
  }

  Future<void> _onRawMessage(dynamic raw, int epoch) async {
    if (raw is! String || epoch != _connectEpoch || _manualDisconnect) return;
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
            if (epoch != _connectEpoch || _manualDisconnect || _channel != ch) {
              return;
            }
            final sigB64 = await signRelayClientAuth(
              hostId: host.hostId,
              clientId: _clientId!,
              clientEdKeyPair: kp,
              nonceB64: nonceB64,
            );
            if (epoch != _connectEpoch || _manualDisconnect || _channel != ch) {
              return;
            }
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
          await _closeTransportOnly(preserveData: true, expectedEpoch: epoch);
          if (epoch != _connectEpoch || _manualDisconnect) return;
          _handleUnexpectedDisconnect(
            'Desktop host offline on relay',
            notifReason: 'Desktop host went offline on relay',
            offline: true,
          );
          return;
        }
        if (type == 'route') {
          final kind = map['kind'] as String?;
          final inner =
              jsonDecode(map['payload_json'] as String) as Map<String, dynamic>;
          if (kind == 'handshake_ack' && _pendingHandshake != null) {
            final cipher = await finishClientHandshake(
              _pendingHandshake!,
              inner,
            );
            if (epoch != _connectEpoch || _manualDisconnect) return;
            _cipher = cipher;
            _pendingHandshake = null;
            _handshakeTimer?.cancel();
            await _onSessionReady();
          } else if (kind == 'encrypted_frame' && _cipher != null) {
            try {
              await _decryptAndDispatch(EncryptedFrame.fromJson(inner));
            } catch (e) {
              // Ignore malformed or spoofed relay frames without breaking active session.
              debugPrint('HippoClient: dropped invalid relay frame: $e');
            }
          }
        }
        return;
      }

      final kind = map['kind'] as String?;
      if (kind == 'handshake_ack' && _pendingHandshake != null) {
        final cipher = await finishClientHandshake(_pendingHandshake!, map);
        if (epoch != _connectEpoch || _manualDisconnect) return;
        _cipher = cipher;
        _pendingHandshake = null;
        _handshakeTimer?.cancel();
        await _onSessionReady();
      } else if (kind == 'rejected') {
        await _closeTransportOnly(preserveData: true, expectedEpoch: epoch);
        if (epoch != _connectEpoch || _manualDisconnect) return;
        _connectStartedAt = null;
        status = ConnectionStatus.disconnected;
        _setStatusMessage('Rejected: ${map['reason']}', isError: true);
        _notifyConnectionBroken('Connection rejected: ${map['reason']}');
        _emitDomains(connection: true);
      } else if (kind == 'frame' && _cipher != null) {
        await _decryptAndDispatch(EncryptedFrame.fromJson(map));
      }
    } catch (e) {
      if (epoch != _connectEpoch || _manualDisconnect) return;
      await _closeTransportOnly(preserveData: true, expectedEpoch: epoch);
      if (epoch != _connectEpoch || _manualDisconnect) return;
      _handleUnexpectedDisconnect(
        'Handshake/protocol error: $e',
        notifReason: 'Protocol error: $e',
        offline: true,
      );
    }
  }

  Future<void> _onSessionReady() async {
    _connectStartedAt = null;
    status = ConnectionStatus.connected;
    quotasLoading = quotas.isEmpty;
    workspacesLoading = workspaces.isEmpty;
    conversationsLoading = conversations.isEmpty;
    _setStatusMessage(null);
    _reconnectAttempts = 0;
    _notifiedConnectionLost = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (pairedHost != null && pairedHost!.pairingSecret.isNotEmpty) {
      pairedHost = pairedHost!.withoutPairingSecret();
      await _kv.write('hippo_paired_host', jsonEncode(pairedHost!.toJson()));
    }
    await _alerts.clearEventNotification(_connectionBrokenNotifId);
    _startBackgroundTimers();
    _lastQuotaPollAt = DateTime.now();
    unawaited(_syncBackgroundWorker());
    unawaited(_worker.updateStatus(_workerStatusLabel()));
    _emitDomains(connection: true);
    await Future.wait([
      sendRpc({'type': 'list_workspaces'}),
      sendRpc({'type': 'list_adapters'}),
      requestQuotas(),
      if (_pendingAutoResumeSync)
        () async {
          _pendingAutoResumeSync = false;
          await sendRpc({
            'type': 'set_auto_resume_on_quota_reset',
            'enabled': autoResumeOnQuotaReset,
          });
        }(),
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
    final epoch = _connectEpoch;
    if (c == null || ch == null || host == null) return;

    final frame = await c.encrypt(utf8.encode(jsonEncode(msg)));
    if (epoch != _connectEpoch || _channel != ch || _cipher != c) return;
    try {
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
    } catch (e) {
      debugPrint('HippoClient: socket write failed ($e)');
      if (epoch == _connectEpoch &&
          !_manualDisconnect &&
          status == ConnectionStatus.connected) {
        unawaited(
          _closeTransportOnly(preserveData: true, expectedEpoch: epoch),
        );
        _handleUnexpectedDisconnect(
          'Socket write failed: $e',
          notifReason: 'Workstation connection lost',
          offline: false,
        );
      }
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
    try {
      await _handleDecodedMessage(msg);
    } catch (e) {
      debugPrint('HippoClient: failed handling message ${msg['type']}: $e');
    }
  }

  @visibleForTesting
  Future<void> handleServerMessageForTest(Map<String, dynamic> msg) =>
      _handleDecodedMessage(msg);

  Future<void> _handleDecodedMessage(Map<String, dynamic> msg) async {
    switch (msg['type'] as String?) {
      case 'pong':
        _pongTimeoutTimer?.cancel();
        _pongTimeoutTimer = null;
        _pongDeadline = null;
        break;
      case 'desktop_task_finished':
        if (desktopTaskAlertsEnabled) {
          final adapter = msg['adapter'] as String? ?? 'AI';
          final title = msg['title'] as String? ?? 'Task finished';
          final outcome = msg['outcome'] as String? ?? 'completed';
          final convId = msg['conversation_id'] as String? ?? '';
          final adapterLabel = switch (adapter) {
            'agy' => 'Antigravity',
            'opencode' => 'OpenCode',
            _ => adapter,
          };
          _alerts.showEventNotification(
            id: convId.isNotEmpty ? convId.hashCode : title.hashCode,
            title: '$adapterLabel finished on desktop',
            body: outcome == 'succeeded' || outcome == 'completed'
                ? title
                : '$title ($outcome)',
          );
        }
        if (selectedWorkspaceId != null) {
          unawaited(loadConversations());
        }
        break;
      case 'workspaces_list':
        workspacesLoading = false;
        final dv = msg['daemon_version'] as String?;
        if (dv != null && dv.trim().isNotEmpty) {
          daemonVersion = dv.trim();
        }
        if (msg.containsKey('auto_resume_on_quota_reset') &&
            !_pendingAutoResumeSync) {
          autoResumeOnQuotaReset =
              msg['auto_resume_on_quota_reset'] as bool? ?? false;
          await _kv.write(
            'hippo_auto_resume_quota',
            autoResumeOnQuotaReset.toString(),
          );
        }
        if (msg.containsKey('pending_quota_resumes')) {
          pendingQuotaResumes =
              ((msg['pending_quota_resumes'] as List?) ?? const [])
                  .whereType<Map<String, dynamic>>()
                  .map(PendingQuotaResumeInfo.fromJson)
                  .toList();
        }
        final loadedWorkspaces = (msg['workspaces'] as List)
            .map((e) => WorkspaceInfo.fromJson(e as Map<String, dynamic>))
            .toList();
        final now = DateTime.now().millisecondsSinceEpoch;
        var activityChanged = false;
        for (final workspace in loadedWorkspaces) {
          if (!_workspaceFirstSeen.containsKey(workspace.id)) {
            _workspaceFirstSeen[workspace.id] = now;
            activityChanged = true;
          }
        }
        workspaces = loadedWorkspaces;
        if (activityChanged) {
          unawaited(_persistWorkspaceActivity());
        }
        if (workspaces.isEmpty) {
          selectedWorkspaceId = null;
        } else if (selectedWorkspaceId == null) {
          final initialWorkspace = _preferredInitialWorkspace();
          selectedWorkspaceId = initialWorkspace.id;
          _setLastSelectedWorkspace(initialWorkspace.id);
          _markWorkspaceUsed(initialWorkspace.id);
          unawaited(loadTree(''));
          unawaited(loadConversations());
          unawaited(requestQuotas());
        } else if (!workspaces.any((w) => w.id == selectedWorkspaceId)) {
          final fallback = orderedWorkspaces.first;
          unawaited(selectWorkspace(fallback.id));
        }
        unawaited(loadPreviewPorts());
        _emitDomains(connection: true);
        break;
      case 'host_endpoints':
        final host = pairedHost;
        if (host != null) {
          final incomingDirect = ((msg['direct_urls'] as List?) ?? const [])
              .map((e) => e.toString().trim())
              .where(
                (u) => u.isNotEmpty && !isLoopbackUrl(u) && isValidWsUrl(u),
              )
              .toList();
          final incomingRelayRaw = (msg['relay_url'] as String?)?.trim();
          final incomingRelay =
              (incomingRelayRaw != null &&
                  incomingRelayRaw.isNotEmpty &&
                  isValidWsUrl(incomingRelayRaw))
              ? incomingRelayRaw
              : host.relayUrl;
          // Preserve non-ephemeral existing URLs while replacing stale trycloudflare.com URLs.
          final mergedDirect = <String>[
            ...incomingDirect,
            for (final u in host.directUrls)
              if (!u.contains('.trycloudflare.com') &&
                  !incomingDirect.contains(u))
                u,
          ];
          if (mergedDirect.isNotEmpty || incomingRelay != null) {
            final updated = host.copyWith(
              directUrls: mergedDirect,
              relayUrl: () => incomingRelay,
            );
            pairedHost = updated;
            await _kv.write('hippo_paired_host', jsonEncode(updated.toJson()));
            _emitDomains(connection: true);
          }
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
        _emitDomains(chat: true);
        break;
      case 'quotas_snapshot':
        quotasLoading = false;
        quotas = (msg['quotas'] as List)
            .map((e) => QuotaStatus.fromJson(e as Map<String, dynamic>))
            .toList();
        _handleQuotaSnapshotUpdated();
        unawaited(_persistQuotaSnapshot());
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
        unawaited(_checkElapsedQuotaResets());
        unawaited(syncFiveHourNotification());
        break;
      case 'auto_resume_state':
        autoResumeOnQuotaReset = msg['enabled'] as bool? ?? false;
        pendingQuotaResumes = ((msg['pending'] as List?) ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(PendingQuotaResumeInfo.fromJson)
            .toList();
        await _kv.write(
          'hippo_auto_resume_quota',
          autoResumeOnQuotaReset.toString(),
        );
        _emitDomains(connection: true, chat: true);
        break;
      case 'tree_listing':
        treeLoading = false;
        currentTreePath = msg['path'] as String? ?? '';
        currentEntries = (msg['entries'] as List)
            .map((e) => TreeEntry.fromJson(e as Map<String, dynamic>))
            .toList();
        _emitDomains(code: true);
        break;
      case 'file_content':
        fileLoading = false;
        lastCodeError = null;
        openFile = FileSnapshot(
          workspaceId: msg['workspace_id'] as String,
          path: msg['path'] as String,
          content: msg['content'] as String,
          sha256: msg['sha256'] as String,
          dirtyInIde: msg['dirty_in_ide'] as bool? ?? false,
          truncated: msg['truncated'] as bool? ?? false,
          viewKind: FileViewKind.code,
        );
        _emitDomains(code: true);
        break;
      case 'file_bytes':
        final chunk = FileBytesChunk.fromJson(msg);
        final key = '${chunk.workspaceId}\x00${chunk.path}\x00${chunk.offset}';
        final completer = _pendingFileBytesRequests.remove(key);
        if (completer != null && !completer.isCompleted) {
          completer.complete(chunk);
        }
        break;
      case 'file_write_result':
        lastCodeError = null;
        final savedPath = msg['path'] as String?;
        if (openFile != null && openFile!.path == savedPath) {
          final updatedContent = _pendingSavePath == savedPath
              ? (_pendingSaveContent ?? openFile!.content)
              : openFile!.content;
          openFile = FileSnapshot(
            workspaceId: openFile!.workspaceId,
            path: openFile!.path,
            content: updatedContent,
            sha256: msg['new_sha256'] as String,
            dirtyInIde: false,
            truncated: openFile!.truncated,
          );
          _pendingSavePath = null;
          _pendingSaveContent = null;
          _setStatusMessage('Saved ${openFile!.path}');
        }
        _emitDomains(connection: true, code: true);
        break;
      case 'diff_result':
        gitHistoryLoading = false;
        currentDiff = msg['diff'] as String? ?? '';
        _emitDomains(code: true);
        break;
      case 'git_history':
        _daemonSupportsGitHistory = true;
        gitHistoryLoading = false;
        if (msg['workspace_id'] == selectedWorkspaceId) {
          final snap = GitHistorySnapshot.fromJson(msg);
          final offset = (msg['offset'] as num?)?.toInt() ?? 0;
          if (offset > 0 && gitHistory != null) {
            final seen = gitHistory!.commits.map((c) => c.hash).toSet();
            final merged = [
              ...gitHistory!.commits,
              for (final c in snap.commits)
                if (!seen.contains(c.hash)) c,
            ];
            gitHistory = GitHistorySnapshot(
              workspaceId: snap.workspaceId,
              isGitRepo: snap.isGitRepo,
              branch: snap.branch ?? gitHistory!.branch,
              workingFiles: gitHistory!.workingFiles,
              workingDiff: gitHistory!.workingDiff,
              commits: merged,
              hasMoreCommits: snap.hasMoreCommits,
            );
          } else {
            gitHistory = snap;
            currentDiff = snap.workingDiff;
          }
        }
        _emitDomains(code: true);
        break;
      case 'commit_file_diff':
        if (msg['workspace_id'] == selectedWorkspaceId) {
          final commitHash = msg['commit_hash'] as String;
          final path = msg['path'] as String;
          final key = diffFileKey(commitHash, path);
          diffFileCache[key] = DiffFileDetail(
            workspaceId: msg['workspace_id'] as String,
            commitHash: commitHash,
            path: path,
            diff: msg['diff'] as String? ?? '',
            fileContent: msg['file_content'] as String?,
            truncated: msg['truncated'] as bool? ?? false,
          );
          if (loadingDiffFileKey == key) {
            loadingDiffFileKey = null;
          }
          _emitDomains(code: true);
        }
        break;
      case 'working_file_diff':
        if (msg['workspace_id'] == selectedWorkspaceId) {
          final path = msg['path'] as String;
          final key = diffFileKey(null, path);
          diffFileCache[key] = DiffFileDetail(
            workspaceId: msg['workspace_id'] as String,
            commitHash: null,
            path: path,
            diff: msg['diff'] as String? ?? '',
            fileContent: msg['file_content'] as String?,
            truncated: msg['truncated'] as bool? ?? false,
          );
          if (loadingDiffFileKey == key) {
            loadingDiffFileKey = null;
          }
          _emitDomains(code: true);
        }
        break;
      case 'job_accepted':
        activeJobId = msg['job_id'] as String;
        final acceptedConvId = msg['conversation_id'] as String?;
        final reqId = msg['request_id'] as String?;
        final pendingSettings = reqId != null
            ? _pendingRequestSettings.remove(reqId)
            : null;
        if (acceptedConvId != null && acceptedConvId.isNotEmpty) {
          activeConversationId = acceptedConvId;
          _setLocalConversationStatus(acceptedConvId, 'running');
          if (promptQueue.isNotEmpty) {
            _saveActiveQueue();
          }
          if (pendingSettings != null) {
            unawaited(
              _saveSessionSettings(
                acceptedConvId,
                adapter: pendingSettings.adapter,
                model: pendingSettings.model,
                mode: pendingSettings.mode,
              ),
            );
          }
        }
        _lastSeenSeq = 0;
        activeJobStatus = 'running';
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
          conversationsLoading = false;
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
        final savedSession = activeConversationId != null
            ? _sessionSettings[activeConversationId!]
            : null;
        if (savedSession != null) {
          if (savedSession.adapter.isNotEmpty) {
            selectedAdapterId = savedSession.adapter;
          } else if (loadedAdapter != null && loadedAdapter.isNotEmpty) {
            selectedAdapterId = loadedAdapter;
          }
          selectedModel = savedSession.model;
          selectedSafetyMode = savedSession.mode;
        } else {
          if (loadedAdapter != null && loadedAdapter.isNotEmpty) {
            selectedAdapterId = loadedAdapter;
          }
          selectedModel = null;
          selectedSafetyMode = ApprovalMode.autoSafe;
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
        promptQueue
          ..clear()
          ..addAll(
            activeConversationId != null
                ? (_sessionQueues[activeConversationId!] ?? const [])
                : const [],
          );
        _emitDomains(chat: true);
        if (!isPromptBusy &&
            promptQueue.isNotEmpty &&
            activeJobStatus != 'failed' &&
            activeJobStatus != 'cancelled') {
          unawaited(dispatchNextQueuedPrompt());
        }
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
        _resetChatState();
        if (statusMessage == 'Started a new chat') {
          _setStatusMessage(null);
        }
        _emitDomains(connection: true, chat: true);
        break;
      case 'preview_ports_list':
        previewPortsLoading = false;
        previewPorts = ((msg['ports'] as List?) ?? const [])
            .map((e) => PreviewPortInfo.fromJson(e as Map<String, dynamic>))
            .toList();
        if (selectedPreviewPort == null && previewPorts.isNotEmpty) {
          selectedPreviewPort = previewPorts.first.port;
        }
        _emitDomains(browser: true);
        break;
      case 'proxy_http_response':
        final resp = ProxyHttpResponse.fromJson(msg);
        final completer = _pendingProxyRequests.remove(resp.requestId);
        if (completer != null && !completer.isCompleted) {
          completer.complete(resp);
        }
        break;
      case 'error':
        final errCode = msg['code'] as String? ?? 'internal';
        final errMsg = msg['message'] as String? ?? 'Unknown error';
        _setStatusMessage('$errCode: $errMsg', isError: true);
        treeLoading = false;
        fileLoading = false;
        gitHistoryLoading = false;
        loadingDiffFileKey = null;
        _failPendingFileBytesRequests('$errCode: $errMsg');
        if (errCode == 'dirty_buffer_conflict' ||
            errCode == 'hash_mismatch' ||
            errCode == 'path_forbidden') {
          _pendingSavePath = null;
          _pendingSaveContent = null;
          lastCodeError = (code: errCode, message: errMsg);
        }
        if (activeJobId == null &&
            promptHistory.isNotEmpty &&
            promptHistory.last.status == 'running') {
          promptHistory.last.status = 'failed';
          promptHistory.last.completedAt ??= DateTime.now();
          activeJobStatus = 'failed';
        }
        _emitDomains(connection: true, chat: true, code: true);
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
        unawaited(requestQuotas());
        unawaited(loadConversations());
        previewReloadSeq++;
        _streamNotifyTimer?.cancel();
        _emitDomains(chat: true, browser: true);
        break;
      case 'error':
        final msg = ev['message'] as String? ?? 'unknown error';
        if (turn != null && _looksLikeRateLimit(msg)) {
          _exhaustedQuotaAdapters.add(turn.adapter);
          _scheduleQuotaRestorePoll();
        }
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

  static bool _looksLikeRateLimit(String msg) {
    final lower = msg.toLowerCase();
    return lower.contains('429') ||
        lower.contains('quota') ||
        lower.contains('rate limit') ||
        lower.contains('rate_limit') ||
        lower.contains('usage limit') ||
        lower.contains('too many requests') ||
        lower.contains('resource_exhausted') ||
        lower.contains('limit reached') ||
        lower.contains('credit balance');
  }

  static String _baseProviderForQuotaKey(String key) {
    final idx = key.indexOf(':');
    return idx > 0 ? key.substring(0, idx) : key;
  }

  bool _isQuotaExhaustedForAdapter(String adapterId, {String? model}) {
    final now = DateTime.now();
    final modelLower = (model ?? '').toLowerCase();
    final exactModelKey = model != null ? '$adapterId:$model' : null;
    for (final q in quotas) {
      final matches =
          q.provider == adapterId ||
          (exactModelKey != null && q.provider == exactModelKey) ||
          (adapterId == 'agy' &&
              q.provider.startsWith('agy:') &&
              ((modelLower.contains('claude') ||
                      modelLower.contains('gpt') ||
                      modelLower.contains('sonnet') ||
                      modelLower.contains('opus'))
                  ? q.provider.startsWith('agy:3p')
                  : (modelLower.contains('gemini') || modelLower.isEmpty)
                  ? q.provider.startsWith('agy:gemini')
                  : true)) ||
          (adapterId == 'claude' && q.provider.startsWith('claude:'));
      if (!matches) continue;
      final rem = q.remainingPercent;
      if (rem != null && rem <= 0.5) {
        if (q.resetAt == null || q.resetAt!.isAfter(now)) {
          return true;
        }
      }
    }
    return false;
  }

  void _scheduleQuotaRestorePoll() {
    _quotaRestoreTimer?.cancel();
    _quotaRestoreTimer = null;
    if (!autoResumeOnQuotaReset) return;
    final now = DateTime.now();
    DateTime? earliest;
    for (final q in quotas) {
      final rem = q.remainingPercent;
      final reset = q.resetAt;
      if (rem != null && rem <= 0.5 && reset != null && reset.isAfter(now)) {
        if (earliest == null || reset.isBefore(earliest)) {
          earliest = reset;
        }
      }
    }
    if (earliest == null) return;
    final wait = earliest.difference(now) + const Duration(seconds: 5);
    if (wait > const Duration(hours: 24)) return;
    _quotaRestoreTimer = Timer(wait, () {
      _quotaRestoreTimer = null;
      if (status == ConnectionStatus.connected) {
        unawaited(requestQuotas());
      }
    });
  }

  void _handleQuotaSnapshotUpdated() {
    final now = DateTime.now();
    final stillExhausted = <String>{};
    for (final q in quotas) {
      final rem = q.remainingPercent;
      if (rem != null &&
          rem <= 0.5 &&
          (q.resetAt == null || q.resetAt!.isAfter(now))) {
        stillExhausted.add(_baseProviderForQuotaKey(q.provider));
      }
    }

    final restored = _exhaustedQuotaAdapters
        .where((adapterId) => !stillExhausted.contains(adapterId))
        .toList();
    _exhaustedQuotaAdapters
      ..clear()
      ..addAll(stillExhausted);

    _scheduleQuotaRestorePoll();

    if (!autoResumeOnQuotaReset || isPromptBusy || promptQueue.isEmpty) {
      return;
    }
    final next = promptQueue.first;
    final hasPendingDaemonContinue =
        activeConversationId != null &&
        pendingQuotaResumes.any(
          (r) => r.conversationId == activeConversationId,
        );
    if (hasPendingDaemonContinue) return;

    final wasExhaustedAndRestored =
        restored.contains(next.adapterId) &&
        !_isQuotaExhaustedForAdapter(next.adapterId, model: next.model);
    if (wasExhaustedAndRestored) {
      unawaited(dispatchNextQueuedPrompt());
    }
  }

  void _resetChatState() {
    activeConversationId = null;
    activeJobId = null;
    _lastSeenSeq = 0;
    promptHistory.clear();
    promptQueue.clear();
    activeJobStatus = 'idle';
  }

  Future<void> _saveSessionSettings(
    String conversationId, {
    required String adapter,
    required String? model,
    required ApprovalMode mode,
  }) async {
    _sessionSettings[conversationId] = (
      adapter: adapter,
      model: model,
      mode: mode,
    );
    await _persistSessionSettings();
  }

  Future<void> _persistSessionQueues() async {
    final payload = <String, dynamic>{
      for (final e in _sessionQueues.entries)
        if (e.value.isNotEmpty) e.key: e.value.map((q) => q.toJson()).toList(),
    };
    await _kv.write('hippo_session_queues', jsonEncode(payload));
  }

  void _saveActiveQueue() {
    final convId = activeConversationId;
    if (convId == null || convId.isEmpty) return;
    if (promptQueue.isEmpty) {
      if (_sessionQueues.remove(convId) != null) {
        unawaited(_persistSessionQueues());
      }
      return;
    }
    _sessionQueues[convId] = List<QueuedPrompt>.of(promptQueue);
    unawaited(_persistSessionQueues());
  }

  Future<void> _persistSessionSettings() async {
    final payload = <String, dynamic>{
      for (final e in _sessionSettings.entries)
        e.key: {
          'adapter': e.value.adapter,
          'model': e.value.model,
          'mode': e.value.mode.wireValue,
        },
    };
    await _kv.write('hippo_session_settings', jsonEncode(payload));
  }

  void selectAdapter(String adapterId) {
    if (selectedAdapterId == adapterId) return;
    selectedAdapterId = adapterId;
    selectedModel = null;
    if (activeConversationId != null) {
      unawaited(
        _saveSessionSettings(
          activeConversationId!,
          adapter: selectedAdapterId,
          model: selectedModel,
          mode: selectedSafetyMode,
        ),
      );
    }
    _emitDomains(chat: true);
  }

  void selectModel(String? model) {
    if (selectedModel == model) return;
    selectedModel = model;
    if (activeConversationId != null) {
      unawaited(
        _saveSessionSettings(
          activeConversationId!,
          adapter: selectedAdapterId,
          model: selectedModel,
          mode: selectedSafetyMode,
        ),
      );
    }
    _emitDomains(chat: true);
  }

  void selectSafetyMode(ApprovalMode mode) {
    if (selectedSafetyMode == mode) return;
    selectedSafetyMode = mode;
    if (activeConversationId != null) {
      unawaited(
        _saveSessionSettings(
          activeConversationId!,
          adapter: selectedAdapterId,
          model: selectedModel,
          mode: selectedSafetyMode,
        ),
      );
    }
    _emitDomains(chat: true);
  }

  Future<void> selectWorkspace(String workspaceId) async {
    if (selectedWorkspaceId == workspaceId) {
      if (_lastSelectedWorkspaceId != workspaceId) {
        _setLastSelectedWorkspace(workspaceId);
      }
      return;
    }
    _saveActiveQueue();
    selectedWorkspaceId = workspaceId;
    _setLastSelectedWorkspace(workspaceId);
    _markWorkspaceUsed(workspaceId);
    _resetChatState();
    conversations = [];
    currentEntries = [];
    currentTreePath = '';
    openFile = null;
    openFileTargetLine = null;
    openFileTargetEndLine = null;
    currentDiff = null;
    gitHistory = null;
    diffFileCache.clear();
    loadingDiffFileKey = null;
    lastCodeError = null;
    _emitDomains(connection: true, chat: true, code: true);
    await Future.wait([loadTree(''), loadConversations(), requestQuotas()]);
  }

  Future<void> loadConversations() async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    await sendRpc({'type': 'list_conversations', 'workspace_id': wsId});
  }

  Future<void> loadConversation(String conversationId) async {
    _saveActiveQueue();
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
        if (conv.id == conversationId) conv.copyWith(title: trimmed) else conv,
    ];
    _emitDomains(chat: true);
    await sendRpc({
      'type': 'rename_conversation',
      'conversation_id': conversationId,
      'title': trimmed,
    });
  }

  bool isConversationPinned(String conversationId) =>
      pinnedConversationIds.contains(conversationId);

  List<ConversationSummary> get orderedConversations {
    if (conversations.isEmpty) return const [];
    final seen = <String>{};
    final unique = <ConversationSummary>[
      for (final c in conversations)
        if (seen.add(c.id)) c,
    ];
    if (pinnedConversationIds.isEmpty) {
      return unique;
    }
    final byId = {for (final c in unique) c.id: c};
    final pinned = <ConversationSummary>[];
    final pinnedSet = <String>{};
    for (final id in pinnedConversationIds) {
      final conv = byId[id];
      if (conv != null && pinnedSet.add(id)) {
        pinned.add(conv);
      }
    }
    if (pinned.isEmpty) return unique;
    return [
      ...pinned,
      for (final c in unique)
        if (!pinnedSet.contains(c.id)) c,
    ];
  }

  Future<bool> togglePinConversation(String conversationId) async {
    final next = [...pinnedConversationIds];
    if (next.contains(conversationId)) {
      next.remove(conversationId);
    } else {
      if (next.length >= maxPinnedConversations) {
        return false;
      }
      next.insert(0, conversationId);
    }
    pinnedConversationIds = next;
    await _kv.write('hippo_pinned_conversations', jsonEncode(next));
    _emitDomains(chat: true);
    return true;
  }

  Future<void> deleteConversation(String conversationId) async {
    conversations = conversations
        .where((conv) => conv.id != conversationId)
        .toList();
    if (pinnedConversationIds.contains(conversationId)) {
      pinnedConversationIds = pinnedConversationIds
          .where((id) => id != conversationId)
          .toList();
      await _kv.write(
        'hippo_pinned_conversations',
        jsonEncode(pinnedConversationIds),
      );
    }
    if (_sessionSettings.remove(conversationId) != null) {
      await _persistSessionSettings();
    }
    if (_sessionQueues.remove(conversationId) != null) {
      await _persistSessionQueues();
    }
    if (activeConversationId == conversationId) {
      _resetChatState();
    }
    _emitDomains(chat: true);
    await sendRpc({
      'type': 'delete_conversation',
      'conversation_id': conversationId,
    });
  }

  Future<void> startNewChat() async {
    _saveActiveQueue();
    _resetChatState();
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
    List<PromptImageAttachment> images = const [],
    List<PromptFileAttachment> files = const [],
  }) {
    final item = QueuedPrompt(
      id: _uuid.v4(),
      prompt: prompt.trim(),
      mode: mode,
      includeIdeContext: includeIdeContext,
      adapterId: adapterId ?? selectedAdapterId,
      model: model,
      images: List<PromptImageAttachment>.unmodifiable(images),
      files: List<PromptFileAttachment>.unmodifiable(files),
    );
    promptQueue.add(item);
    _saveActiveQueue();
    _emitDomains(chat: true);
    return item;
  }

  void updateQueuedPrompt(String id, {String? prompt, ApprovalMode? mode}) {
    for (final item in promptQueue) {
      if (item.id == id) {
        if (prompt != null && prompt.trim().isNotEmpty) {
          item.prompt = prompt.trim();
        }
        if (mode != null) {
          item.mode = mode;
        }
        _saveActiveQueue();
        _emitDomains(chat: true);
        return;
      }
    }
  }

  void updateQueuedPromptModel(String id, String? modelId) {
    for (final item in promptQueue) {
      if (item.id == id) {
        item.model = modelId;
        _saveActiveQueue();
        _emitDomains(chat: true);
        return;
      }
    }
  }

  void deleteQueuedPrompt(String id) {
    final before = promptQueue.length;
    promptQueue.removeWhere((item) => item.id == id);
    if (promptQueue.length != before) {
      _saveActiveQueue();
      _emitDomains(chat: true);
    }
  }

  void reorderQueuedPrompts(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= promptQueue.length) return;
    if (newIndex > oldIndex) newIndex -= 1;
    if (newIndex < 0 ||
        newIndex >= promptQueue.length ||
        newIndex == oldIndex) {
      return;
    }
    final moved = promptQueue.removeAt(oldIndex);
    promptQueue.insert(newIndex, moved);
    _saveActiveQueue();
    _emitDomains(chat: true);
  }

  Future<void> dispatchNextQueuedPrompt() async {
    if (isPromptBusy || promptQueue.isEmpty) return;
    final next = promptQueue.removeAt(0);
    _saveActiveQueue();
    _emitDomains(chat: true);
    await runPrompt(
      next.prompt,
      next.mode,
      next.includeIdeContext,
      adapterOverride: next.adapterId,
      modelOverride: next.model,
      useModelOverride: true,
      images: next.images,
      files: next.files,
    );
  }

  Future<void> runPrompt(
    String prompt,
    ApprovalMode approvalMode,
    bool includeIdeContext, {
    String? adapterOverride,
    String? modelOverride,
    bool useModelOverride = false,
    String? conversationIdOverride,
    List<PromptImageAttachment> images = const [],
    List<PromptFileAttachment> files = const [],
  }) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    final effectiveAdapter = adapterOverride ?? selectedAdapterId;
    final effectiveModel = useModelOverride ? modelOverride : selectedModel;
    final effectiveConvId = conversationIdOverride ?? activeConversationId;
    final reqId = _uuid.v4();
    _pendingRequestSettings[reqId] = (
      adapter: effectiveAdapter,
      model: effectiveModel,
      mode: approvalMode,
    );
    if (effectiveConvId != null) {
      unawaited(
        _saveSessionSettings(
          effectiveConvId,
          adapter: effectiveAdapter,
          model: effectiveModel,
          mode: approvalMode,
        ),
      );
    }
    final displayPrompt =
        prompt.trim().isEmpty && (images.isNotEmpty || files.isNotEmpty)
        ? (images.isNotEmpty && files.isEmpty
              ? '[Image attachment]'
              : '[File attachment]')
        : prompt;
    promptHistory.add(
      PromptTurn(
        requestId: reqId,
        adapter: effectiveAdapter,
        model: effectiveModel,
        prompt: displayPrompt,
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
      'conversation_id': effectiveConvId,
      'prompt': prompt,
      'mode': approvalMode.wireValue,
      'include_ide_context': includeIdeContext,
      if (images.isNotEmpty) 'images': images.map((e) => e.toJson()).toList(),
      if (files.isNotEmpty) 'files': files.map((e) => e.toJson()).toList(),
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

  void _failPendingFileBytesRequests(String reason) {
    if (_pendingFileBytesRequests.isEmpty) return;
    final entries = _pendingFileBytesRequests.entries.toList();
    _pendingFileBytesRequests.clear();
    for (final entry in entries) {
      if (!entry.value.isCompleted) {
        entry.value.completeError(StateError(reason));
      }
    }
  }

  void _failPendingProxyRequests(String reason) {
    _failPendingFileBytesRequests(reason);
    if (_pendingProxyRequests.isEmpty) return;
    final entries = _pendingProxyRequests.entries.toList();
    _pendingProxyRequests.clear();
    for (final entry in entries) {
      if (!entry.value.isCompleted) {
        entry.value.complete(
          ProxyHttpResponse(
            requestId: entry.key,
            status: 502,
            headers: const [],
            bodyB64: '',
            truncated: false,
            error: reason,
          ),
        );
      }
    }
  }

  Future<void> loadPreviewPorts() async {
    if (status != ConnectionStatus.connected && debugOnSendRpc == null) return;
    previewPortsLoading = true;
    _emitDomains(browser: true);
    await sendRpc({'type': 'list_preview_ports'});
  }

  void selectPreviewPort(int port) {
    selectedPreviewPort = port;
    _emitDomains(browser: true);
  }

  Future<ProxyHttpResponse> sendProxyHttpRequest({
    required int port,
    required String method,
    required String pathAndQuery,
    required List<HttpHeaderEntry> headers,
    required String bodyB64,
  }) async {
    if (status != ConnectionStatus.connected && debugOnSendRpc == null) {
      return ProxyHttpResponse(
        requestId: '',
        status: 503,
        headers: const [],
        bodyB64: '',
        truncated: false,
        error: 'Workstation is not connected',
      );
    }
    final reqId = _uuid.v4();
    final completer = Completer<ProxyHttpResponse>();
    _pendingProxyRequests[reqId] = completer;
    await sendRpc({
      'type': 'proxy_http_request',
      'request_id': reqId,
      'port': port,
      'method': method,
      'path_and_query': pathAndQuery,
      'headers': headers.map((h) => h.toJson()).toList(),
      'body_b64': bodyB64,
    });
    return completer.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        _pendingProxyRequests.remove(reqId);
        return ProxyHttpResponse(
          requestId: reqId,
          status: 504,
          headers: const [],
          bodyB64: '',
          truncated: false,
          error: 'Preview request timed out on localhost:$port',
        );
      },
    );
  }

  Future<void> sendCorrectionPrompt({
    required String prompt,
    required String routeLabel,
    Map<String, dynamic>? selectedElement,
    List<String> consoleLogs = const [],
    Uint8List? screenshotPng,
    bool newChat = false,
    String? targetConversationId,
  }) async {
    final trimmed = prompt.trim();
    final hasScreenshot = screenshotPng != null && screenshotPng.isNotEmpty;
    if (trimmed.isEmpty && !hasScreenshot) return;

    if (newChat) {
      await startNewChat();
    } else if (targetConversationId != null &&
        targetConversationId != activeConversationId) {
      await loadConversation(targetConversationId);
    }

    final buf = StringBuffer();
    buf.writeln('[Browser Preview Feedback]');
    buf.writeln('URL: $routeLabel');
    if (selectedElement != null) {
      final sel = selectedElement['selector'] ?? '';
      final tag = selectedElement['tag'] ?? '';
      final txt = (selectedElement['text'] as String? ?? '').trim();
      final w = selectedElement['width'];
      final h = selectedElement['height'];
      buf.writeln('Selected Element: `$tag` selector `$sel` (${w}x$h px)');
      if (txt.isNotEmpty) {
        final shortTxt = txt.length > 140 ? '${txt.substring(0, 140)}...' : txt;
        buf.writeln('Element Text: "$shortTxt"');
      }
    }
    if (consoleLogs.isNotEmpty) {
      buf.writeln('Console Output:');
      for (final line in consoleLogs.take(12)) {
        buf.writeln('  - $line');
      }
    }
    if (trimmed.isNotEmpty) {
      buf.writeln();
      buf.write(trimmed);
    }

    final images = <PromptImageAttachment>[
      if (hasScreenshot)
        PromptImageAttachment(
          filename: 'browser-preview.png',
          mimeType: 'image/png',
          dataB64: base64Encode(screenshotPng),
          bytes: screenshotPng,
        ),
    ];

    if (isPromptBusy || promptQueue.isNotEmpty) {
      enqueuePrompt(
        prompt: buf.toString(),
        mode: selectedSafetyMode,
        includeIdeContext: true,
        images: images,
      );
      return;
    }

    await runPrompt(
      buf.toString(),
      selectedSafetyMode,
      true,
      conversationIdOverride: newChat ? null : targetConversationId,
      images: images,
    );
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

  static String diffFileKey(String? commitHash, String path) =>
      '${commitHash ?? "working"}::$path';

  void clearCodeError() {
    if (lastCodeError == null) return;
    lastCodeError = null;
    _emitDomains(code: true);
  }

  void closeOpenFile() {
    openFile = null;
    fileLoading = false;
    openFileTargetLine = null;
    openFileTargetEndLine = null;
    lastCodeError = null;
    _pendingSavePath = null;
    _pendingSaveContent = null;
    _emitDomains(code: true);
  }

  Future<void> loadTree(String path) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    if (_channel != null) {
      treeLoading = true;
      _emitDomains(code: true);
    }
    await sendRpc({'type': 'get_tree', 'workspace_id': wsId, 'path': path});
  }

  Future<void> readFile(
    String path, {
    int? targetLine,
    int? targetEndLine,
    FileViewKind? viewKind,
  }) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    final resolvedKind = viewKind ?? detectFileViewKind(path);
    if (resolvedKind != FileViewKind.code) {
      await readMediaFile(path, viewKind: resolvedKind);
      return;
    }
    openFileTargetLine = targetLine;
    openFileTargetEndLine = targetEndLine;
    lastCodeError = null;
    if (_channel != null) {
      fileLoading = true;
      _emitDomains(code: true);
    }
    await sendRpc({
      'type': 'read_file',
      'workspace_id': wsId,
      'path': path,
      'max_bytes': fileReadLimitBytes,
    });
  }

  Future<void> readMediaFile(
    String path, {
    required FileViewKind viewKind,
  }) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    openFileTargetLine = null;
    openFileTargetEndLine = null;
    lastCodeError = null;
    fileLoading = true;
    _emitDomains(code: true);
    try {
      final res = await fetchFileBytes(path, workspaceId: wsId);
      openFile = FileSnapshot(
        workspaceId: wsId,
        path: path,
        content: '',
        sha256: res.sha256,
        dirtyInIde: false,
        truncated: false,
        viewKind: viewKind,
        binaryBytes: res.bytes,
        mimeType: res.mimeType,
        totalBytes: res.totalBytes,
      );
      fileLoading = false;
      _emitDomains(code: true);
    } catch (e) {
      fileLoading = false;
      lastCodeError = (code: 'media_read_failed', message: e.toString());
      _setStatusMessage('Failed to load file: $e', isError: true);
      _emitDomains(code: true, connection: true);
    }
  }

  Future<({Uint8List bytes, String mimeType, String sha256, int totalBytes})>
  fetchFileBytes(
    String path, {
    String? workspaceId,
    void Function(int received, int total)? onProgress,
  }) async {
    final wsId = workspaceId ?? selectedWorkspaceId;
    if (wsId == null) {
      throw StateError('No workspace selected');
    }
    if (status != ConnectionStatus.connected && debugOnSendRpc == null) {
      throw StateError('Workstation is not connected');
    }

    const chunkLimit = 1500000;
    final buffer = BytesBuilder(copy: false);
    var offset = 0;
    var totalBytes = 0;
    var mimeType = guessMimeTypeForPath(path);
    var lastSha = '';

    while (true) {
      final key = '$wsId\x00$path\x00$offset';
      final completer = Completer<FileBytesChunk>();
      _pendingFileBytesRequests[key] = completer;

      await sendRpc({
        'type': 'read_file_bytes',
        'workspace_id': wsId,
        'path': path,
        'offset': offset,
        'limit': chunkLimit,
        'max_bytes': fileReadLimitBytes,
      });

      final chunk = await completer.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          _pendingFileBytesRequests.remove(key);
          throw TimeoutException('Timed out reading $path');
        },
      );

      totalBytes = chunk.totalBytes;
      if (chunk.mimeType.isNotEmpty) {
        mimeType = chunk.mimeType;
      }
      if (chunk.sha256.isNotEmpty) {
        lastSha = chunk.sha256;
      }

      final decoded = chunk.dataB64.isEmpty
          ? Uint8List(0)
          : base64Decode(chunk.dataB64);
      if (decoded.isNotEmpty) {
        buffer.add(decoded);
        offset += decoded.length;
      }
      onProgress?.call(offset, totalBytes);

      if (chunk.eof || decoded.isEmpty || offset >= totalBytes) {
        break;
      }
    }

    return (
      bytes: buffer.takeBytes(),
      mimeType: mimeType,
      sha256: lastSha,
      totalBytes: totalBytes,
    );
  }

  Future<String> downloadFile(String path) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) {
      throw StateError('No workspace selected');
    }
    downloadingFilePath = path;
    fileDownloadProgress = 0;
    _emitDomains(code: true);

    try {
      Uint8List bytes;
      String mimeType = guessMimeTypeForPath(path);

      final current = openFile;
      if (current != null &&
          current.workspaceId == wsId &&
          current.path == path &&
          current.binaryBytes != null) {
        bytes = current.binaryBytes!;
        mimeType = current.mimeType ?? mimeType;
        fileDownloadProgress = 1;
      } else if (current != null &&
          current.workspaceId == wsId &&
          current.path == path &&
          current.viewKind == FileViewKind.code &&
          !current.truncated) {
        bytes = Uint8List.fromList(utf8.encode(current.content));
        fileDownloadProgress = 1;
      } else {
        final fetched = await fetchFileBytes(
          path,
          workspaceId: wsId,
          onProgress: (received, total) {
            fileDownloadProgress = total > 0 ? received / total : null;
            _emitDomains(code: true);
          },
        );
        bytes = fetched.bytes;
        mimeType = fetched.mimeType;
      }

      final filename = path.replaceAll('\\', '/').split('/').last;
      final savedLocation = await _fileSaver.saveToDownloads(
        filename: filename,
        mimeType: mimeType,
        bytes: bytes,
      );
      _setStatusMessage('Downloaded $filename to $savedLocation');
      _emitDomains(code: true, connection: true);
      return savedLocation;
    } finally {
      downloadingFilePath = null;
      fileDownloadProgress = null;
      _emitDomains(code: true);
    }
  }

  static final _lineAnchorRe = RegExp(r'^L(\d+)(?:-L?(\d+))?$');

  static ({int? startLine, int? endLine}) _parseLineAnchor(String fragment) {
    final m = _lineAnchorRe.firstMatch(fragment.trim());
    if (m == null) return (startLine: null, endLine: null);
    final start = int.tryParse(m.group(1)!);
    final end = m.group(2) != null ? int.tryParse(m.group(2)!) : null;
    return (startLine: start, endLine: end);
  }

  /// Resolves a `file://` URI (with optional `#L...` anchor) or workspace-relative path
  /// and opens it in the workstation file view. Returns `null` if no matching workspace exists.
  ({
    String workspaceId,
    String relPath,
    bool isDir,
    int? startLine,
    int? endLine,
  })?
  resolveFileTarget(String rawTarget) {
    var target = rawTarget.trim();
    int? startLine;
    int? endLine;
    final hashIdx = target.indexOf('#');
    if (hashIdx != -1) {
      final anchor = _parseLineAnchor(target.substring(hashIdx + 1));
      startLine = anchor.startLine;
      endLine = anchor.endLine;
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
      return (
        workspaceId: bestWs.id,
        relPath: rel,
        isDir: rel.isEmpty,
        startLine: startLine,
        endLine: endLine,
      );
    }

    if (target.contains('://')) return null;
    final wsId = selectedWorkspaceId;
    if (wsId == null) return null;
    var rel = target.replaceAll('\\', '/');
    while (rel.startsWith('./')) {
      rel = rel.substring(2);
    }
    if (rel.startsWith('/')) return null;
    return (
      workspaceId: wsId,
      relPath: rel,
      isDir: rel.isEmpty,
      startLine: startLine,
      endLine: endLine,
    );
  }

  Future<bool> openFileFromLink(String rawTarget) async {
    final resolved = resolveFileTarget(rawTarget);
    if (resolved == null) return false;
    if (selectedWorkspaceId != resolved.workspaceId) {
      await selectWorkspace(resolved.workspaceId);
    }
    if (resolved.isDir) {
      openFile = null;
      openFileTargetLine = null;
      openFileTargetEndLine = null;
      _emitDomains(code: true);
      await loadTree(resolved.relPath);
    } else {
      openFile = null;
      _emitDomains(code: true);
      await readFile(
        resolved.relPath,
        targetLine: resolved.startLine,
        targetEndLine: resolved.endLine,
      );
    }
    return true;
  }

  Future<void> saveOpenFile(String content, {bool forceDirty = false}) async {
    final f = openFile;
    if (f == null) return;
    lastCodeError = null;
    _pendingSavePath = f.path;
    _pendingSaveContent = content;
    await sendRpc({
      'type': 'write_file',
      'workspace_id': f.workspaceId,
      'path': f.path,
      'content': content,
      'base_sha256': f.sha256,
      'force_dirty': forceDirty,
    });
  }

  Future<void> refreshPromptArea() async {
    if (status != ConnectionStatus.connected) return;
    final convId = activeConversationId;
    await Future.wait([
      sendRpc({'type': 'list_workspaces'}),
      sendRpc({'type': 'list_adapters'}),
      loadConversations(),
      if (convId != null && !isPromptBusy) loadConversation(convId),
    ]);
  }

  Future<void> refreshCodeArea({required bool showDiff}) async {
    if (status != ConnectionStatus.connected) return;
    if (showDiff) {
      await loadDiff();
      return;
    }
    final openPath = openFile?.path;
    await Future.wait([
      loadTree(currentTreePath),
      if (openPath != null) readFile(openPath),
    ]);
  }

  Future<void> loadDiff() => loadGitHistory();

  Future<void> loadGitHistory({bool loadMore = false}) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    final offset = loadMore ? (gitHistory?.commits.length ?? 0) : 0;
    if (!loadMore) {
      diffFileCache.clear();
      loadingDiffFileKey = null;
    }
    if (_channel != null) {
      gitHistoryLoading = true;
      _emitDomains(code: true);
    }
    await sendRpc({
      'type': 'get_git_history',
      'workspace_id': wsId,
      'limit': 25,
      'offset': offset,
    });
    if (!loadMore && !_daemonSupportsGitHistory) {
      await sendRpc({'type': 'get_diff', 'workspace_id': wsId});
    }
  }

  Future<void> loadCommitFileDiff({
    required String commitHash,
    required String path,
    String? oldPath,
  }) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    final key = diffFileKey(commitHash, path);
    if (diffFileCache.containsKey(key)) return;
    if (_channel != null) {
      loadingDiffFileKey = key;
      _emitDomains(code: true);
    }
    await sendRpc({
      'type': 'get_commit_file_diff',
      'workspace_id': wsId,
      'commit_hash': commitHash,
      'path': path,
      'old_path': ?oldPath,
    });
  }

  Future<void> loadWorkingFileDiff({required String path}) async {
    final wsId = selectedWorkspaceId;
    if (wsId == null) return;
    final key = diffFileKey(null, path);
    if (diffFileCache.containsKey(key)) return;
    if (_channel != null) {
      loadingDiffFileKey = key;
      _emitDomains(code: true);
    }
    await sendRpc({
      'type': 'get_working_file_diff',
      'workspace_id': wsId,
      'path': path,
    });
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
    if (p == 'claude' || p == 'codex' || p == 'opencode') {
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
