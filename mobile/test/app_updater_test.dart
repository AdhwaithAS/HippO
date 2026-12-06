import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hippo_app/services/app_updater.dart';
import 'package:hippo_app/services/device_services.dart';
import 'package:hippo_app/services/hippo_client.dart';
import 'package:hippo_app/ui/settings_sheet.dart';
import 'package:hippo_app/ui/widgets/update_prompt_dialog.dart';

class _InMemoryKv implements KeyValueStore {
  final Map<String, String> _map = {};
  @override
  Future<String?> read(String key) async => _map[key];
  @override
  Future<void> write(String key, String value) async => _map[key] = value;
  @override
  Future<void> delete(String key) async => _map.remove(key);
}

class _NoopAlerts implements ResetAlertScheduler {
  @override
  Future<void> init() async {}
  @override
  Future<bool> ensurePermissions() async => true;
  @override
  Future<void> scheduleResetAlert({
    required String provider,
    required String displayName,
    required DateTime resetAt,
  }) async {}
  @override
  Future<void> showEventNotification({
    required int id,
    required String title,
    required String body,
  }) async {}
  @override
  Future<void> clearEventNotification(int id) async {}
  @override
  Future<void> updatePersistentFiveHourQuota({
    required String title,
    required String body,
    required List<FiveHourQuotaItem> items,
  }) async {}
  @override
  Future<void> clearPersistentFiveHourQuota() async {}
}

class _NoopBiometrics implements BiometricGuard {
  @override
  Future<bool> confirmApproval(String title) async => true;
}

class _FakeAppUpdater extends AppUpdater {
  final AppVersionInfo installedInfo;
  final AppUpdateInfo? releaseInfo;
  final VersionPolicy? policyInfo;
  bool downloadTriggered = false;
  bool fetchLatestReleaseCalled = false;

  _FakeAppUpdater({
    required this.installedInfo,
    this.releaseInfo,
    this.policyInfo,
  });

  @override
  Future<AppVersionInfo> getInstalledVersion() async => installedInfo;

  @override
  Future<VersionPolicy?> fetchVersionPolicy({
    String policyUrl = AppUpdater.versionPolicyUrl,
    Duration timeout = const Duration(seconds: 6),
  }) async => policyInfo;

  @override
  Future<AppUpdateInfo?> fetchLatestRelease({
    required AppVersionInfo installed,
    String apiUrl = AppUpdater.latestReleaseApiUrl,
  }) async {
    fetchLatestReleaseCalled = true;
    return releaseInfo;
  }

  @override
  Future<ApkInstallResult> downloadAndInstall(
    AppUpdateInfo update, {
    required AppVersionInfo installed,
    void Function(double? progress, String status)? onProgress,
  }) async {
    downloadTriggered = true;
    onProgress?.call(1.0, 'Opening Android installer...');
    return const ApkInstallResult(started: true, needsPermission: false);
  }
}

void main() {
  test(
    'semver parsing and version comparison handle v-prefix and suffixes',
    () {
      expect(parseSemver('1.0.0+1'), (1, 0, 0));
      expect(parseSemver('v1.2.3-beta.1'), (1, 2, 3));
      expect(isNewerVersion('1.0.0', 'v1.0.0'), isFalse);
      expect(isNewerVersion('1.1.0', 'v1.0.9'), isFalse);
      expect(isNewerVersion('1.0.0', 'v1.0.1'), isTrue);
      expect(isNewerVersion('1.0.9', 'v1.1.0'), isTrue);
      expect(isNewerVersion('0.9.9', 'v1.0.0'), isTrue);
    },
  );

  test('validates HTTPS URLs and selects matching Android ABI APK', () {
    expect(isTrustedHttpsUrl('https://github.com/adhwaithAS/hippo'), isTrue);
    expect(
      isTrustedHttpsUrl('https://objects.githubusercontent.com/a'),
      isTrue,
    );
    expect(isTrustedHttpsUrl('http://github.com/insecure'), isFalse);
    expect(isTrustedHttpsUrl('https://evil.example.com/app.apk'), isFalse);
    expect(isTrustedHttpsUrl('https://user@github.com/spoof'), isFalse);
    expect(isTrustedHttpsUrl('https://bad url/apk'), isFalse);

    final release = parseGitHubRelease(
      {
        'tag_name': 'v1.2.0',
        'html_url': 'https://github.com/adhwaithAS/hippo/releases/tag/v1.2.0',
        'body': 'Added self-updates',
        'assets': [
          {
            'name': 'hippo-app-armeabi-v7a.apk',
            'browser_download_url':
                'https://github.com/adhwaithAS/hippo/releases/download/v1.2.0/hippo-app-armeabi-v7a.apk',
          },
          {
            'name': 'hippo-app-arm64-v8a.apk',
            'browser_download_url':
                'https://github.com/adhwaithAS/hippo/releases/download/v1.2.0/hippo-app-arm64-v8a.apk',
          },
          {
            'name': 'SHA256SUMS.txt',
            'browser_download_url':
                'https://github.com/adhwaithAS/hippo/releases/download/v1.2.0/SHA256SUMS.txt',
          },
        ],
      },
      abis: ['arm64-v8a', 'armeabi-v7a'],
    );

    expect(release.version, '1.2.0');
    expect(release.apkAsset?.name, 'hippo-app-arm64-v8a.apk');
    expect(release.sumsUrl, isNotNull);
  });

  test(
    'SHA256SUMS parsing and file checksum verification succeed and detect tampering',
    () async {
      final tmpDir = await Directory.systemTemp.createTemp(
        'hippo_updater_test',
      );
      addTearDown(() => tmpDir.deleteSync(recursive: true));
      final file = File('${tmpDir.path}/hippo-update.apk');
      final bytes = 'apk-payload'.codeUnits;
      await file.writeAsBytes(bytes);

      final digest = await Sha256().hash(bytes);
      final hex = digest.bytes
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      final sums = '$hex  ./hippo-app-arm64-v8a.apk\n';
      final parsed = findSha256InSums(sums, 'hippo-app-arm64-v8a.apk');
      expect(parsed, hex);
      expect(await verifyFileSha256(file, parsed!), isTrue);
      expect(await verifyFileSha256(file, '0' * 64), isFalse);
    },
  );

  testWidgets('SettingsSheet checks for updates and shows available release', (
    tester,
  ) async {
    final client = HippoClient(
      store: _InMemoryKv(),
      alerts: _NoopAlerts(),
      biometrics: _NoopBiometrics(),
    );
    addTearDown(client.dispose);

    final upToDateUpdater = _FakeAppUpdater(
      installedInfo: const AppVersionInfo(versionName: '0.1.0', buildNumber: 1),
      releaseInfo: const AppUpdateInfo(
        tagName: 'v0.1.0',
        version: '0.1.0',
        releaseUrl: 'https://github.com/adhwaithAS/hippo/releases/tag/v0.1.0',
        notes: '',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsSheet(client: client, updater: upToDateUpdater),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final checkTile = find.text('Check for updates');
    await tester.scrollUntilVisible(
      checkTile,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(checkTile);
    await tester.pumpAndSettle();
    expect(find.text("You're on the latest version (v0.1.0)"), findsOneWidget);

    final availableUpdater = _FakeAppUpdater(
      installedInfo: const AppVersionInfo(
        versionName: '0.1.0',
        buildNumber: 1,
        abis: ['arm64-v8a'],
        updateCacheDir: '/tmp/updates',
      ),
      releaseInfo: const AppUpdateInfo(
        tagName: 'v0.2.0',
        version: '0.2.0',
        releaseUrl: 'https://github.com/adhwaithAS/hippo/releases/tag/v0.2.0',
        notes: 'Update test',
        apkAsset: ReleaseAssetMatch(
          name: 'hippo-app-arm64-v8a.apk',
          downloadUrl:
              'https://github.com/adhwaithAS/hippo/releases/download/v0.2.0/hippo-app-arm64-v8a.apk',
        ),
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsSheet(client: client, updater: availableUpdater),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final checkTile2 = find.text('Check for updates');
    await tester.scrollUntilVisible(
      checkTile2,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(checkTile2);
    await tester.pumpAndSettle();
    expect(find.text('Update available (v0.2.0)'), findsOneWidget);
  });

  test('VersionPolicy and isVersionForced enforce required versions', () {
    final policy = VersionPolicy.fromJson({
      'latest_version': 'v1.2.0',
      'min_supported_app': '1.1.0',
      'min_supported_daemon': '1.1.0',
      'force_versions': ['1.0.0'],
      'notes': 'Protocol update',
    });

    expect(policy.latestVersion, '1.2.0');
    expect(
      isVersionForced(
        '1.0.0',
        minSupported: policy.minSupportedApp,
        forceVersions: policy.forceVersions,
      ),
      isTrue,
    );
    expect(
      isVersionForced(
        '1.1.0',
        minSupported: policy.minSupportedApp,
        forceVersions: policy.forceVersions,
      ),
      isFalse,
    );
  });

  testWidgets('UpdatePromptDialog handles optional and forced modes', (
    tester,
  ) async {
    final updater = _FakeAppUpdater(
      installedInfo: const AppVersionInfo(versionName: '1.1.0', buildNumber: 2),
    );

    const optionalOutcome = UpdateCheckOutcome(
      latestVersion: '1.2.0',
      installedAppVersion: '1.1.0',
      installedDaemonVersion: '1.1.0',
      appUpdateAvailable: true,
      appUpdateRequired: false,
      daemonUpdateAvailable: true,
      daemonUpdateRequired: false,
      notes: 'Bug fixes',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: UpdatePromptDialog(outcome: optionalOutcome, updater: updater),
        ),
      ),
    );

    expect(find.text('Update Available'), findsOneWidget);
    expect(find.text('Later'), findsOneWidget);
    expect(find.text('Update App'), findsOneWidget);
    expect(find.text('Workstation Daemon'), findsOneWidget);
    expect(find.text('hippo update'), findsOneWidget);

    const forcedOutcome = UpdateCheckOutcome(
      latestVersion: '1.2.0',
      installedAppVersion: '1.0.0',
      installedDaemonVersion: '1.0.0',
      appUpdateAvailable: true,
      appUpdateRequired: true,
      daemonUpdateAvailable: true,
      daemonUpdateRequired: true,
      notes: 'Security update',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: UpdatePromptDialog(
            outcome: forcedOutcome,
            updater: updater,
            onRecheck: () async => forcedOutcome,
          ),
        ),
      ),
    );

    expect(find.text('Update Required'), findsOneWidget);
    expect(find.text('Later'), findsNothing);
    expect(find.text('Re-check'), findsOneWidget);
    expect(find.text('Update App'), findsOneWidget);
    expect(find.text('Required'), findsNWidgets(2));
  });

  testWidgets('SettingsSheet prefers version-policy.json over GitHub API', (
    tester,
  ) async {
    final client = HippoClient(
      store: _InMemoryKv(),
      alerts: _NoopAlerts(),
      biometrics: _NoopBiometrics(),
    );
    addTearDown(client.dispose);

    final policyUpdater = _FakeAppUpdater(
      installedInfo: const AppVersionInfo(versionName: '1.1.0', buildNumber: 2),
      policyInfo: const VersionPolicy(latestVersion: '1.2.0'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsSheet(client: client, updater: policyUpdater),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final checkTile = find.text('Check for updates');
    await tester.scrollUntilVisible(
      checkTile,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(checkTile);
    await tester.pumpAndSettle();

    expect(find.text('Update available (v1.2.0)'), findsOneWidget);
    expect(policyUpdater.fetchLatestReleaseCalled, isFalse);
  });
}
