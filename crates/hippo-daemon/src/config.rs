use anyhow::{Context, Result};
use chrono::{DateTime, Utc};
use directories::BaseDirs;
use hippo_proto::DeviceKeypair;
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
};
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QuotaBudgetConfig {
    pub max_requests: u64,
    pub window_hours: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostConfig {
    pub host_id: Uuid,
    pub host_name: String,
    pub ed25519_secret_b64: String,
    pub ed25519_public_b64: String,
    pub bind_addr: String,
    pub ide_bridge_port: u16,
    pub relay_url: Option<String>,
    #[serde(default)]
    pub agy_bin: Option<String>,
    #[serde(default)]
    pub claude_bin: Option<String>,
    #[serde(default)]
    pub claude_desktop_bin: Option<String>,
    #[serde(default)]
    pub codex_bin: Option<String>,
    #[serde(default)]
    pub opencode_bin: Option<String>,
    #[serde(default)]
    pub alert_webhook_url: Option<String>,
    #[serde(default = "default_true")]
    pub cloudflare_tunnel: bool,
    #[serde(default)]
    pub auto_resume_on_quota_reset: bool,
    #[serde(default)]
    pub quota_budgets: HashMap<String, QuotaBudgetConfig>,
}

fn default_true() -> bool {
    true
}

impl HostConfig {
    pub fn keypair(&self) -> Result<DeviceKeypair> {
        DeviceKeypair::from_secret_b64(&self.ed25519_secret_b64).map_err(Into::into)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairedDevice {
    pub client_id: Uuid,
    pub name: String,
    pub ed25519_public_b64: String,
    pub paired_at: DateTime<Utc>,
    pub revoked: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct DevicesRegistry {
    pub devices: HashMap<Uuid, PairedDevice>,
    pub pending_pairing_secret: Option<PendingPairing>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingPairing {
    pub secret: String,
    pub expires_at_unix: i64,
    #[serde(default)]
    pub failed_attempts: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegisteredWorkspace {
    pub id: String,
    pub name: String,
    pub root_path: PathBuf,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct WorkspacesConfig {
    #[serde(default)]
    pub workspaces: Vec<RegisteredWorkspace>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonLockfile {
    pub pid: u32,
    pub ws_port: u16,
    pub ide_bridge_port: u16,
    pub local_token: String,
    #[serde(default)]
    pub public_ws_url: Option<String>,
}

#[derive(Debug, Clone)]
pub struct HippoPaths {
    pub root: PathBuf,
}

impl HippoPaths {
    pub fn resolve(override_dir: Option<PathBuf>) -> Result<Self> {
        let root = match override_dir {
            Some(p) => p,
            None => {
                let base = BaseDirs::new().context("unable to resolve home directory")?;
                base.home_dir().join(".hippo")
            }
        };
        fs::create_dir_all(&root)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&root, fs::Permissions::from_mode(0o700));
        }
        Ok(Self { root })
    }

    pub fn config_file(&self) -> PathBuf {
        self.root.join("config.toml")
    }

    pub fn devices_file(&self) -> PathBuf {
        self.root.join("devices.json")
    }

    pub fn workspaces_file(&self) -> PathBuf {
        self.root.join("workspaces.toml")
    }

    pub fn daemon_lockfile(&self) -> PathBuf {
        self.root.join("daemon.json")
    }

    pub fn db_file(&self) -> PathBuf {
        self.root.join("hippo.db")
    }
}

pub fn load_or_init_host_config(paths: &HippoPaths) -> Result<(HostConfig, bool)> {
    let path = paths.config_file();
    if path.exists() {
        let raw = fs::read_to_string(&path)?;
        let cfg: HostConfig = toml::from_str(&raw)?;
        return Ok((cfg, false));
    }

    let kp = DeviceKeypair::generate();
    let host_name = std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .unwrap_or_else(|_| "hippo-host".into());
    let cfg = HostConfig {
        host_id: Uuid::new_v4(),
        host_name,
        ed25519_secret_b64: kp.secret_b64(),
        ed25519_public_b64: kp.public_b64(),
        bind_addr: "0.0.0.0:7749".into(),
        ide_bridge_port: 7750,
        relay_url: None,
        agy_bin: None,
        claude_bin: None,
        claude_desktop_bin: None,
        codex_bin: None,
        opencode_bin: None,
        alert_webhook_url: None,
        cloudflare_tunnel: true,
        auto_resume_on_quota_reset: false,
        quota_budgets: HashMap::new(),
    };
    save_toml_restricted(&path, &cfg)?;
    Ok((cfg, true))
}

pub fn save_host_config(paths: &HippoPaths, cfg: &HostConfig) -> Result<()> {
    save_toml_restricted(&paths.config_file(), cfg)
}

fn resolve_local_cli_bin(
    configured: Option<&str>,
    home_rel_candidates: &[&[&str]],
    fallback: &str,
) -> String {
    if let Some(c) = configured {
        if !c.is_empty() {
            return c.to_string();
        }
    }
    if let Some(base) = BaseDirs::new() {
        for rel in home_rel_candidates {
            let mut p = base.home_dir().to_path_buf();
            for seg in *rel {
                p.push(seg);
            }
            if p.exists() {
                return p.to_string_lossy().into_owned();
            }
        }
    }
    fallback.to_string()
}

pub fn resolve_agy_bin(configured: Option<&str>) -> String {
    resolve_local_cli_bin(
        configured,
        &[
            &[".gemini", "bin", "agy"],
            #[cfg(windows)]
            &[".gemini", "bin", "agy.exe"],
        ],
        "agy",
    )
}

pub fn resolve_opencode_bin(configured: Option<&str>) -> String {
    let local = resolve_local_cli_bin(
        configured,
        &[
            &[".opencode", "bin", "opencode"],
            #[cfg(windows)]
            &[".opencode", "bin", "opencode.exe"],
            #[cfg(windows)]
            &[".opencode", "bin", "opencode.cmd"],
            &[".local", "bin", "opencode"],
        ],
        "opencode",
    );
    resolve_cli_with_where(local, "opencode")
}

fn resolve_cli_with_where(resolved: String, fallback_name: &str) -> String {
    if resolved != fallback_name {
        return resolved;
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        if let Ok(out) = std::process::Command::new("where")
            .arg(fallback_name)
            .creation_flags(CREATE_NO_WINDOW)
            .output()
        {
            if out.status.success() {
                let lines: Vec<String> = String::from_utf8_lossy(&out.stdout)
                    .lines()
                    .map(|l| l.trim().to_string())
                    .filter(|l| !l.is_empty())
                    .collect();
                // Prefer .exe, then .cmd/.bat, over extensionless POSIX shims from npm.
                if let Some(exe) = lines
                    .iter()
                    .find(|l| l.to_ascii_lowercase().ends_with(".exe"))
                {
                    return exe.clone();
                }
                if let Some(cmd) = lines.iter().find(|l| {
                    let low = l.to_ascii_lowercase();
                    low.ends_with(".cmd") || low.ends_with(".bat")
                }) {
                    return cmd.clone();
                }
                if let Some(first) = lines.first() {
                    return first.clone();
                }
            }
        }
        if let Ok(appdata) = std::env::var("APPDATA") {
            let npm_cmd = PathBuf::from(&appdata)
                .join("npm")
                .join(format!("{fallback_name}.cmd"));
            if npm_cmd.is_file() {
                return npm_cmd.to_string_lossy().into_owned();
            }
        }
        if let Ok(local_app) = std::env::var("LOCALAPPDATA") {
            let local_exe = PathBuf::from(&local_app)
                .join("Programs")
                .join(fallback_name)
                .join(format!("{fallback_name}.exe"));
            if local_exe.is_file() {
                return local_exe.to_string_lossy().into_owned();
            }
        }
        if let Ok(profile) = std::env::var("USERPROFILE") {
            for rel in [
                PathBuf::from(&profile)
                    .join(".bun")
                    .join("bin")
                    .join(format!("{fallback_name}.exe")),
                PathBuf::from(&profile)
                    .join("scoop")
                    .join("shims")
                    .join(format!("{fallback_name}.exe")),
                PathBuf::from(&profile)
                    .join("scoop")
                    .join("shims")
                    .join(format!("{fallback_name}.cmd")),
            ] {
                if rel.is_file() {
                    return rel.to_string_lossy().into_owned();
                }
            }
        }
    }
    #[cfg(not(windows))]
    {
        for prefix in ["/usr/local/bin", "/opt/homebrew/bin"] {
            let p = PathBuf::from(prefix).join(fallback_name);
            if p.is_file() {
                return p.to_string_lossy().into_owned();
            }
        }
    }
    resolved
}

pub fn resolve_claude_bin(configured: Option<&str>) -> String {
    let local = resolve_local_cli_bin(
        configured,
        &[
            &[".local", "bin", "claude"],
            &[".claude", "local", "claude"],
            #[cfg(windows)]
            &[".local", "bin", "claude.exe"],
            #[cfg(windows)]
            &[".claude", "local", "claude.exe"],
        ],
        "claude",
    );
    resolve_cli_with_where(local, "claude")
}

pub fn resolve_claude_desktop_bin(configured: Option<&str>) -> String {
    let local = resolve_local_cli_bin(configured, &[], "claude-desktop");
    resolve_cli_with_where(local, "claude-desktop")
}

pub fn resolve_codex_bin(configured: Option<&str>) -> String {
    let local = resolve_local_cli_bin(
        configured,
        &[
            &[".local", "bin", "codex"],
            #[cfg(windows)]
            &[".local", "bin", "codex.exe"],
            &[".codex", "plugins", ".plugin-appserver", "codex"],
            #[cfg(windows)]
            &[".codex", "plugins", ".plugin-appserver", "codex.exe"],
        ],
        "codex",
    );
    resolve_cli_with_where(local, "codex")
}

pub fn load_devices(paths: &HippoPaths) -> Result<DevicesRegistry> {
    let path = paths.devices_file();
    if !path.exists() {
        return Ok(DevicesRegistry::default());
    }
    let raw = fs::read_to_string(&path)?;
    Ok(serde_json::from_str(&raw)?)
}

pub fn save_devices(paths: &HippoPaths, reg: &DevicesRegistry) -> Result<()> {
    write_restricted(&paths.devices_file(), &serde_json::to_string_pretty(reg)?)
}

pub fn load_workspaces(paths: &HippoPaths) -> Result<WorkspacesConfig> {
    let path = paths.workspaces_file();
    if !path.exists() {
        return Ok(WorkspacesConfig::default());
    }
    let raw = fs::read_to_string(&path)?;
    Ok(toml::from_str(&raw)?)
}

pub fn save_workspaces(paths: &HippoPaths, ws: &WorkspacesConfig) -> Result<()> {
    save_toml_restricted(&paths.workspaces_file(), ws)
}

pub fn write_lockfile(paths: &HippoPaths, lock: &DaemonLockfile) -> Result<()> {
    write_restricted(
        &paths.daemon_lockfile(),
        &serde_json::to_string_pretty(lock)?,
    )
}

fn save_toml_restricted<T: Serialize>(path: &Path, val: &T) -> Result<()> {
    let raw = toml::to_string_pretty(val)?;
    write_restricted(path, &raw)
}

fn write_restricted(path: &Path, contents: &str) -> Result<()> {
    #[cfg(unix)]
    {
        use std::io::Write;
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let parent = path.parent().unwrap_or_else(|| Path::new("."));
        let file_name = path.file_name().and_then(|n| n.to_str()).unwrap_or("hippo");
        let tmp_path = parent.join(format!(".{file_name}.{}.tmp", Uuid::new_v4()));
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp_path)?;
        f.write_all(contents.as_bytes())?;
        f.sync_all()?;
        fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600))?;
        fs::rename(&tmp_path, path)?;
        Ok(())
    }
    #[cfg(not(unix))]
    {
        fs::write(path, contents)?;
        Ok(())
    }
}
