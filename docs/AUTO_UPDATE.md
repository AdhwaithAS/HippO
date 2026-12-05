# Auto-Update Architecture

This document describes how **HippO** handles self-updating for both the **Android mobile app** (`hippo-app`) and the **desktop daemon** (`hippo`) using **GitHub Releases**—without running a custom update server.

---

## 1. Update Discovery (GitHub Releases)

Both clients query the GitHub Releases API directly over HTTPS:

- **Endpoint**: `GET https://api.github.com/repos/adhwaithAS/hippo/releases/latest`
- **Fields used**:
  - `tag_name` (e.g. `v1.1.0`)
  - `html_url` (fallback release page URL)
  - `body` (release notes shown in the UI/CLI)
  - `assets[]` (platform binaries/APKs and `SHA256SUMS.txt`)
- **Version Comparison**: Strips a leading `v`/`V` and any pre-release/build suffix (`-...`, `+...`), then compares `major.minor.patch` numerically against the installed version (`mobile/pubspec.yaml` / `PackageInfo` on Android, `CARGO_PKG_VERSION` on the daemon).
- **Rate Limiting**: Unauthenticated GitHub API requests are limited to **60 requests/hour per IP**, so updates are checked on demand (when tapping **Check for updates** in Settings or running `hippo upgrade`) rather than background-polled.

---

## 2. Mobile App (`hippo-app`)

Implemented in `mobile/lib/services/app_updater.dart`, `mobile/lib/ui/settings_sheet.dart`, and `mobile/android/app/src/main/kotlin/dev/hippo/hippo_app/HippoEngineHost.kt` (via the `dev.hippo.hippo_app/app_updater` `MethodChannel`).

### Android In-App Self-Update Flow

1. **Query Version & Device Info**:
   - `getAppInfo` returns the installed `versionName`, `buildNumber`, `Build.SUPPORTED_ABIS`, and the private `cacheDir/updates` directory.
2. **Select Matching APK**:
   - `selectAndroidApkAsset` filters `.apk` assets with valid `https://` URLs and matches the device's `SUPPORTED_ABIS` order against the split-ABI release assets:
     - `hippo-app-arm64-v8a.apk`
     - `hippo-app-armeabi-v7a.apk`
     - `hippo-app-x86_64.apk`
   - Falls back to `hippo-android.apk`, `app-release.apk`, or the first `.apk` asset if no ABI-specific match is found.
3. **Download & Verify SHA-256**:
   - Downloads the selected `.apk` over HTTPS to `cacheDir/updates/hippo-update.apk` with progress callbacks.
   - Requires `SHA256SUMS.txt` to be present on the release, downloads it, and verifies the `.apk` digest using `Sha256` (`package:cryptography`). On mismatch or missing checksum, the download is aborted and deleted.
4. **Launch Android Package Installer**:
   - `AndroidManifest.xml` declares `android.permission.REQUEST_INSTALL_PACKAGES` and a `FileProvider` (`res/xml/file_paths.xml` exposing `cache-path` `updates/`).
   - `installApk` canonicalizes the path to ensure it stays inside `cacheDir/updates/`, checks `packageManager.canRequestPackageInstalls()` (opening Android's **"Install unknown apps"** settings if needed), and starts `Intent(Intent.ACTION_VIEW)` with the `FileProvider` `content://` URI (`application/vnd.android.package-archive`, `FLAG_GRANT_READ_URI_PERMISSION | FLAG_ACTIVITY_NEW_TASK`).

> **Google Play Note**: Google Play policy restricts `REQUEST_INSTALL_PACKAGES`. HippO is currently distributed via GitHub Releases / sideloaded APKs (and works out of the box with [Obtainium](https://github.com/ImranR98/Obtainium)).

### iOS

iOS does not permit self-installing `.ipa` files outside the App Store / TestFlight, so non-Android targets report the installed `mobile/pubspec.yaml` version and link to the GitHub Releases page.

---

## 3. Desktop Daemon (`hippo upgrade`)

Implemented in `crates/hippo-daemon/src/updater.rs`:

1. Queries `https://api.github.com/repos/adhwaithAS/hippo/releases/latest` and compares `tag_name` against `CURRENT_VERSION`.
2. Maps `(std::env::consts::OS, std::env::consts::ARCH)` to the release archive:
   - `linux/x86_64` -> `hippo-linux-x86_64.tar.gz`
   - `linux/aarch64` -> `hippo-linux-aarch64.tar.gz`
   - `macos/aarch64` -> `hippo-macos-aarch64.tar.gz`
   - `macos/x86_64` -> `hippo-macos-x86_64.tar.gz`
   - `windows/x86_64` -> `hippo-windows-x86_64.zip`
3. Downloads the archive and `SHA256SUMS.txt` into a private (`0700`) temporary directory, verifies the SHA-256 checksum, extracts the `hippo` binary, replaces the installed executable, and restarts the background service when needed.

---

## 4. Security & Release Signing

1. **HTTPS Only**: Both the daemon and mobile app reject non-`https://` download URLs (`isTrustedHttpsUrl`).
2. **Mandatory `SHA256SUMS.txt` Verification**: Both clients refuse to install an update if `SHA256SUMS.txt` is missing, unreadable, or does not match the downloaded artifact's SHA-256 hash.
3. **Consistent Android Signing Key**:
   - `mobile/android/app/build.gradle.kts` signs release builds using `HIPPO_ANDROID_KEYSTORE`, `HIPPO_ANDROID_STORE_PASSWORD`, `HIPPO_ANDROID_KEY_ALIAS`, and `HIPPO_ANDROID_KEY_PASSWORD` (falling back to the debug keystore when unset).
   - Every published release APK should use the **same** signing key; changing keys causes Android to reject in-place upgrades and forces an uninstall (which clears `FlutterSecureStorage` pairing keys and local settings).
4. **Release Assets**:
   - Releases (automated via `.github/workflows/release.yml` or uploaded manually with `gh release upload`) include split-ABI APKs (`hippo-app-arm64-v8a.apk`, `hippo-app-armeabi-v7a.apk`, `hippo-app-x86_64.apk`), desktop daemon packages (`hippo-linux-x86_64.tar.gz`, `hippo_1.1.0_amd64.deb`, etc.), and `SHA256SUMS.txt`.
