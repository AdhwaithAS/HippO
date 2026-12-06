import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class AppVersionInfo {
  final String versionName;
  final int buildNumber;
  final List<String> abis;
  final String? updateCacheDir;

  const AppVersionInfo({
    required this.versionName,
    required this.buildNumber,
    this.abis = const [],
    this.updateCacheDir,
  });

  String get displayLabel => 'v$versionName';
}

class ReleaseAssetMatch {
  final String name;
  final String downloadUrl;

  const ReleaseAssetMatch({required this.name, required this.downloadUrl});
}

class AppUpdateInfo {
  final String tagName;
  final String version;
  final String releaseUrl;
  final String notes;
  final ReleaseAssetMatch? apkAsset;
  final String? sumsUrl;

  const AppUpdateInfo({
    required this.tagName,
    required this.version,
    required this.releaseUrl,
    required this.notes,
    this.apkAsset,
    this.sumsUrl,
  });
}

class ApkInstallResult {
  final bool started;
  final bool needsPermission;

  const ApkInstallResult({
    required this.started,
    required this.needsPermission,
  });
}

class AppUpdateException implements Exception {
  final String message;

  const AppUpdateException(this.message);

  @override
  String toString() => message;
}

class VersionPolicy {
  final String latestVersion;
  final String? minSupportedApp;
  final String? minSupportedDaemon;
  final List<String> forceVersions;
  final List<String> forceAppVersions;
  final List<String> forceDaemonVersions;
  final String notes;
  final String? releaseUrl;
  final String? sumsUrl;
  final List<Map<String, dynamic>> rawAssets;

  const VersionPolicy({
    required this.latestVersion,
    this.minSupportedApp,
    this.minSupportedDaemon,
    this.forceVersions = const [],
    this.forceAppVersions = const [],
    this.forceDaemonVersions = const [],
    this.notes = '',
    this.releaseUrl,
    this.sumsUrl,
    this.rawAssets = const [],
  });

  factory VersionPolicy.fromJson(Map<String, dynamic> json) {
    List<String> strList(String key) =>
        (json[key] as List<dynamic>? ?? const [])
            .whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList();

    final rawLatest = (json['latest_version'] as String? ?? '').trim();
    if (rawLatest.isEmpty) {
      throw const FormatException('Missing latest_version');
    }
    final rawAssets = (json['assets'] as List<dynamic>? ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    final rawReleaseUrl = (json['release_url'] as String?)?.trim();
    final rawSumsUrl = (json['sums_url'] as String?)?.trim();
    return VersionPolicy(
      latestVersion: normalizeSemverLabel(rawLatest),
      minSupportedApp: (json['min_supported_app'] as String?)?.trim(),
      minSupportedDaemon: (json['min_supported_daemon'] as String?)?.trim(),
      forceVersions: strList('force_versions'),
      forceAppVersions: strList('force_app_versions'),
      forceDaemonVersions: strList('force_daemon_versions'),
      notes: (json['notes'] as String? ?? '').trim(),
      releaseUrl: rawReleaseUrl != null && isTrustedHttpsUrl(rawReleaseUrl)
          ? rawReleaseUrl
          : null,
      sumsUrl: rawSumsUrl != null && isTrustedHttpsUrl(rawSumsUrl)
          ? rawSumsUrl
          : null,
      rawAssets: rawAssets,
    );
  }

  AppUpdateInfo toAppUpdateInfo(List<String> abis) {
    final tag = 'v$latestVersion';
    final apk = rawAssets.isEmpty
        ? null
        : selectAndroidApkAsset(rawAssets, abis);
    return AppUpdateInfo(
      tagName: tag,
      version: latestVersion,
      releaseUrl:
          releaseUrl ?? 'https://github.com/adhwaithAS/hippo/releases/tag/$tag',
      notes: notes,
      apkAsset: apk,
      sumsUrl: sumsUrl,
    );
  }
}

class UpdateCheckOutcome {
  final String latestVersion;
  final String installedAppVersion;
  final String? installedDaemonVersion;
  final bool appUpdateAvailable;
  final bool appUpdateRequired;
  final bool daemonUpdateAvailable;
  final bool daemonUpdateRequired;
  final String notes;
  final AppUpdateInfo? release;

  const UpdateCheckOutcome({
    required this.latestVersion,
    required this.installedAppVersion,
    this.installedDaemonVersion,
    required this.appUpdateAvailable,
    required this.appUpdateRequired,
    required this.daemonUpdateAvailable,
    required this.daemonUpdateRequired,
    this.notes = '',
    this.release,
  });

  bool get hasAnyUpdate => appUpdateAvailable || daemonUpdateAvailable;
  bool get isForced => appUpdateRequired || daemonUpdateRequired;
}

class AppUpdater {
  static const MethodChannel _channel = MethodChannel(
    'dev.hippo.hippo_app/app_updater',
  );
  static const String latestReleaseApiUrl =
      'https://api.github.com/repos/adhwaithAS/hippo/releases/latest';
  static const String versionPolicyUrl =
      'https://github.com/adhwaithAS/hippo/releases/latest/download/version-policy.json';
  static const String fallbackReleasePageUrl =
      'https://github.com/adhwaithAS/hippo/releases/latest';

  static final AppUpdater instance = AppUpdater();

  Future<AppVersionInfo> getInstalledVersion() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const AppVersionInfo(versionName: '2.0.0', buildNumber: 3);
    }
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getAppInfo');
      if (raw == null) {
        return const AppVersionInfo(versionName: '2.0.0', buildNumber: 3);
      }
      final rawAbis = (raw['abis'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .toList();
      return AppVersionInfo(
        versionName: (raw['versionName'] as String?) ?? '2.0.0',
        buildNumber: (raw['buildNumber'] as int?) ?? 3,
        abis: rawAbis,
        updateCacheDir: raw['cacheDir'] as String?,
      );
    } catch (_) {
      return const AppVersionInfo(versionName: '2.0.0', buildNumber: 3);
    }
  }

  Future<VersionPolicy?> fetchVersionPolicy({
    String policyUrl = versionPolicyUrl,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (!isTrustedHttpsUrl(policyUrl)) return null;
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(Uri.parse(policyUrl)).timeout(timeout);
      req.headers.set('Accept', 'application/json');
      req.headers.set('User-Agent', 'hippo-mobile');
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return null;
      }
      final body = await utf8.decodeStream(resp).timeout(timeout);
      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      return VersionPolicy.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      // Fail open when offline or unreachable.
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// Evaluates app and daemon versions against the remote policy (or latest
  /// release fallback). Returns `null` when offline or when already up to date.
  Future<UpdateCheckOutcome?> evaluateUpdates({
    String? daemonVersion,
    AppVersionInfo? installedApp,
  }) async {
    final installed = installedApp ?? await getInstalledVersion();
    final policy = await fetchVersionPolicy();

    AppUpdateInfo? release = policy?.toAppUpdateInfo(installed.abis);
    if (policy == null) {
      try {
        release = await fetchLatestRelease(installed: installed);
      } catch (_) {
        // Network/API rate-limit errors fall back gracefully.
      }
    }

    final latestRaw = policy?.latestVersion ?? release?.version;
    if (latestRaw == null || latestRaw.isEmpty) return null;
    final latest = normalizeSemverLabel(latestRaw);

    final appAvailable = isNewerVersion(installed.versionName, latest);
    final appRequired =
        policy != null &&
        isVersionForced(
          installed.versionName,
          minSupported: policy.minSupportedApp,
          forceVersions: [...policy.forceVersions, ...policy.forceAppVersions],
        );

    final dv = daemonVersion?.trim();
    final daemonAvailable =
        dv != null && dv.isNotEmpty && isNewerVersion(dv, latest);
    final daemonRequired =
        dv != null &&
        dv.isNotEmpty &&
        policy != null &&
        isVersionForced(
          dv,
          minSupported: policy.minSupportedDaemon,
          forceVersions: [
            ...policy.forceVersions,
            ...policy.forceDaemonVersions,
          ],
        );

    if (!appAvailable && !appRequired && !daemonAvailable && !daemonRequired) {
      return null;
    }

    final notes = (policy?.notes.isNotEmpty ?? false)
        ? policy!.notes
        : (release?.notes ?? '');

    return UpdateCheckOutcome(
      latestVersion: latest,
      installedAppVersion: installed.versionName,
      installedDaemonVersion: dv,
      appUpdateAvailable: appAvailable || appRequired,
      appUpdateRequired: appRequired,
      daemonUpdateAvailable: daemonAvailable || daemonRequired,
      daemonUpdateRequired: daemonRequired,
      notes: notes,
      release: release,
    );
  }

  /// Fetches latest release metadata from GitHub Releases (or returns null if none published).
  Future<AppUpdateInfo?> fetchLatestRelease({
    required AppVersionInfo installed,
    String apiUrl = latestReleaseApiUrl,
  }) async {
    if (!isTrustedHttpsUrl(apiUrl)) {
      throw const AppUpdateException('Update endpoint must use HTTPS.');
    }
    final body = await _httpGetText(
      Uri.parse(apiUrl),
      installed.versionName,
      accept: 'application/vnd.github+json',
    );
    if (body == null) {
      return null;
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map<String, dynamic>) {
      throw const AppUpdateException('Unexpected response from GitHub.');
    }
    return parseGitHubRelease(decoded, abis: installed.abis);
  }

  /// Downloads, verifies SHA-256 (when SHA256SUMS.txt is present), and launches installer.
  Future<ApkInstallResult> downloadAndInstall(
    AppUpdateInfo update, {
    required AppVersionInfo installed,
    void Function(double? progress, String status)? onProgress,
  }) async {
    final asset = update.apkAsset;
    if (asset == null) {
      throw const AppUpdateException(
        'No compatible Android APK found in this release.',
      );
    }
    if (!isTrustedHttpsUrl(asset.downloadUrl)) {
      throw const AppUpdateException('Refusing non-HTTPS APK download URL.');
    }

    final cacheDir = installed.updateCacheDir;
    if (cacheDir == null || cacheDir.isEmpty) {
      throw const AppUpdateException('Update cache directory unavailable.');
    }
    final dir = Directory(cacheDir);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final apkFile = File(
      '${dir.path}${Platform.pathSeparator}hippo-update.apk',
    );

    final sumsUrl = update.sumsUrl;
    if (sumsUrl == null || !isTrustedHttpsUrl(sumsUrl)) {
      throw const AppUpdateException(
        'Refusing APK install without verified SHA256SUMS.txt.',
      );
    }
    onProgress?.call(null, 'Fetching SHA-256 checksums...');
    final sumsText = await _httpGetText(
      Uri.parse(sumsUrl),
      installed.versionName,
    );
    final expectedSha = sumsText == null
        ? null
        : findSha256InSums(sumsText, asset.name);
    if (expectedSha == null) {
      throw AppUpdateException(
        'Checksum for ${asset.name} missing from SHA256SUMS.txt.',
      );
    }

    onProgress?.call(0, 'Downloading ${asset.name}...');
    await _downloadFile(
      Uri.parse(asset.downloadUrl),
      apkFile,
      installed.versionName,
      onProgress: (fraction) => onProgress?.call(
        fraction,
        fraction == null
            ? 'Downloading ${asset.name}...'
            : 'Downloading ${(fraction * 100).round()}%...',
      ),
    );

    onProgress?.call(null, 'Verifying SHA-256 checksum...');
    final valid = await verifyFileSha256(apkFile, expectedSha);
    if (!valid) {
      if (apkFile.existsSync()) {
        apkFile.deleteSync();
      }
      throw const AppUpdateException(
        'APK checksum verification failed; download deleted.',
      );
    }

    onProgress?.call(null, 'Opening Android installer...');
    return installApkFile(apkFile.path);
  }

  Future<ApkInstallResult> installApkFile(String path) async {
    final res = await _channel.invokeMapMethod<String, dynamic>('installApk', {
      'path': path,
    });
    return ApkInstallResult(
      started: (res?['started'] as bool?) ?? false,
      needsPermission: (res?['needsPermission'] as bool?) ?? false,
    );
  }

  Future<String?> _httpGetText(
    Uri uri,
    String currentVersion, {
    String? accept,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, 'hippo-app/$currentVersion');
      if (accept != null) {
        req.headers.set(HttpHeaders.acceptHeader, accept);
      }
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode == HttpStatus.notFound) {
        await res.drain<void>();
        return null;
      }
      if (res.statusCode == HttpStatus.forbidden || res.statusCode == 429) {
        await res.drain<void>();
        throw const AppUpdateException(
          'GitHub API rate limit reached; try again later or open Releases.',
        );
      }
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        throw AppUpdateException('GitHub returned HTTP ${res.statusCode}.');
      }
      return await utf8.decodeStream(res);
    } on SocketException catch (e) {
      throw AppUpdateException('Network error: ${e.message}');
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _downloadFile(
    Uri uri,
    File dest,
    String currentVersion, {
    void Function(double? fraction)? onProgress,
  }) async {
    final tmpFile = File('${dest.path}.part');
    if (tmpFile.existsSync()) {
      tmpFile.deleteSync();
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    IOSink? sink;
    try {
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, 'hippo-app/$currentVersion');
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        throw AppUpdateException(
          'APK download failed (HTTP ${res.statusCode}).',
        );
      }
      final total = res.contentLength;
      var received = 0;
      sink = tmpFile.openWrite();
      await for (final chunk in res) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) {
          onProgress?.call((received / total).clamp(0.0, 1.0));
        } else {
          onProgress?.call(null);
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (dest.existsSync()) {
        dest.deleteSync();
      }
      tmpFile.renameSync(dest.path);
    } catch (e) {
      await sink?.close();
      if (tmpFile.existsSync()) {
        tmpFile.deleteSync();
      }
      if (e is AppUpdateException) rethrow;
      throw AppUpdateException('APK download failed: $e');
    } finally {
      client.close(force: true);
    }
  }
}

/// Parses `(major, minor, patch)` from versions like `v0.1.0` or `1.0.0+1`.
(int, int, int)? parseSemver(String raw) {
  var text = raw.trim();
  if (text.startsWith('v') || text.startsWith('V')) {
    text = text.substring(1);
  }
  final core = text.split(RegExp(r'[-+]')).first;
  final parts = core.split('.');
  if (parts.length < 2) return null;
  final major = int.tryParse(parts[0]);
  final minor = int.tryParse(parts[1]);
  final patch = parts.length >= 3 ? int.tryParse(parts[2]) : 0;
  if (major == null || minor == null || patch == null) return null;
  return (major, minor, patch);
}

/// Returns true when [remote] is strictly newer than [current].
bool isNewerVersion(String current, String remote) {
  final cur = parseSemver(current);
  final rem = parseSemver(remote);
  if (cur == null || rem == null) return false;
  if (rem.$1 != cur.$1) return rem.$1 > cur.$1;
  if (rem.$2 != cur.$2) return rem.$2 > cur.$2;
  return rem.$3 > cur.$3;
}

const Set<String> _trustedUpdateHosts = {
  'api.github.com',
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
  'adhwaithas.github.io',
};

/// Rejects non-HTTPS URLs, untrusted hosts, or malformed userinfo/whitespace URLs.
bool isTrustedHttpsUrl(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return false;
  if (trimmed.contains(RegExp(r'[\s\x00-\x1F\x7F]'))) return false;
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return false;
  }
  return _trustedUpdateHosts.contains(uri.host.toLowerCase());
}

/// Selects the highest-priority ABI APK matching [abis], or universal fallback.
ReleaseAssetMatch? selectAndroidApkAsset(
  List<Map<String, dynamic>> assets,
  List<String> abis,
) {
  final apks = <ReleaseAssetMatch>[];
  for (final item in assets) {
    final name = item['name'];
    final url = item['browser_download_url'];
    if (name is String &&
        url is String &&
        name.toLowerCase().endsWith('.apk') &&
        isTrustedHttpsUrl(url)) {
      apks.add(ReleaseAssetMatch(name: name, downloadUrl: url));
    }
  }
  if (apks.isEmpty) return null;

  for (final abi in abis) {
    final normalized = abi.toLowerCase();
    for (final apk in apks) {
      if (apk.name.toLowerCase().contains(normalized)) {
        return apk;
      }
    }
  }
  for (final fallbackName in const ['hippo-android.apk', 'app-release.apk']) {
    for (final apk in apks) {
      if (apk.name.toLowerCase() == fallbackName) {
        return apk;
      }
    }
  }
  return apks.first;
}

/// Parses GitHub `/releases/latest` JSON payload into an [AppUpdateInfo].
AppUpdateInfo parseGitHubRelease(
  Map<String, dynamic> json, {
  List<String> abis = const [],
}) {
  final tagName = (json['tag_name'] as String?)?.trim() ?? '';
  final releaseUrl =
      (json['html_url'] as String?)?.trim() ??
      AppUpdater.fallbackReleasePageUrl;
  if (tagName.isEmpty) {
    throw const AppUpdateException('Release tag missing from response.');
  }
  if (!isTrustedHttpsUrl(releaseUrl)) {
    throw const AppUpdateException('Invalid release URL.');
  }

  final rawAssets = (json['assets'] as List<dynamic>? ?? const [])
      .whereType<Map>()
      .map((e) => Map<String, dynamic>.from(e))
      .toList();

  final apkAsset = selectAndroidApkAsset(rawAssets, abis);
  String? sumsUrl;
  for (final item in rawAssets) {
    if (item['name'] == 'SHA256SUMS.txt' &&
        item['browser_download_url'] is String) {
      final url = item['browser_download_url'] as String;
      if (isTrustedHttpsUrl(url)) {
        sumsUrl = url;
      }
      break;
    }
  }

  final version = tagName.startsWith('v') || tagName.startsWith('V')
      ? tagName.substring(1)
      : tagName;
  final body = (json['body'] as String?)?.trim() ?? '';

  return AppUpdateInfo(
    tagName: tagName,
    version: version,
    releaseUrl: releaseUrl,
    notes: body,
    apkAsset: apkAsset,
    sumsUrl: sumsUrl,
  );
}

/// Extracts the 64-character lowercase SHA-256 hex digest for [assetName].
String? findSha256InSums(String sumsText, String assetName) {
  final shaPattern = RegExp(r'^[0-9a-fA-F]{64}$');
  for (final line in sumsText.split('\n')) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length < 2) continue;
    final hash = parts[0];
    var file = parts[1];
    if (file.startsWith('./')) {
      file = file.substring(2);
    }
    if (file == assetName && shaPattern.hasMatch(hash)) {
      return hash.toLowerCase();
    }
  }
  return null;
}

/// Strips leading `v`/`V` from a version string.
String normalizeSemverLabel(String raw) {
  final t = raw.trim();
  if (t.startsWith('v') || t.startsWith('V')) {
    return t.substring(1);
  }
  return t;
}

/// Returns true if [current] is explicitly listed in [forceVersions] or is
/// strictly older than [minSupported].
bool isVersionForced(
  String current, {
  String? minSupported,
  List<String> forceVersions = const [],
}) {
  final curTuple = parseSemver(current);
  final curNorm = normalizeSemverLabel(current);
  for (final fv in forceVersions) {
    final fvNorm = normalizeSemverLabel(fv);
    if (fvNorm == curNorm) return true;
    final fvTuple = parseSemver(fvNorm);
    if (curTuple != null &&
        fvTuple != null &&
        curTuple.$1 == fvTuple.$1 &&
        curTuple.$2 == fvTuple.$2 &&
        curTuple.$3 == fvTuple.$3) {
      return true;
    }
  }
  if (minSupported != null && minSupported.trim().isNotEmpty) {
    return isNewerVersion(current, minSupported);
  }
  return false;
}

/// Verifies [file] matches [expectedHex] using SHA-256.
Future<bool> verifyFileSha256(File file, String expectedHex) async {
  if (!file.existsSync()) return false;
  final digest = await Sha256().hash(await file.readAsBytes());
  final actualHex = digest.bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return actualHex == expectedHex.trim().toLowerCase();
}
