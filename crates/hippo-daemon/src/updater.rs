use crate::service;
use anyhow::{bail, Context, Result};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use uuid::Uuid;

pub const CURRENT_VERSION: &str = env!("CARGO_PKG_VERSION");
const GITHUB_LATEST_RELEASE_API: &str =
    "https://api.github.com/repos/adhwaithAS/hippo/releases/latest";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReleaseUpdateInfo {
    pub tag_name: String,
    pub html_url: String,
    pub notes: String,
    pub asset_name: String,
    pub asset_url: String,
    pub sums_url: Option<String>,
}

#[derive(Debug, Deserialize)]
struct GitHubRelease {
    tag_name: String,
    html_url: String,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    assets: Vec<GitHubAsset>,
}

#[derive(Debug, Deserialize)]
struct GitHubAsset {
    name: String,
    browser_download_url: String,
}

struct TempDirGuard(PathBuf);

impl TempDirGuard {
    fn create() -> Result<Self> {
        let dir = std::env::temp_dir().join(format!("hippo-update-{}", Uuid::new_v4()));
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            builder.mode(0o700);
        }
        builder.create(&dir)?;
        Ok(Self(dir))
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Parses `major.minor.patch` from a release tag or version string (stripping `v` and suffixes).
pub fn parse_semver(raw: &str) -> Option<(u64, u64, u64)> {
    let trimmed = raw.trim();
    let without_v = trimmed
        .strip_prefix('v')
        .or_else(|| trimmed.strip_prefix('V'))
        .unwrap_or(trimmed);
    let core = without_v.split(['-', '+']).next()?;
    let mut parts = core.split('.');
    let major = parts.next()?.parse().ok()?;
    let minor = parts.next()?.parse().ok()?;
    let patch = parts.next().unwrap_or("0").parse().ok()?;
    Some((major, minor, patch))
}

/// Returns true when `latest` represents a strictly higher semver than `current`.
pub fn is_newer_version(current: &str, latest: &str) -> bool {
    match (parse_semver(current), parse_semver(latest)) {
        (Some(cur), Some(lat)) => lat > cur,
        _ => false,
    }
}

/// Maps `(std::env::consts::OS, std::env::consts::ARCH)` to `(archive_asset_name, binary_name)`.
pub fn asset_name_for_target(os: &str, arch: &str) -> Result<(&'static str, &'static str)> {
    match (os, arch) {
        ("linux", "x86_64") => Ok(("hippo-linux-x86_64.tar.gz", "hippo")),
        ("linux", "aarch64") => Ok(("hippo-linux-aarch64.tar.gz", "hippo")),
        ("macos", "aarch64") => Ok(("hippo-macos-aarch64.tar.gz", "hippo")),
        ("macos", "x86_64") => Ok(("hippo-macos-x86_64.tar.gz", "hippo")),
        ("windows", "x86_64") => Ok(("hippo-windows-x86_64.zip", "hippo.exe")),
        _ => bail!("unsupported platform for automatic daemon updates: {os}/{arch}"),
    }
}

const ALLOWED_UPDATE_HOSTS: &[&str] = &[
    "api.github.com",
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "adhwaithas.github.io",
];

fn extract_https_host(url: &str) -> Option<&str> {
    let rest = url.strip_prefix("https://")?;
    let authority = rest.split(['/', '?', '#']).next()?;
    if authority.is_empty() || authority.contains('@') {
        return None;
    }
    Some(authority.split(':').next().unwrap_or(authority))
}

/// Ensures download/API URLs strictly use HTTPS against trusted release hosts.
pub fn validate_https_url(url: &str) -> Result<()> {
    let trimmed = url.trim();
    if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        bail!("invalid characters in update URL");
    }
    let Some(host) = extract_https_host(trimmed) else {
        bail!("refusing non-HTTPS or malformed update URL: {trimmed}");
    };
    let lower = host.to_ascii_lowercase();
    if !ALLOWED_UPDATE_HOSTS.iter().any(|allowed| lower == *allowed) {
        bail!("refusing untrusted update host `{host}`");
    }
    Ok(())
}

/// Parses `SHA256SUMS.txt` and returns the lowercase hex digest for `asset_name`.
pub fn find_sha256_for_asset(sums_txt: &str, asset_name: &str) -> Option<String> {
    for line in sums_txt.lines() {
        let mut parts = line.split_whitespace();
        let Some(hash) = parts.next() else {
            continue;
        };
        let Some(file) = parts.next() else {
            continue;
        };
        let clean_name = file.trim_start_matches("./");
        if clean_name == asset_name
            && hash.len() == 64
            && hash.chars().all(|c| c.is_ascii_hexdigit())
        {
            return Some(hash.to_ascii_lowercase());
        }
    }
    None
}

/// Verifies `bytes` against a 64-char hex SHA-256 checksum.
pub fn verify_sha256_bytes(bytes: &[u8], expected_hex: &str) -> Result<()> {
    let actual = format!("{:x}", Sha256::digest(bytes));
    let expected = expected_hex.trim().to_ascii_lowercase();
    if actual != expected {
        bail!("checksum verification failed: expected {expected}, got {actual}");
    }
    Ok(())
}

/// Extracts matching release asset URLs and enforces HTTPS on every endpoint.
pub fn parse_latest_release(json: &str, expected_asset: &str) -> Result<ReleaseUpdateInfo> {
    let release: GitHubRelease =
        serde_json::from_str(json).context("invalid release metadata JSON")?;
    validate_https_url(&release.html_url)?;

    let asset = release
        .assets
        .iter()
        .find(|a| a.name == expected_asset)
        .with_context(|| {
            format!(
                "release {} does not contain asset {}",
                release.tag_name, expected_asset
            )
        })?;
    validate_https_url(&asset.browser_download_url)?;

    let sums = release
        .assets
        .iter()
        .find(|a| a.name == "SHA256SUMS.txt")
        .with_context(|| {
            format!(
                "release {} is missing required SHA256SUMS.txt",
                release.tag_name
            )
        })?;
    validate_https_url(&sums.browser_download_url)?;
    let sums_url = Some(sums.browser_download_url.clone());

    Ok(ReleaseUpdateInfo {
        tag_name: release.tag_name,
        html_url: release.html_url,
        notes: release.body.unwrap_or_default().trim().to_string(),
        asset_name: asset.name.clone(),
        asset_url: asset.browser_download_url.clone(),
        sums_url,
    })
}

fn fetch_text(url: &str, accept_header: Option<&str>) -> Result<String> {
    validate_https_url(url)?;
    if cfg!(windows) {
        let mut cmd = Command::new("powershell");
        let accept = accept_header.unwrap_or("application/json");
        let ua = format!("hippo-daemon/{CURRENT_VERSION}");
        let script = format!(
            "$ProgressPreference='SilentlyContinue'; \
             $h=@{{'User-Agent'='{ua}';'Accept'='{accept}'}}; \
             (Invoke-WebRequest -UseBasicParsing -Uri '{}' -Headers $h).Content",
            url.replace('\'', "''")
        );
        let out = cmd
            .args(["-NoProfile", "-Command", &script])
            .output()
            .context("failed to run PowerShell Invoke-WebRequest")?;
        if !out.status.success() {
            bail!(
                "HTTP request failed ({}): {}",
                url,
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
        Ok(String::from_utf8(out.stdout)?)
    } else {
        let mut cmd = Command::new("curl");
        cmd.args([
            "-fsSL",
            "--proto",
            "=https",
            "-A",
            &format!("hippo-daemon/{CURRENT_VERSION}"),
        ]);
        if let Some(accept) = accept_header {
            cmd.args(["-H", &format!("Accept: {accept}")]);
        }
        let out = cmd
            .arg(url)
            .output()
            .context("failed to run `curl`; ensure curl is installed")?;
        if !out.status.success() {
            bail!(
                "HTTP request failed ({}): {}",
                url,
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
        Ok(String::from_utf8(out.stdout)?)
    }
}

fn download_file(url: &str, dest: &Path) -> Result<()> {
    validate_https_url(url)?;
    if cfg!(windows) {
        let ua = format!("hippo-daemon/{CURRENT_VERSION}");
        let script = format!(
            "$ProgressPreference='SilentlyContinue'; \
             Invoke-WebRequest -UseBasicParsing -Uri '{}' -Headers @{{'User-Agent'='{ua}'}} -OutFile '{}'",
            url.replace('\'', "''"),
            dest.to_string_lossy().replace('\'', "''"),
        );
        let out = Command::new("powershell")
            .args(["-NoProfile", "-Command", &script])
            .output()
            .context("failed to download release asset via PowerShell")?;
        if !out.status.success() {
            bail!(
                "download failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
    } else {
        let out = Command::new("curl")
            .args([
                "-fsSL",
                "--proto",
                "=https",
                "-A",
                &format!("hippo-daemon/{CURRENT_VERSION}"),
                "-o",
            ])
            .arg(dest)
            .arg(url)
            .output()
            .context("failed to run `curl` for asset download")?;
        if !out.status.success() {
            bail!(
                "download failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
    }
    Ok(())
}

fn extract_archive(archive_path: &Path, extract_dir: &Path) -> Result<()> {
    if cfg!(windows) {
        let script = format!(
            "Expand-Archive -Path '{}' -DestinationPath '{}' -Force",
            archive_path.to_string_lossy().replace('\'', "''"),
            extract_dir.to_string_lossy().replace('\'', "''"),
        );
        let out = Command::new("powershell")
            .args(["-NoProfile", "-Command", &script])
            .output()
            .context("failed to extract zip archive")?;
        if !out.status.success() {
            bail!(
                "archive extraction failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
    } else {
        let out = Command::new("tar")
            .arg("-xzf")
            .arg(archive_path)
            .arg("-C")
            .arg(extract_dir)
            .output()
            .context("failed to run `tar` to extract update archive")?;
        if !out.status.success() {
            bail!(
                "archive extraction failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
    }
    Ok(())
}

fn replace_current_binary(new_bin: &Path, target_bin: &Path) -> Result<()> {
    let parent = target_bin
        .parent()
        .context("cannot determine binary parent directory")?;
    let staged = parent.join(format!(".hippo-update-{}.tmp", Uuid::new_v4()));
    if let Err(err) = fs::copy(new_bin, &staged) {
        if err.kind() == std::io::ErrorKind::PermissionDenied {
            bail!(
                "no write permission in {} (if installed via .deb or package manager, upgrade using your package manager or `sudo`)",
                parent.display()
            );
        }
        return Err(err)
            .with_context(|| format!("failed to stage update binary into {}", parent.display()));
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&staged, fs::Permissions::from_mode(0o755))?;
        fs::rename(&staged, target_bin)?;
    }

    #[cfg(windows)]
    {
        let backup = parent.join("hippo.exe.old");
        let _ = fs::remove_file(&backup);
        if target_bin.exists() {
            fs::rename(target_bin, &backup)?;
        }
        if let Err(err) = fs::rename(&staged, target_bin) {
            let _ = fs::rename(&backup, target_bin);
            let _ = fs::remove_file(&staged);
            return Err(err.into());
        }
    }

    Ok(())
}

/// Checks GitHub Releases for a newer daemon release and optionally installs it in-place.
pub fn run_update(check_only: bool) -> Result<()> {
    let (asset_name, bin_name) =
        asset_name_for_target(std::env::consts::OS, std::env::consts::ARCH)?;
    println!("Current version: v{CURRENT_VERSION}");
    println!("Checking GitHub Releases...");

    let raw_json = fetch_text(
        GITHUB_LATEST_RELEASE_API,
        Some("application/vnd.github+json"),
    )?;
    let info = parse_latest_release(&raw_json, asset_name)?;

    if !is_newer_version(CURRENT_VERSION, &info.tag_name) {
        println!(
            "hippo is already on the latest version ({}).",
            info.tag_name
        );
        return Ok(());
    }

    println!("Update available: v{CURRENT_VERSION} -> {}", info.tag_name);
    println!("Release notes: {}", info.html_url);

    if check_only {
        println!("Run `hippo update` without `--check` to install.");
        return Ok(());
    }

    let tmp = TempDirGuard::create()?;
    let archive_path = tmp.path().join(&info.asset_name);

    println!("Downloading {}...", info.asset_name);
    download_file(&info.asset_url, &archive_path)?;

    let sums_url = info
        .sums_url
        .as_deref()
        .context("refusing update without SHA256SUMS.txt")?;
    println!("Verifying SHA-256 checksum...");
    let sums_txt = fetch_text(sums_url, None)?;
    let expected = find_sha256_for_asset(&sums_txt, &info.asset_name)
        .with_context(|| format!("checksum for {} missing in SHA256SUMS.txt", info.asset_name))?;
    let bytes = fs::read(&archive_path)?;
    verify_sha256_bytes(&bytes, &expected)?;

    extract_archive(&archive_path, tmp.path())?;
    let extracted_bin = tmp.path().join(bin_name);
    let meta = fs::symlink_metadata(&extracted_bin).with_context(|| {
        format!("expected binary `{bin_name}` not found inside downloaded archive")
    })?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        bail!("extracted `{bin_name}` is not a regular file");
    }

    let current_exe = std::env::current_exe().context("cannot resolve current executable path")?;
    replace_current_binary(&extracted_bin, &current_exe)?;
    println!("Updated {} to {}.", current_exe.display(), info.tag_name);

    if service::restart_user_service_if_installed()? {
        println!("Restarted background daemon service.");
    } else {
        println!("Restart `hippo daemon run` if it is running in the foreground.");
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compares_semver_tags_correctly() {
        assert_eq!(parse_semver("0.1.0"), Some((0, 1, 0)));
        assert_eq!(parse_semver("v1.2.3-beta.1"), Some((1, 2, 3)));
        assert!(!is_newer_version("0.1.0", "v0.1.0"));
        assert!(!is_newer_version("0.2.0", "v0.1.9"));
        assert!(is_newer_version("0.1.0", "v0.1.1"));
        assert!(is_newer_version("0.1.9", "v0.2.0"));
        assert!(is_newer_version("0.9.9", "v1.0.0"));
    }

    #[test]
    fn maps_release_assets_and_validates_https() {
        assert_eq!(
            asset_name_for_target("linux", "x86_64").unwrap(),
            ("hippo-linux-x86_64.tar.gz", "hippo")
        );
        assert_eq!(
            asset_name_for_target("macos", "aarch64").unwrap(),
            ("hippo-macos-aarch64.tar.gz", "hippo")
        );
        assert_eq!(
            asset_name_for_target("windows", "x86_64").unwrap(),
            ("hippo-windows-x86_64.zip", "hippo.exe")
        );
        assert!(validate_https_url("https://github.com/adhwaithAS/hippo").is_ok());
        assert!(validate_https_url("https://objects.githubusercontent.com/file").is_ok());
        assert!(validate_https_url("http://github.com/insecure").is_err());
        assert!(validate_https_url("https://evil.example.com/payload.tar.gz").is_err());
        assert!(validate_https_url("https://user@github.com/spoof").is_err());
        assert!(validate_https_url("https://bad url").is_err());
    }

    #[test]
    fn parses_release_json_and_verifies_sha256() {
        let missing_sums = r#"{
            "tag_name": "v0.2.0",
            "html_url": "https://github.com/adhwaithAS/hippo/releases/tag/v0.2.0",
            "assets": [{
                "name": "hippo-linux-x86_64.tar.gz",
                "browser_download_url": "https://github.com/adhwaithAS/hippo/releases/download/v0.2.0/hippo-linux-x86_64.tar.gz"
            }]
        }"#;
        assert!(parse_latest_release(missing_sums, "hippo-linux-x86_64.tar.gz").is_err());

        let json = r#"{
            "tag_name": "v0.2.0",
            "html_url": "https://github.com/adhwaithAS/hippo/releases/tag/v0.2.0",
            "body": "Faster updates",
            "assets": [
                {
                    "name": "hippo-linux-x86_64.tar.gz",
                    "browser_download_url": "https://github.com/adhwaithAS/hippo/releases/download/v0.2.0/hippo-linux-x86_64.tar.gz"
                },
                {
                    "name": "SHA256SUMS.txt",
                    "browser_download_url": "https://github.com/adhwaithAS/hippo/releases/download/v0.2.0/SHA256SUMS.txt"
                }
            ]
        }"#;
        let info = parse_latest_release(json, "hippo-linux-x86_64.tar.gz").unwrap();
        assert_eq!(info.tag_name, "v0.2.0");
        assert!(info.sums_url.is_some());

        let sample = b"hippo-binary-payload";
        let digest = format!("{:x}", Sha256::digest(sample));
        let sums = format!("{digest}  ./hippo-linux-x86_64.tar.gz\n");
        let parsed = find_sha256_for_asset(&sums, "hippo-linux-x86_64.tar.gz").unwrap();
        assert_eq!(parsed, digest);
        assert!(verify_sha256_bytes(sample, &parsed).is_ok());
        assert!(verify_sha256_bytes(b"tampered", &parsed).is_err());
    }
}
