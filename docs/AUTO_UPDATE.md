# In-App Auto-Update Architecture

This document outlines how to implement self-updating in **HippO** (`hippo-app`) as an open-source project distributed via GitHub Releases—without running a custom update server.

---

## 1. Update Discovery (Zero-Backend)

There are two ways to check for the latest version:

### Option A: GitHub Releases API

- **Endpoint**: `GET https://api.github.com/repos/adhwaithAS/hippo/releases/latest`
- **Fields used**:
  - `tag_name` (e.g. `v1.0.1`)
  - `body` (release notes / changelog)
  - `assets[]` (`app-release.apk` and `SHA256SUMS.txt`)
- **Trade-off**: Unauthenticated GitHub API requests are rate-limited to **60 requests/hour per IP**. This is fine for manual **Check for updates** taps in Settings, but not for frequent background polling.

### Option B: Static `version.json` on `docs-site` (Recommended)

Publish a small static JSON file alongside your GitHub Pages / `docs-site` deployment during each release:

```json
{
  "version": "1.0.1",
  "build": 2,
  "apk_url": "https://github.com/adhwaithAS/hippo/releases/download/v1.0.1/hippo-android.apk",
  "sha256": "<64-char-hex-sha256>",
  "notes": "Bug fixes and performance improvements."
}
```

- **Benefits**: No API rate limits, instant CDN response, and full control over rollout/changelog formatting.

### Version Comparison

Compare the remote `version` (stripping a leading `v`) against the app's version in `mobile/pubspec.yaml` (`1.0.0+1`) using semantic version comparison (`major.minor.patch` and optional build number).

---

## 2. Platform Behavior

### Android (GitHub Release APK — In-App Self-Update)

For direct GitHub/FOSS APK builds, Android supports in-place self-updates:

1. **Fetch metadata** from `version.json` or GitHub Releases API.
2. **Download** the `.apk` over HTTPS into the app's cache directory (`cacheDir/updates/hippo-update.apk`) using `dart:io` `HttpClient` (with progress reporting).
3. **Verify SHA-256** of the downloaded `.apk` against `SHA256SUMS.txt` (mirroring the checksum verification already used by `install.sh` for `hippo-daemon`). Abort and delete the file on mismatch.
4. **Launch Android Package Installer**:
   - Declare `<uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES"/>` in `mobile/android/app/src/main/AndroidManifest.xml`.
   - Configure an Android `FileProvider` in `AndroidManifest.xml` + `res/xml/file_paths.xml` pointing to `cache-path` (`updates/`).
   - Start `Intent(Intent.ACTION_VIEW)` with the `content://` URI, MIME type `application/vnd.android.package-archive`, and `Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK`.
   - Android prompts the user once for **"Allow from this source"** if not already granted, then updates the app in-place.

> **Google Play Caveat**: Google Play policy prohibits apps distributed on Play Store from using `REQUEST_INSTALL_PACKAGES` to self-update APKs. If you later publish to Google Play, split build flavors:
> - `foss` / `github` flavor: includes `REQUEST_INSTALL_PACKAGES` and GitHub APK self-updater.
> - `play` flavor: uses Google Play's `in_app_update` API instead.

### iOS

iOS does not allow self-installing `.ipa` binaries outside the App Store / TestFlight. On iOS, **Check for updates** should open the GitHub Releases page (or App Store listing) when a newer version is available.

### Obtainium Compatibility

Publishing a signed `.apk` asset on every GitHub Release also makes HippO work out of the box with [Obtainium](https://github.com/ImranR98/Obtainium) for Android users who prefer a dedicated open-source updater.

---

## 3. Security Requirements

1. **Consistent Release Signing Key**:
   - Every release `.apk` **must** be signed with the exact same Android release keystore (stored as encrypted GitHub Actions secrets, e.g. `ANDROID_KEYSTORE_B64`, `KEYSTORE_PASSWORD`, `KEY_ALIAS`, `KEY_PASSWORD`).
   - If the signing key changes, Android rejects the update over the existing installation, and uninstalling wipes `FlutterSecureStorage` (pairing keys, pinned chats, session settings, and queues).
2. **Mandatory Checksum Verification**:
   - Always verify the downloaded `.apk` SHA-256 against `SHA256SUMS.txt` before launching the system installer.
3. **HTTPS Only**:
   - Reject any non-`https://` download URLs.

---

## 4. Implementation Blueprint in HippO

1. **CI Release Workflow (`.github/workflows/release.yml`)**:
   - Build signed `flutter build apk --release`.
   - Generate `SHA256SUMS.txt` (`sha256sum`).
   - Upload `hippo-android.apk` and `SHA256SUMS.txt` to the GitHub Release (and optionally update `version.json` on `docs-site`).
2. **Android Native Installer (`mobile/android/app/src/main/`)**:
   - Add `REQUEST_INSTALL_PACKAGES` and `<provider android:name="androidx.core.content.FileProvider" ...>` to `AndroidManifest.xml`.
   - Add `res/xml/file_paths.xml` exposing `cache-path` `updates/`.
   - Add an `installApk` handler in `HippoEngineHost.kt` using `FileProvider.getUriForFile(...)`.
3. **Dart Service & UI (`mobile/lib/`)**:
   - Add `checkForAppUpdate()`, `downloadAndVerifyApk()`, and `installApk(path)` helpers in `mobile/lib/services/device_services.dart`.
   - Replace the 5-second placeholder timer in `_AboutSettingsCard` (`mobile/lib/ui/settings_sheet.dart`) with real version checking, download progress indicator, and a **Download & Install** action.
