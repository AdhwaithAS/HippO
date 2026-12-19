mod agy_history;
mod claude_desktop;
mod claude_history;
mod config;
mod desktop_watcher;
mod ide_bridge;
mod opencode_history;
mod preview;
mod quota;
mod runner;
mod service;
mod store;
mod transport;
mod updater;
mod workspace;

use anyhow::{bail, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use chrono::Utc;
use clap::{Parser, Subcommand};
use config::{
    load_devices, load_or_init_host_config, load_workspaces, resolve_agy_bin, resolve_claude_bin,
    resolve_codex_bin, resolve_opencode_bin, save_devices, save_host_config, save_workspaces,
    write_lockfile, DaemonLockfile, HippoPaths, PendingPairing, QuotaBudgetConfig,
    RegisteredWorkspace,
};
use hippo_proto::PairingBundle;
use ide_bridge::{serve_ide_bridge_on_listener, IdeBridgeState};
use qrcode::{render::unicode, QrCode};
use quota::QuotaManager;
use rand::RngCore;
use runner::JobRunner;
use std::{fs, net::SocketAddr, path::PathBuf, process::Command};
use store::Store;
use transport::{
    run_relay_loop, serve_direct_ws_on_listener, spawn_quota_auto_resume_loop, DaemonState,
};
use uuid::Uuid;

#[derive(Parser)]
#[command(name = "hippo", version, about = "Hippo desktop host daemon and CLI")]
struct Cli {
    #[arg(long, global = true, help = "Override ~/.hippo state directory")]
    state_dir: Option<PathBuf>,

    #[command(subcommand)]
    cmd: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Initialize host identity keys and config
    Init {
        #[arg(long)]
        relay_url: Option<String>,
        #[arg(long)]
        bind: Option<String>,
        #[arg(long)]
        tunnel: Option<bool>,
    },
    /// Check installed CLI tools, git, and config health
    Doctor,
    /// Generate a short-lived pairing QR code and URI for the mobile app
    Pair {
        #[arg(long, default_value_t = 300)]
        ttl_secs: i64,
        #[arg(long, value_delimiter = ',')]
        direct_url: Vec<String>,
        #[arg(long)]
        relay_url: Option<String>,
    },
    /// Manage paired mobile devices
    Devices {
        #[command(subcommand)]
        action: DeviceAction,
    },
    /// Manage allowlisted local repositories
    Workspace {
        #[command(subcommand)]
        action: WorkspaceAction,
    },
    /// Install or remove background user service definition
    Service {
        #[command(subcommand)]
        action: ServiceAction,
    },
    /// Configure optional request limits for CLI tools
    Quota {
        #[command(subcommand)]
        action: QuotaAction,
    },
    /// Run the background daemon (direct WSS, optional relay, and IDE bridge)
    Daemon {
        #[command(subcommand)]
        action: DaemonAction,
    },
    /// Check for or install daemon updates from GitHub Releases
    Update {
        #[arg(
            long,
            help = "Check if a newer release is available without installing"
        )]
        check: bool,
    },
}

#[derive(Subcommand)]
enum QuotaAction {
    Set {
        provider: String,
        #[arg(long)]
        requests: u64,
        #[arg(long, default_value_t = 1)]
        window_hours: i64,
    },
    Clear {
        provider: String,
    },
}

#[derive(Subcommand)]
enum ServiceAction {
    Install,
    Uninstall,
    Restart,
}

#[derive(Subcommand)]
enum DeviceAction {
    List,
    Revoke { client_id: Uuid },
}

#[derive(Subcommand)]
enum WorkspaceAction {
    Add {
        path: PathBuf,
        #[arg(long)]
        name: Option<String>,
    },
    Remove {
        id: String,
    },
    List,
}

#[derive(Subcommand)]
enum DaemonAction {
    Run,
}

pub(crate) fn ensure_rustls_crypto_provider() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        // Intentional: `ring` avoids requiring CMake/NASM (`aws-lc-rs`) on Windows release builds
        // while matching the provider used by `tokio-tungstenite`.
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

#[tokio::main]
async fn main() -> Result<()> {
    ensure_rustls_crypto_provider();
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "hippo=info,hippo_daemon=info".into()),
        )
        .init();

    let cli = Cli::parse();
    let paths = HippoPaths::resolve(cli.state_dir)?;

    match cli.cmd {
        Commands::Init {
            relay_url,
            bind,
            tunnel,
        } => {
            let (mut cfg, created) = load_or_init_host_config(&paths)?;
            if relay_url.is_some() {
                cfg.relay_url = relay_url;
            }
            if let Some(b) = bind {
                cfg.bind_addr = b;
            }
            if let Some(t) = tunnel {
                cfg.cloudflare_tunnel = t;
            }
            let raw_cfg_save = save_host_config(&paths, &cfg);
            raw_cfg_save?;
            println!(
                "{} host {} ({})",
                if created { "Initialized" } else { "Updated" },
                cfg.host_name,
                cfg.host_id
            );
            println!("Config: {}", paths.config_file().display());
        }
        Commands::Doctor => {
            let (cfg, _) = load_or_init_host_config(&paths)?;
            println!("Host ID:     {}", cfg.host_id);
            println!("Bind addr:   {}", cfg.bind_addr);
            println!(
                "Relay URL:   {}",
                cfg.relay_url
                    .as_deref()
                    .unwrap_or("(none — direct mode only)")
            );
            let agy_cmd = resolve_agy_bin(cfg.agy_bin.as_deref());
            let claude_cmd = resolve_claude_bin(cfg.claude_bin.as_deref());
            let codex_cmd = resolve_codex_bin(cfg.codex_bin.as_deref());
            let opencode_cmd = resolve_opencode_bin(cfg.opencode_bin.as_deref());
            for (label, bin, flag) in [
                ("agy CLI", agy_cmd.as_str(), "--help"),
                ("claude CLI", claude_cmd.as_str(), "--version"),
                ("codex CLI", codex_cmd.as_str(), "--version"),
                ("opencode CLI", opencode_cmd.as_str(), "--version"),
                (
                    "cloudflared",
                    resolve_cloudflared_bin().as_str(),
                    "--version",
                ),
                ("tailscale", "tailscale", "version"),
                ("git CLI", "git", "--version"),
            ] {
                let ok = if cfg!(windows)
                    && (bin.to_ascii_lowercase().ends_with(".cmd")
                        || bin.to_ascii_lowercase().ends_with(".bat"))
                {
                    Command::new("cmd")
                        .args(["/C", bin, flag])
                        .output()
                        .is_ok_and(|o| o.status.success())
                } else {
                    Command::new(bin).arg(flag).output().is_ok()
                };
                println!(
                    "{label:<12} {}",
                    if ok { "OK" } else { "NOT FOUND on PATH" }
                );
            }
            if let Some(url) = read_public_ws_url(&paths) {
                println!("Tunnel URL:  {url}");
            }
        }
        Commands::Pair {
            ttl_secs,
            direct_url,
            relay_url,
        } => {
            let (mut cfg, _) = load_or_init_host_config(&paths)?;
            if let Some(ref r) = relay_url {
                cfg.relay_url = Some(r.clone());
                save_host_config(&paths, &cfg)?;
            }
            let mut reg = load_devices(&paths)?;
            let mut secret_bytes = [0u8; 18];
            rand::rngs::OsRng.fill_bytes(&mut secret_bytes);
            let secret = URL_SAFE_NO_PAD.encode(secret_bytes);
            let expires_at_unix = Utc::now().timestamp() + ttl_secs;
            reg.pending_pairing_secret = Some(PendingPairing {
                secret: secret.clone(),
                expires_at_unix,
                failed_attempts: 0,
            });
            save_devices(&paths, &reg)?;

            let bind_sock = parse_bind_addr(&cfg.bind_addr)?;
            let port = bind_sock.port();

            let mut direct_urls = Vec::new();
            for u in direct_url {
                let trimmed = u.trim();
                if !trimmed.is_empty() && !direct_urls.contains(&trimmed.to_string()) {
                    direct_urls.push(trimmed.to_string());
                }
            }
            let detected_ips = detect_reachable_ipv4s();
            if direct_urls.is_empty() {
                if let Some(tunnel_ws) = read_public_ws_url(&paths) {
                    direct_urls.push(tunnel_ws);
                }
                if bind_sock.ip().is_loopback() {
                    eprintln!(
                        "WARNING: bind_addr is {} (localhost only). Run `hippo init --bind 0.0.0.0:{port}` and restart the service so your phone can connect over Wi-Fi, Cloudflare Tunnel, or Relay.",
                        cfg.bind_addr
                    );
                } else {
                    for ip in &detected_ips {
                        let url = format!("ws://{ip}:{port}/ws");
                        if !direct_urls.contains(&url) {
                            direct_urls.push(url);
                        }
                    }
                }
            }
            if direct_urls.is_empty() && cfg.relay_url.is_none() {
                bail!(
                    "No non-localhost LAN/Tailscale IP or relay URL found. Connect to Wi-Fi/Tailscale, pass `--direct-url ws://<HOST_OR_IP>:{port}/ws`, or configure `--relay-url wss://...`."
                );
            }

            let bundle = PairingBundle {
                version: 1,
                host_id: cfg.host_id,
                host_name: cfg.host_name,
                host_ed25519_pk: cfg.ed25519_public_b64,
                direct_urls: direct_urls.clone(),
                relay_url: cfg.relay_url.clone(),
                pairing_secret: secret,
                expires_at_unix,
            };
            let uri = bundle.to_uri()?;
            let code = QrCode::new(uri.as_bytes())?;
            let rendered = code
                .render::<unicode::Dense1x2>()
                .dark_color(unicode::Dense1x2::Light)
                .light_color(unicode::Dense1x2::Dark)
                .build();
            println!("{rendered}\n");
            if let Some(ref r) = bundle.relay_url {
                println!("Relay URL:   {r}");
            }
            if !direct_urls.iter().any(|u| u.starts_with("wss://"))
                && !detected_ips.iter().any(|ip| ip.starts_with("100."))
                && bundle.relay_url.is_none()
            {
                println!(
                    "Tip:         No Cloudflare tunnel or relay URL active yet. Ensure 'cloudflared' is installed and restart 'hippo.service' for 4G/5G access without a VPN."
                );
            }
            println!("\nPairing URI (valid {ttl_secs}s):\n{uri}");
        }
        Commands::Devices { action } => {
            let mut reg = load_devices(&paths)?;
            match action {
                DeviceAction::List => {
                    if reg.devices.is_empty() {
                        println!("No paired devices.");
                    } else {
                        for d in reg.devices.values() {
                            println!(
                                "{}  {}  paired={}  revoked={}",
                                d.client_id, d.name, d.paired_at, d.revoked
                            );
                        }
                    }
                }
                DeviceAction::Revoke { client_id } => {
                    let Some(dev) = reg.devices.get_mut(&client_id) else {
                        bail!("device {client_id} not found");
                    };
                    dev.revoked = true;
                    let dev_name = dev.name.clone();
                    save_devices(&paths, &reg)?;
                    println!("Revoked device {client_id} ({dev_name})");
                }
            }
        }
        Commands::Workspace { action } => {
            let mut ws_cfg = load_workspaces(&paths)?;
            match action {
                WorkspaceAction::Add { path, name } => {
                    let canon = fs::canonicalize(&path)?;
                    if !canon.is_dir() {
                        bail!("{} is not a directory", canon.display());
                    }
                    let id = Uuid::new_v4().to_string()[..8].to_string();
                    let label = name.unwrap_or_else(|| {
                        canon
                            .file_name()
                            .map(|s| s.to_string_lossy().into_owned())
                            .unwrap_or_else(|| id.clone())
                    });
                    ws_cfg.workspaces.push(RegisteredWorkspace {
                        id: id.clone(),
                        name: label.clone(),
                        root_path: canon.clone(),
                    });
                    save_workspaces(&paths, &ws_cfg)?;
                    println!("Added workspace [{id}] {label} -> {}", canon.display());
                }
                WorkspaceAction::Remove { id } => {
                    let before = ws_cfg.workspaces.len();
                    ws_cfg.workspaces.retain(|w| w.id != id);
                    if ws_cfg.workspaces.len() == before {
                        bail!("workspace {id} not found");
                    }
                    save_workspaces(&paths, &ws_cfg)?;
                    println!("Removed workspace {id}");
                }
                WorkspaceAction::List => {
                    if ws_cfg.workspaces.is_empty() {
                        println!("No workspaces registered. Use `hippo workspace add <path>`.");
                    } else {
                        for w in &ws_cfg.workspaces {
                            println!("[{}] {} -> {}", w.id, w.name, w.root_path.display());
                        }
                    }
                }
            }
        }
        Commands::Service { action } => match action {
            ServiceAction::Install => {
                let path = service::install_user_service(&paths.root.to_string_lossy())?;
                println!("Installed service definition at {}", path.display());
            }
            ServiceAction::Uninstall => {
                if service::uninstall_user_service()? {
                    println!("Removed service definition.");
                } else {
                    println!("No installed service definition found.");
                }
            }
            ServiceAction::Restart => {
                let os = service::TargetOs::current()?;
                let path = service::service_file_path(os)?;
                if !path.exists() {
                    anyhow::bail!(
                        "No installed service definition found at {}. Run `hippo service install` first.",
                        path.display()
                    );
                }
                if service::restart_user_service_if_installed()? {
                    println!("Restarted HippO user service.");
                } else {
                    anyhow::bail!("Failed to restart HippO user service.");
                }
            }
        },
        Commands::Quota { action } => {
            let (mut cfg, _) = load_or_init_host_config(&paths)?;
            match action {
                QuotaAction::Set {
                    provider,
                    requests,
                    window_hours,
                } => {
                    cfg.quota_budgets.insert(
                        provider.clone(),
                        QuotaBudgetConfig {
                            max_requests: requests,
                            window_hours: window_hours.max(1),
                        },
                    );
                    save_host_config(&paths, &cfg)?;
                    println!(
                        "Set quota limit for {provider}: {requests} requests / {window_hours}h"
                    );
                }
                QuotaAction::Clear { provider } => {
                    cfg.quota_budgets.remove(&provider);
                    save_host_config(&paths, &cfg)?;
                    println!("Cleared quota limit for {provider}");
                }
            }
        }
        Commands::Update { check } => {
            updater::run_update(check)?;
        }
        Commands::Daemon {
            action: DaemonAction::Run,
        } => {
            let (cfg, _) = load_or_init_host_config(&paths)?;
            let store = Store::open(&paths.db_file())?;
            let quota = QuotaManager::new(store.clone());
            quota.ensure_claude_statusline_hook();
            quota.trigger_agy_refresh_if_stale(cfg.clone());
            let runner = JobRunner::new(store.clone(), quota.clone(), &cfg);

            let mut tok_bytes = [0u8; 24];
            rand::rngs::OsRng.fill_bytes(&mut tok_bytes);
            let local_token = URL_SAFE_NO_PAD.encode(tok_bytes);
            let ide_bridge = IdeBridgeState::new(local_token.clone());

            let ws_sock = parse_bind_addr(&cfg.bind_addr)?;
            let ws_port = ws_sock.port();
            let direct_listener = tokio::net::TcpListener::bind(ws_sock).await.map_err(|e| {
                anyhow::anyhow!(
                    "failed to bind {ws_sock} ({e}) — is `hippo.service` already running? Check `systemctl --user status hippo`."
                )
            })?;
            let ide_sock: SocketAddr = format!("127.0.0.1:{}", cfg.ide_bridge_port).parse()?;
            let ide_listener = tokio::net::TcpListener::bind(ide_sock).await.map_err(|e| {
                anyhow::anyhow!(
                    "failed to bind IDE bridge {ide_sock} ({e}) — is `hippo.service` already running?"
                )
            })?;

            let lockfile_path = paths.daemon_lockfile();
            let my_pid = std::process::id();
            write_lockfile(
                &paths,
                &DaemonLockfile {
                    pid: my_pid,
                    ws_port,
                    ide_bridge_port: cfg.ide_bridge_port,
                    local_token,
                    public_ws_url: None,
                },
            )?;
            let _lock_guard = LockfileCleanupGuard {
                path: lockfile_path,
                pid: my_pid,
            };

            let state =
                DaemonState::new(paths, cfg.clone(), store, quota, runner, ide_bridge.clone());
            let _desktop_watcher = desktop_watcher::spawn_desktop_task_watcher(
                state.store.clone(),
                state.desktop_tx.clone(),
            );
            spawn_quota_auto_resume_loop(state.clone());

            if cfg.cloudflare_tunnel {
                let tunnel_state = state.clone();
                tokio::spawn(async move {
                    run_cloudflare_tunnel_loop(ws_port, tunnel_state).await;
                });
            }

            if let Some(relay_url) = cfg.relay_url.clone() {
                let relay_state = state.clone();
                tokio::spawn(async move {
                    run_relay_loop(relay_url, relay_state).await;
                });
            }

            tokio::select! {
                res = serve_direct_ws_on_listener(direct_listener, state) => res?,
                res = serve_ide_bridge_on_listener(ide_listener, ide_bridge) => res?,
                _ = shutdown_signal() => {}
            }
        }
    }

    Ok(())
}

fn resolve_cloudflared_bin() -> String {
    let bin_name = if cfg!(windows) {
        "cloudflared.exe"
    } else {
        "cloudflared"
    };

    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let sibling = dir.join(bin_name);
            if sibling.is_file() {
                return sibling.to_string_lossy().into_owned();
            }
        }
    }

    let lookup_cmd = if cfg!(windows) { "where" } else { "which" };
    if let Ok(out) = Command::new(lookup_cmd).arg("cloudflared").output() {
        if out.status.success() {
            if let Some(first) = String::from_utf8_lossy(&out.stdout).lines().next() {
                let p = first.trim();
                if !p.is_empty() {
                    return p.to_string();
                }
            }
        }
    }

    #[cfg(not(windows))]
    {
        for candidate in [
            "/usr/local/bin/cloudflared",
            "/opt/homebrew/bin/cloudflared",
        ] {
            if std::path::Path::new(candidate).is_file() {
                return candidate.into();
            }
        }
        if let Ok(home) = std::env::var("HOME") {
            let local = PathBuf::from(home)
                .join(".local")
                .join("bin")
                .join("cloudflared");
            if local.is_file() {
                return local.to_string_lossy().into_owned();
            }
        }
    }

    bin_name.into()
}

fn read_public_ws_url(paths: &HippoPaths) -> Option<String> {
    let raw = fs::read_to_string(paths.daemon_lockfile()).ok()?;
    let lock: DaemonLockfile = serde_json::from_str(&raw).ok()?;
    lock.public_ws_url.filter(|u| !u.trim().is_empty())
}

fn update_lockfile_public_ws_url(paths: &HippoPaths, url: Option<String>) {
    let Ok(raw) = fs::read_to_string(paths.daemon_lockfile()) else {
        return;
    };
    let Ok(mut lock) = serde_json::from_str::<DaemonLockfile>(&raw) else {
        return;
    };
    lock.public_ws_url = url;
    let _ = write_lockfile(paths, &lock);
}

pub(crate) fn collect_direct_urls(paths: &HippoPaths, cfg: &config::HostConfig) -> Vec<String> {
    let mut direct_urls = Vec::new();
    if let Some(tunnel_ws) = read_public_ws_url(paths) {
        direct_urls.push(tunnel_ws);
    }
    if let Ok(bind_sock) = parse_bind_addr(&cfg.bind_addr) {
        if !bind_sock.ip().is_loopback() {
            let port = bind_sock.port();
            for ip in detect_reachable_ipv4s() {
                let url = format!("ws://{ip}:{port}/ws");
                if !direct_urls.contains(&url) {
                    direct_urls.push(url);
                }
            }
        }
    }
    direct_urls
}

fn extract_trycloudflare_ws_url(line: &str) -> Option<String> {
    let start = line.find("https://")?;
    let rest = &line[start..];
    let end = rest
        .find(|c: char| c.is_whitespace() || matches!(c, '|' | '"' | '\'' | ')' | ']'))
        .unwrap_or(rest.len());
    let https_url = &rest[..end];
    let host = https_url.strip_prefix("https://")?.trim_end_matches('/');
    if host.contains('/')
        || !host.ends_with(".trycloudflare.com")
        || host == "api.trycloudflare.com"
        || host.starts_with("api.")
    {
        return None;
    }
    Some(format!("wss://{host}/ws"))
}

async fn probe_cloudflare_tunnel(ws_url: &str) -> bool {
    ensure_rustls_crypto_provider();
    let probe_url = format!("{ws_url}?probe=1");
    let Ok(res) = tokio::time::timeout(
        std::time::Duration::from_secs(10),
        tokio_tungstenite::connect_async(&probe_url),
    )
    .await
    else {
        return false;
    };
    match res {
        Ok((mut ws, _)) => {
            let _ = ws.close(None).await;
            true
        }
        Err(tokio_tungstenite::tungstenite::Error::Http(resp)) => {
            resp.status() == axum::http::StatusCode::NO_CONTENT || resp.status().is_success()
        }
        Err(_) => false,
    }
}

async fn run_cloudflare_tunnel_loop(ws_port: u16, state: DaemonState) {
    use tracing::{debug, info, warn};

    let target_url = format!("http://127.0.0.1:{ws_port}");
    let mut restart_backoff_secs: u64 = 5;
    loop {
        let bin = resolve_cloudflared_bin();
        let child = tokio::process::Command::new(&bin)
            .args(["tunnel", "--no-autoupdate", "--url", &target_url])
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn();

        let mut child = match child {
            Ok(c) => c,
            Err(e) => {
                warn!("cloudflared not started ({e}); retrying in 30s");
                tokio::time::sleep(std::time::Duration::from_secs(30)).await;
                continue;
            }
        };

        let (url_tx, mut url_rx) = tokio::sync::mpsc::channel::<String>(4);
        let err_task = spawn_tunnel_url_watcher(child.stderr.take(), url_tx.clone());
        let out_task = spawn_tunnel_url_watcher(child.stdout.take(), url_tx);

        let mut active_url: Option<String> = None;
        let mut ever_probed_ok = false;
        let mut consecutive_failures: u8 = 0;
        let startup_deadline = tokio::time::sleep(std::time::Duration::from_secs(60));
        tokio::pin!(startup_deadline);
        let mut health_tick = tokio::time::interval(std::time::Duration::from_secs(60));
        health_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        health_tick.tick().await;

        loop {
            tokio::select! {
                _ = child.wait() => {
                    warn!("cloudflared exited; restarting in {restart_backoff_secs}s");
                    break;
                }
                Some(ws_url) = url_rx.recv() => {
                    info!("Cloudflare tunnel active: {ws_url}");
                    update_lockfile_public_ws_url(&state.paths, Some(ws_url.clone()));
                    active_url = Some(ws_url);
                    ever_probed_ok = false;
                    consecutive_failures = 0;
                    restart_backoff_secs = 5;
                    let direct_urls = collect_direct_urls(&state.paths, &state.config);
                    let _ = state.desktop_tx.send(hippo_proto::HostMessage::HostEndpoints {
                        direct_urls,
                        relay_url: state.config.relay_url.clone(),
                    });
                    // Wait 30s before first probe to let Cloudflare DNS propagate.
                    health_tick.reset_after(std::time::Duration::from_secs(30));
                }
                _ = &mut startup_deadline, if active_url.is_none() => {
                    warn!("cloudflared did not publish a tunnel URL within 60s; restarting");
                    let _ = child.kill().await;
                    let _ = child.wait().await;
                    break;
                }
                _ = health_tick.tick(), if active_url.is_some() => {
                    if let Some(ref url) = active_url {
                        if probe_cloudflare_tunnel(url).await {
                            ever_probed_ok = true;
                            consecutive_failures = 0;
                            restart_backoff_secs = 5;
                        } else if ever_probed_ok {
                            consecutive_failures = consecutive_failures.saturating_add(1);
                            warn!(
                                "Cloudflare tunnel health check failed ({}/5) for {}",
                                consecutive_failures, url
                            );
                            if consecutive_failures >= 5 {
                                warn!("Cloudflare tunnel {} unreachable; restarting cloudflared", url);
                                let _ = child.kill().await;
                                let _ = child.wait().await;
                                break;
                            }
                        } else {
                            debug!(
                                "Skipping restart on unverified tunnel self-probe failure for {} (DNS/hairpin may be unavailable on this network)",
                                url
                            );
                        }
                    }
                }
            }
        }

        let _ = err_task.await;
        let _ = out_task.await;
        update_lockfile_public_ws_url(&state.paths, None);
        let direct_urls = collect_direct_urls(&state.paths, &state.config);
        let _ = state
            .desktop_tx
            .send(hippo_proto::HostMessage::HostEndpoints {
                direct_urls,
                relay_url: state.config.relay_url.clone(),
            });
        tokio::time::sleep(std::time::Duration::from_secs(restart_backoff_secs)).await;
        restart_backoff_secs = (restart_backoff_secs * 2).min(60);
    }
}

fn parse_bind_addr(raw: &str) -> Result<SocketAddr> {
    raw.parse::<SocketAddr>()
        .map_err(|e| anyhow::anyhow!("invalid bind_addr '{raw}': {e}"))
}

fn spawn_tunnel_url_watcher<R>(
    stream: Option<R>,
    url_tx: tokio::sync::mpsc::Sender<String>,
) -> tokio::task::JoinHandle<()>
where
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
{
    use tokio::io::{AsyncBufReadExt, BufReader};

    tokio::spawn(async move {
        let Some(s) = stream else { return };
        let mut lines = BufReader::new(s).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            if let Some(ws_url) = extract_trycloudflare_ws_url(&line) {
                let _ = url_tx.send(ws_url).await;
            }
        }
    })
}

struct LockfileCleanupGuard {
    path: PathBuf,
    pid: u32,
}

impl Drop for LockfileCleanupGuard {
    fn drop(&mut self) {
        let owns_lock = fs::read_to_string(&self.path)
            .ok()
            .and_then(|raw| serde_json::from_str::<DaemonLockfile>(&raw).ok())
            .is_some_and(|lock| lock.pid == self.pid);
        if owns_lock {
            let _ = fs::remove_file(&self.path);
        }
    }
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            sig.recv().await;
        } else {
            std::future::pending::<()>().await;
        }
    };
    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {}
        _ = terminate => {}
    }
}

fn detect_reachable_ipv4s() -> Vec<String> {
    let mut ips = Vec::new();

    // Prefer Tailscale IPv4 if tailscale CLI is present and connected (works anywhere).
    if let Ok(out) = Command::new("tailscale").args(["ip", "-4"]).output() {
        if out.status.success() {
            for line in String::from_utf8_lossy(&out.stdout).lines() {
                let ip = line.trim();
                if !ip.is_empty() && !ips.contains(&ip.to_string()) {
                    ips.push(ip.to_string());
                }
            }
        }
    }

    // Detect primary outbound local LAN IPv4 using UDP socket routing (no packet sent).
    if let Ok(sock) = std::net::UdpSocket::bind("0.0.0.0:0") {
        if sock.connect("8.8.8.8:80").is_ok() {
            if let Ok(addr) = sock.local_addr() {
                let ip = addr.ip().to_string();
                if !addr.ip().is_loopback() && !ips.contains(&ip) {
                    ips.push(ip);
                }
            }
        }
    }

    // Fallback: enumerate global IPv4 interface addresses via `ip` (works even without internet).
    if let Ok(out) = Command::new("ip")
        .args(["-4", "-o", "addr", "show", "scope", "global"])
        .output()
    {
        if out.status.success() {
            for line in String::from_utf8_lossy(&out.stdout).lines() {
                if let Some(cidr) = line.split_whitespace().nth(3) {
                    if let Some(ip) = cidr.split('/').next() {
                        if let Ok(parsed) = ip.parse::<std::net::Ipv4Addr>() {
                            if !parsed.is_loopback() && !parsed.is_link_local() {
                                let s = parsed.to_string();
                                if !ips.contains(&s) {
                                    ips.push(s);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    ips
}

#[cfg(test)]
mod tests {
    use super::{ensure_rustls_crypto_provider, extract_trycloudflare_ws_url};

    #[test]
    fn installs_rustls_crypto_provider_idempotently() {
        ensure_rustls_crypto_provider();
        ensure_rustls_crypto_provider();
        assert!(rustls::crypto::CryptoProvider::get_default().is_some());
    }

    #[test]
    fn parses_trycloudflare_url_to_wss() {
        let line = "2026-11-28T02:00:00Z INF |  https://gentle-hippo-1234.trycloudflare.com  |";
        assert_eq!(
            extract_trycloudflare_ws_url(line).as_deref(),
            Some("wss://gentle-hippo-1234.trycloudflare.com/ws")
        );
        assert_eq!(
            extract_trycloudflare_ws_url(
                "failed to request quick Tunnel: Post \"https://api.trycloudflare.com/tunnel\": dial tcp"
            ),
            None
        );
        assert_eq!(extract_trycloudflare_ws_url("unrelated log line"), None);
    }
}
