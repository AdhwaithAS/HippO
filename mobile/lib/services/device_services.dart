import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:local_auth/local_auth.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:timezone/data/latest.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

class FiveHourQuotaItem {
  final String label;
  final double? percent;
  final int requests;
  final String? resetText;

  const FiveHourQuotaItem({
    required this.label,
    required this.percent,
    required this.requests,
    this.resetText,
  });

  Map<String, dynamic> toMap() => {
    'label': label,
    'percent': percent,
    'requests': requests,
    'resetText': resetText,
  };
}

abstract class ResetAlertScheduler {
  Future<void> init();
  Future<bool> ensurePermissions();
  Future<void> scheduleResetAlert({
    required String provider,
    required String displayName,
    required DateTime resetAt,
  });
  Future<void> showEventNotification({
    required int id,
    required String title,
    required String body,
  });
  Future<void> clearEventNotification(int id);
  Future<void> updatePersistentFiveHourQuota({
    required String title,
    required String body,
    required List<FiveHourQuotaItem> items,
  });
  Future<void> clearPersistentFiveHourQuota();
}

/// Optional capabilities for schedulers that can keep quota reset work alive
/// while the Flutter UI is closed. Kept separate so lightweight test fakes of
/// [ResetAlertScheduler] do not need to implement OS-specific scheduling.
abstract class QuotaLifecycleScheduler {
  Future<void> cancelResetAlerts();
  Future<void> requestExactAlarmPermission();
  Future<void> scheduleQuotaRefresh(DateTime? resetAt);
}

class LocalResetAlertScheduler
    implements ResetAlertScheduler, QuotaLifecycleScheduler {
  static const MethodChannel _quotaChannel = MethodChannel(
    'dev.hippo.hippo_app/quota_notification',
  );
  static const int _fiveHourNotificationId = 5005;
  static const String _resetChannelId = 'hippo_quota_resets';
  static const String _liveChannelId = 'hippo_5h_quota_live';
  static const String _eventsChannelId = 'hippo_events';

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  AndroidFlutterLocalNotificationsPlugin? get _androidImpl => _plugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >();

  Future<AndroidScheduleMode> _resetScheduleMode() async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return AndroidScheduleMode.inexactAllowWhileIdle;
    }
    try {
      final canExact =
          await _androidImpl?.canScheduleExactNotifications() ?? false;
      if (canExact) return AndroidScheduleMode.exactAllowWhileIdle;
    } catch (_) {
      // Fall back to an inexact alarm when the OS cannot report the state.
    }
    return AndroidScheduleMode.inexactAllowWhileIdle;
  }

  @override
  Future<void> init() async {
    if (_initialized || kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    try {
      tz.initializeTimeZones();
      const android = AndroidInitializationSettings('@mipmap/ic_launcher');
      const darwin = DarwinInitializationSettings();
      await _plugin.initialize(
        settings: const InitializationSettings(android: android, iOS: darwin),
      );
      final androidImpl = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      if (androidImpl != null) {
        await androidImpl.createNotificationChannel(
          const AndroidNotificationChannel(
            _resetChannelId,
            'Quota Resets',
            description: 'Alerts when AI tool quota windows reset',
            importance: Importance.defaultImportance,
          ),
        );
        await androidImpl.createNotificationChannel(
          const AndroidNotificationChannel(
            _liveChannelId,
            '5h Quota Live Status',
            description:
                'Persistent notification showing 5-hour AI tool limits',
            importance: Importance.low,
            playSound: false,
            enableVibration: false,
          ),
        );
        await androidImpl.createNotificationChannel(
          const AndroidNotificationChannel(
            _eventsChannelId,
            'HippO Activity',
            description: 'Task completions and approval requests',
            importance: Importance.high,
          ),
        );
      }
      _initialized = true;
      await ensurePermissions();
    } catch (e) {
      debugPrint('LocalResetAlertScheduler.init skipped: $e');
    }
  }

  @override
  Future<bool> ensurePermissions() async {
    if (!_initialized || kIsWeb) return false;
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        final androidImpl = _plugin
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        final granted = await androidImpl?.requestNotificationsPermission();
        return granted ?? true;
      }
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final iosImpl = _plugin
            .resolvePlatformSpecificImplementation<
              IOSFlutterLocalNotificationsPlugin
            >();
        final granted = await iosImpl?.requestPermissions(
          alert: true,
          badge: true,
          sound: true,
        );
        return granted ?? true;
      }
    } catch (e) {
      debugPrint('LocalBiometricGuard.confirmApproval failed: $e');
      return false;
    }
    return true;
  }

  @override
  Future<void> scheduleResetAlert({
    required String provider,
    required String displayName,
    required DateTime resetAt,
  }) async {
    if (!_initialized) return;
    if (resetAt.isBefore(DateTime.now().add(const Duration(seconds: 5)))) {
      return;
    }
    final id = provider.hashCode & 0x7fffffff;
    try {
      final scheduleMode = await _resetScheduleMode();
      await _plugin.zonedSchedule(
        id: id,
        title: '$displayName quota reset',
        body: 'The 5-hour window has reset. Open HippO to refresh the limits.',
        scheduledDate: tz.TZDateTime.from(resetAt.toUtc(), tz.UTC),
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            _resetChannelId,
            'Quota Resets',
            channelDescription: 'Alerts when AI tool quota windows reset',
            importance: Importance.defaultImportance,
            category: AndroidNotificationCategory.reminder,
          ),
          iOS: DarwinNotificationDetails(),
        ),
        androidScheduleMode: scheduleMode,
      );
    } catch (_) {
      // Ignore scheduling failures when OS permission is not granted.
    }
  }

  @override
  Future<void> cancelResetAlerts() async {
    if (!_initialized) return;
    try {
      await _plugin.cancelAllPendingNotifications();
    } catch (_) {
      // Ignore failures in unsupported environments.
    }
  }

  @override
  Future<void> requestExactAlarmPermission() async {
    if (!_initialized || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      final impl = _androidImpl;
      if (impl == null) return;
      final canExact = await impl.canScheduleExactNotifications() ?? false;
      if (!canExact) {
        await impl.requestExactAlarmsPermission();
      }
    } catch (_) {
      // Fall back to inexact alarms if the OS does not support exact ones.
    }
  }

  @override
  Future<void> scheduleQuotaRefresh(DateTime? resetAt) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      if (resetAt == null) {
        await _quotaChannel.invokeMethod('cancelQuotaRefresh');
      } else {
        await _quotaChannel.invokeMethod('scheduleQuotaRefresh', {
          'triggerAtMillis': resetAt.millisecondsSinceEpoch,
        });
      }
    } catch (_) {
      // Native alarm scheduling is best-effort; Dart timers remain as fallback.
    }
  }

  @override
  Future<void> showEventNotification({
    required int id,
    required String title,
    required String body,
  }) async {
    if (!_initialized) return;
    try {
      await _plugin.show(
        id: id & 0x7fffffff,
        title: title,
        body: body,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            _eventsChannelId,
            'HippO Activity',
            channelDescription: 'Task completions and approval requests',
            importance: Importance.high,
            priority: Priority.high,
          ),
          iOS: DarwinNotificationDetails(),
        ),
      );
    } catch (_) {
      // Ignore failures when OS permission is not granted.
    }
  }

  @override
  Future<void> clearEventNotification(int id) async {
    if (!_initialized) return;
    try {
      await _plugin.cancel(id: id & 0x7fffffff);
    } catch (_) {
      // Ignore failures in unsupported environments.
    }
  }

  @override
  Future<void> updatePersistentFiveHourQuota({
    required String title,
    required String body,
    required List<FiveHourQuotaItem> items,
  }) async {
    if (!_initialized) return;
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _quotaChannel.invokeMethod('showFiveHourOdometer', {
          'title': title,
          'items': items.map((e) => e.toMap()).toList(),
        });
        return;
      } catch (_) {
        // Fall through to standard notification if native channel is unavailable.
      }
    }
    try {
      await _plugin.show(
        id: _fiveHourNotificationId,
        title: title,
        body: body,
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            _liveChannelId,
            '5h Quota Live Status',
            channelDescription:
                'Persistent notification showing 5-hour AI tool limits',
            importance: Importance.low,
            priority: Priority.low,
            ongoing: true,
            autoCancel: false,
            onlyAlertOnce: true,
            silent: true,
            showWhen: true,
            styleInformation: BigTextStyleInformation(body),
          ),
          iOS: const DarwinNotificationDetails(presentSound: false),
        ),
      );
    } catch (_) {
      // Ignore failures when OS permission is not granted.
    }
  }

  @override
  Future<void> clearPersistentFiveHourQuota() async {
    if (!_initialized) return;
    if (defaultTargetPlatform == TargetPlatform.android) {
      try {
        await _quotaChannel.invokeMethod('clearFiveHourOdometer');
      } catch (_) {}
    }
    try {
      await _plugin.cancel(id: _fiveHourNotificationId);
    } catch (_) {
      // Ignore failures in unsupported environments.
    }
  }
}

abstract class BiometricGuard {
  Future<bool> confirmApproval(String title);
}

abstract class BackgroundWorkerController {
  Future<void> start({String? statusText});
  Future<void> stop();
  Future<void> updateStatus(String statusText);
}

class LocalBackgroundWorkerController implements BackgroundWorkerController {
  static const MethodChannel _channel = MethodChannel(
    'dev.hippo.hippo_app/background_worker',
  );

  bool get _supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  Future<void> start({String? statusText}) async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod('startWorker', {'statusText': ?statusText});
    } catch (e) {
      debugPrint('LocalBackgroundWorkerController.start skipped: $e');
    }
  }

  @override
  Future<void> stop() async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod('stopWorker');
    } catch (e) {
      debugPrint('LocalBackgroundWorkerController.stop skipped: $e');
    }
  }

  @override
  Future<void> updateStatus(String statusText) async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod('updateWorkerStatus', {
        'statusText': statusText,
      });
    } catch (_) {
      // Ignore in test/unsupported hosts.
    }
  }
}

Future<bool> openExternalUrl(String url) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
    return false;
  }
  try {
    final ok = await LocalBackgroundWorkerController._channel
        .invokeMethod<bool>('openUrl', {'url': url});
    return ok ?? false;
  } catch (_) {
    return false;
  }
}

class PromptImageAttachment {
  final String filename;
  final String mimeType;
  final String dataB64;
  final Uint8List bytes;

  PromptImageAttachment({
    required this.filename,
    required this.mimeType,
    required this.dataB64,
    Uint8List? bytes,
  }) : bytes = bytes ?? base64Decode(dataB64);

  Map<String, dynamic> toJson() => {
    'filename': filename,
    'mime_type': mimeType,
    'data_b64': dataB64,
  };

  factory PromptImageAttachment.fromJson(Map<String, dynamic> map) =>
      PromptImageAttachment(
        filename: map['filename'] as String? ?? 'image.jpg',
        mimeType: map['mime_type'] as String? ?? 'image/jpeg',
        dataB64: map['data_b64'] as String? ?? '',
      );
}

class PromptFileAttachment {
  final String filename;
  final String mimeType;
  final String dataB64;
  final int sizeBytes;

  PromptFileAttachment({
    required this.filename,
    required this.mimeType,
    required this.dataB64,
    this.sizeBytes = 0,
  });

  Map<String, dynamic> toJson() => {
    'filename': filename,
    'mime_type': mimeType,
    'data_b64': dataB64,
  };

  factory PromptFileAttachment.fromJson(Map<String, dynamic> map) =>
      PromptFileAttachment(
        filename: map['filename'] as String? ?? 'attachment.bin',
        mimeType: map['mime_type'] as String? ?? 'application/octet-stream',
        dataB64: map['data_b64'] as String? ?? '',
        sizeBytes: map['size_bytes'] as int? ?? 0,
      );
}

abstract class VoiceInput {
  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function(String error, bool permanent) onError,
  });
  Future<void> start({
    required void Function(String text, bool isFinal) onResult,
  });
  Future<void> stop();
  Future<void> cancel();
}

class LocalVoiceInput implements VoiceInput {
  final SpeechToText _speech = SpeechToText();

  static bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows);

  @override
  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function(String error, bool permanent) onError,
  }) {
    return _speech.initialize(
      onStatus: onStatus,
      onError: (error) => onError(error.errorMsg, error.permanent),
      finalTimeout: const Duration(seconds: 1),
    );
  }

  @override
  Future<void> start({
    required void Function(String text, bool isFinal) onResult,
  }) {
    return _speech.listen(
      onResult: (result) =>
          onResult(result.recognizedWords, result.finalResult),
      listenOptions: SpeechListenOptions(
        partialResults: true,
        cancelOnError: true,
        listenMode: ListenMode.dictation,
        pauseFor: const Duration(seconds: 4),
        listenFor: const Duration(minutes: 2),
        autoPunctuation: true,
      ),
    );
  }

  @override
  Future<void> stop() => _speech.stop();

  @override
  Future<void> cancel() => _speech.cancel();
}

class LocalMediaPicker {
  static const MethodChannel _channel = MethodChannel(
    'dev.hippo.hippo_app/media_picker',
  );

  static Future<PromptImageAttachment?> pickImage() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>('pickImage');
    if (raw == null) return null;
    final dataB64 = raw['dataB64'] as String?;
    if (dataB64 == null || dataB64.isEmpty) return null;
    return PromptImageAttachment(
      filename: (raw['filename'] as String?) ?? 'image.jpg',
      mimeType: (raw['mimeType'] as String?) ?? 'image/jpeg',
      dataB64: dataB64,
    );
  }

  static Future<PromptFileAttachment?> pickFile() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    final raw = await _channel.invokeMapMethod<String, dynamic>('pickFile');
    if (raw == null) return null;
    final dataB64 = raw['dataB64'] as String?;
    if (dataB64 == null || dataB64.isEmpty) return null;
    return PromptFileAttachment(
      filename: (raw['filename'] as String?) ?? 'attachment.bin',
      mimeType: (raw['mimeType'] as String?) ?? 'application/octet-stream',
      dataB64: dataB64,
      sizeBytes: (raw['sizeBytes'] as int?) ?? 0,
    );
  }
}

class LocalBiometricGuard implements BiometricGuard {
  final LocalAuthentication _auth = LocalAuthentication();

  @override
  Future<bool> confirmApproval(String title) async {
    try {
      final supported = await _auth.isDeviceSupported();
      if (!supported) return false;
      return await _auth.authenticate(
        localizedReason: 'Authorize HippO action: $title',
        biometricOnly: false,
      );
    } catch (e) {
      debugPrint('LocalBiometricGuard.confirmApproval failed: $e');
      return false;
    }
  }
}

abstract class FileSaver {
  Future<String> saveToDownloads({
    required String filename,
    required String mimeType,
    required Uint8List bytes,
  });
}

class LocalFileSaver implements FileSaver {
  static const MethodChannel _channel = MethodChannel(
    'dev.hippo.hippo_app/file_saver',
  );

  @override
  Future<String> saveToDownloads({
    required String filename,
    required String mimeType,
    required Uint8List bytes,
  }) async {
    final safeName = filename.replaceAll('\\', '/').split('/').last.trim();
    final effectiveName = safeName.isEmpty ? 'download.bin' : safeName;

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      final tempDir = Directory.systemTemp;
      final tempFile = File(
        '${tempDir.path}/hippo_dl_${DateTime.now().microsecondsSinceEpoch}_$effectiveName',
      );
      await tempFile.writeAsBytes(bytes, flush: true);
      try {
        final saved = await _channel.invokeMethod<String>('saveFileFromPath', {
          'sourcePath': tempFile.path,
          'filename': effectiveName,
          'mimeType': mimeType,
        });
        return saved ?? 'Downloads/HippO/$effectiveName';
      } finally {
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      }
    }

    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    final targetDir = home != null && home.isNotEmpty
        ? Directory('$home/Downloads')
        : Directory.systemTemp;
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    var outFile = File('${targetDir.path}/$effectiveName');
    if (await outFile.exists()) {
      final dot = effectiveName.lastIndexOf('.');
      final stem = dot > 0 ? effectiveName.substring(0, dot) : effectiveName;
      final ext = dot > 0 ? effectiveName.substring(dot) : '';
      var i = 1;
      while (await outFile.exists()) {
        outFile = File('${targetDir.path}/$stem ($i)$ext');
        i++;
      }
    }
    await outFile.writeAsBytes(bytes, flush: true);
    return outFile.path;
  }
}
