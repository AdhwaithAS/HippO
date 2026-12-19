use crate::{
    config::{
        load_devices, load_or_init_host_config, load_workspaces, save_devices, save_host_config,
        HippoPaths, HostConfig, PairedDevice, QuotaBudgetConfig, RegisteredWorkspace,
        WorkspacesConfig,
    },
    ide_bridge::IdeBridgeState,
    quota::QuotaManager,
    runner::JobRunner,
    store::Store,
    workspace::{
        git_commit_file_diff, git_diff, git_history, git_working_file_diff, list_tree,
        read_file_bytes_checked_with_limit, read_file_checked_with_limit, write_file_optimistic,
    },
};
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        RawQuery, State,
    },
    http::StatusCode,
    response::IntoResponse,
    routing::get,
    Router,
};
use chrono::Utc;
use futures_util::{SinkExt, StreamExt};
use hippo_proto::{
    crypto::{
        accept_client_handshake, sign_relay_host_auth, verify_pairing_proof, EncryptedFrame,
        HandshakeInit, SessionCipher, MAX_HANDSHAKE_SKEW_SECS,
    },
    ClientMessage, ErrorCode, HostMessage, RelayEnvelope, RelayKind, WorkspaceInfo,
};
use std::{
    collections::{HashMap, VecDeque},
    fs,
    sync::Arc,
    time::{Duration, SystemTime},
};
use tokio::sync::{mpsc, Mutex, RwLock, Semaphore};
use tokio_tungstenite::{connect_async, tungstenite::Message as TMsg};
use tracing::{debug, info, warn};
use uuid::Uuid;

const MAX_DIRECT_CONNECTIONS: usize = 32;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const DIRECT_PING_INTERVAL: Duration = Duration::from_secs(30);
const MAX_PAIRING_ATTEMPTS: u8 = 5;
const MAX_REPLAY_CACHE: usize = 256;

type AutoResumeAttemptMap = Arc<Mutex<HashMap<String, (u32, chrono::DateTime<Utc>)>>>;

#[derive(Clone)]
pub struct DaemonState {
    pub paths: HippoPaths,
    pub config: HostConfig,
    pub store: Store,
    pub quota: QuotaManager,
    pub runner: JobRunner,
    pub ide_bridge: IdeBridgeState,
    pub devices_lock: Arc<Mutex<()>>,
    pub direct_conn_sem: Arc<Semaphore>,
    pub seen_handshakes: Arc<Mutex<VecDeque<(Uuid, String, i64)>>>,
    pub desktop_tx: tokio::sync::broadcast::Sender<HostMessage>,
    pub auto_resume_attempts: AutoResumeAttemptMap,
    cached_workspaces: Arc<RwLock<(Option<SystemTime>, WorkspacesConfig)>>,
    cached_config: Arc<RwLock<(Option<SystemTime>, HostConfig)>>,
}

impl DaemonState {
    pub fn new(
        paths: HippoPaths,
        config: HostConfig,
        store: Store,
        quota: QuotaManager,
        runner: JobRunner,
        ide_bridge: IdeBridgeState,
    ) -> Self {
        let ws_cfg = load_workspaces(&paths).unwrap_or_default();
        let ws_mtime = file_mtime(&paths.workspaces_file());
        let cfg_mtime = file_mtime(&paths.config_file());
        let (desktop_tx, _) = tokio::sync::broadcast::channel(32);
        Self {
            paths,
            config: config.clone(),
            store,
            quota,
            runner,
            ide_bridge,
            devices_lock: Arc::new(Mutex::new(())),
            direct_conn_sem: Arc::new(Semaphore::new(MAX_DIRECT_CONNECTIONS)),
            seen_handshakes: Arc::new(Mutex::new(VecDeque::with_capacity(MAX_REPLAY_CACHE))),
            desktop_tx,
            auto_resume_attempts: Arc::new(Mutex::new(HashMap::new())),
            cached_workspaces: Arc::new(RwLock::new((ws_mtime, ws_cfg))),
            cached_config: Arc::new(RwLock::new((cfg_mtime, config))),
        }
    }

    async fn get_workspaces(&self) -> WorkspacesConfig {
        let path = self.paths.workspaces_file();
        let mtime = file_mtime(&path);
        {
            let guard = self.cached_workspaces.read().await;
            if guard.0 == mtime {
                return guard.1.clone();
            }
        }
        let paths = self.paths.clone();
        let fresh =
            tokio::task::spawn_blocking(move || load_workspaces(&paths).unwrap_or_default())
                .await
                .unwrap_or_default();
        *self.cached_workspaces.write().await = (mtime, fresh.clone());
        fresh
    }

    async fn find_workspace(&self, id: &str) -> Option<RegisteredWorkspace> {
        self.get_workspaces()
            .await
            .workspaces
            .into_iter()
            .find(|w| w.id == id)
    }

    async fn get_config(&self) -> HostConfig {
        let path = self.paths.config_file();
        let mtime = file_mtime(&path);
        {
            let guard = self.cached_config.read().await;
            if guard.0 == mtime {
                return guard.1.clone();
            }
        }
        let paths = self.paths.clone();
        let fallback = self.config.clone();
        let fresh = tokio::task::spawn_blocking(move || {
            load_or_init_host_config(&paths)
                .map(|(c, _)| c)
                .unwrap_or(fallback)
        })
        .await
        .unwrap_or_else(|_| self.config.clone());
        *self.cached_config.write().await = (mtime, fresh.clone());
        fresh
    }

    async fn update_config(&self, cfg: &HostConfig) -> anyhow::Result<()> {
        let paths = self.paths.clone();
        let cfg_clone = cfg.clone();
        tokio::task::spawn_blocking(move || save_host_config(&paths, &cfg_clone)).await??;
        let mtime = file_mtime(&self.paths.config_file());
        *self.cached_config.write().await = (mtime, cfg.clone());
        Ok(())
    }
}

fn file_mtime(path: &std::path::Path) -> Option<SystemTime> {
    fs::metadata(path).and_then(|m| m.modified()).ok()
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum DirectPacket {
    HandshakeInit(HandshakeInit),
    HandshakeAck(hippo_proto::HandshakeAck),
    Frame(EncryptedFrame),
    Rejected { reason: String },
}

pub async fn serve_direct_ws_on_listener(
    listener: tokio::net::TcpListener,
    state: DaemonState,
) -> anyhow::Result<()> {
    let local_addr = listener.local_addr()?;
    let app = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/ws", get(direct_ws_handler))
        .with_state(state);

    info!("direct E2EE WebSocket listening on {}", local_addr);
    axum::serve(listener, app).await?;
    Ok(())
}

async fn direct_ws_handler(
    ws: WebSocketUpgrade,
    RawQuery(query): RawQuery,
    State(state): State<DaemonState>,
) -> impl IntoResponse {
    if query.as_deref() == Some("probe=1") {
        return StatusCode::NO_CONTENT.into_response();
    }
    let Ok(permit) = state.direct_conn_sem.clone().try_acquire_owned() else {
        return (StatusCode::SERVICE_UNAVAILABLE, "too many connections").into_response();
    };
    ws.max_message_size(192 * 1024 * 1024)
        .on_upgrade(move |socket| async move {
            let _permit = permit;
            handle_direct_socket(socket, state).await;
        })
        .into_response()
}

async fn handle_direct_socket(socket: WebSocket, state: DaemonState) {
    info!("direct WebSocket client connected");
    let (ws_tx, mut ws_rx) = socket.split();
    let (out_tx, out_rx) = mpsc::channel::<Message>(256);
    let writer = spawn_ws_writer(ws_tx, out_rx);

    // Wait for HandshakeInit within HANDSHAKE_TIMEOUT before spawning broadcast forwarders.
    let cipher_opt: Option<SessionCipher>;
    let deadline = tokio::time::Instant::now() + HANDSHAKE_TIMEOUT;
    loop {
        let next = match tokio::time::timeout_at(deadline, ws_rx.next()).await {
            Ok(n) => n,
            Err(_) => {
                warn!("direct WS handshake timed out");
                writer.abort();
                return;
            }
        };
        let Some(Ok(msg)) = next else {
            writer.abort();
            return;
        };
        let raw = match msg {
            Message::Text(raw) => raw,
            Message::Ping(payload) => {
                let _ = out_tx.send(Message::Pong(payload)).await;
                continue;
            }
            Message::Close(_) => {
                writer.abort();
                return;
            }
            _ => continue,
        };
        if raw.len() > 64 * 1024 {
            warn!("oversized pre-handshake packet ({} bytes)", raw.len());
            writer.abort();
            return;
        }
        let Ok(pkt) = serde_json::from_str::<DirectPacket>(&raw) else {
            continue;
        };
        if let DirectPacket::HandshakeInit(init) = pkt {
            match verify_and_accept_handshake(&state, &init).await {
                Ok((ack, session_cipher)) => {
                    cipher_opt = Some(session_cipher);
                    if let Ok(s) = serde_json::to_string(&DirectPacket::HandshakeAck(ack)) {
                        let _ = out_tx.send(Message::Text(s)).await;
                    }
                    break;
                }
                Err(reason) => {
                    warn!("rejected handshake from {}: {}", init.client_id, reason);
                    if let Ok(s) = serde_json::to_string(&DirectPacket::Rejected { reason }) {
                        let _ = out_tx.send(Message::Text(s)).await;
                    }
                    drop(out_tx);
                    let _ = tokio::time::timeout(Duration::from_millis(500), writer).await;
                    return;
                }
            }
        }
    }

    let Some(cipher) = cipher_opt else {
        writer.abort();
        return;
    };
    let cipher_shared = Arc::new(Mutex::new(cipher));
    let (host_msg_tx, mut host_msg_rx) = mpsc::channel::<HostMessage>(256);

    // Single outbound encrypt+frame task preserves monotonic send_seq without holding mutex across WS sends.
    let enc_cipher = cipher_shared.clone();
    let enc_out_tx = out_tx.clone();
    let enc_task = tokio::spawn(async move {
        while let Some(resp) = host_msg_rx.recv().await {
            let Ok(bytes) = serde_json::to_vec(&resp) else {
                continue;
            };
            let frame_res = {
                let mut guard = enc_cipher.lock().await;
                guard.encrypt(&bytes)
            };
            if let Ok(ef) = frame_res {
                if let Ok(txt) = serde_json::to_string(&DirectPacket::Frame(ef)) {
                    if enc_out_tx.send(Message::Text(txt)).await.is_err() {
                        break;
                    }
                }
            }
        }
    });

    let fwd_tx = host_msg_tx.clone();
    let forwarder = spawn_broadcast_forwarder(&state, move |host_msg| {
        let _ = fwd_tx.try_send(host_msg);
    });

    let mut ping_interval = tokio::time::interval(DIRECT_PING_INTERVAL);
    ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    ping_interval.tick().await;

    loop {
        let next_msg = tokio::select! {
            _ = ping_interval.tick() => {
                if out_tx.send(Message::Ping(Vec::new())).await.is_err() {
                    break;
                }
                continue;
            }
            msg = ws_rx.next() => match msg {
                Some(Ok(m)) => m,
                _ => break,
            }
        };
        let raw = match next_msg {
            Message::Text(raw) => raw,
            Message::Ping(payload) => {
                if out_tx.send(Message::Pong(payload)).await.is_err() {
                    break;
                }
                continue;
            }
            Message::Pong(_) => continue,
            Message::Close(_) => break,
            _ => continue,
        };
        let Ok(pkt) = serde_json::from_str::<DirectPacket>(&raw) else {
            continue;
        };

        if let DirectPacket::Frame(frame) = pkt {
            let pt = {
                let mut guard = cipher_shared.lock().await;
                match guard.decrypt(&frame) {
                    Ok(pt) => pt,
                    Err(e) => {
                        warn!("direct WS frame decrypt failed: {e}");
                        break;
                    }
                }
            };
            let Ok(req) = serde_json::from_slice::<ClientMessage>(&pt) else {
                continue;
            };
            let st = state.clone();
            let tx = host_msg_tx.clone();
            tokio::spawn(async move {
                let responses = handle_rpc(&st, req).await;
                for resp in responses {
                    if tx.send(resp).await.is_err() {
                        break;
                    }
                }
            });
        }
    }

    forwarder.abort();
    enc_task.abort();
    writer.abort();
}

pub async fn run_relay_loop(relay_url: String, state: DaemonState) {
    crate::ensure_rustls_crypto_provider();
    loop {
        info!("connecting to relay {}", relay_url);
        match connect_async(&relay_url).await {
            Ok((ws, _)) => {
                if let Err(e) = handle_relay_connection(ws, &state).await {
                    warn!("relay session ended: {}", e);
                }
            }
            Err(e) => {
                warn!("relay connect failed: {}", e);
            }
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
}

async fn handle_relay_connection<S>(
    ws: tokio_tungstenite::WebSocketStream<S>,
    state: &DaemonState,
) -> anyhow::Result<()>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let (mut ws_tx, mut ws_rx) = ws.split();

    // Wait for RelayEnvelope::Challenge and respond with signed RegisterHost.
    let challenge_msg = tokio::time::timeout(HANDSHAKE_TIMEOUT, ws_rx.next())
        .await
        .map_err(|_| anyhow::anyhow!("relay challenge timed out"))?
        .ok_or_else(|| anyhow::anyhow!("relay closed before challenge"))??;
    let TMsg::Text(challenge_raw) = challenge_msg else {
        anyhow::bail!("unexpected non-text relay challenge");
    };
    let RelayEnvelope::Challenge { nonce_b64 } = serde_json::from_str(&challenge_raw)? else {
        anyhow::bail!("expected relay challenge envelope");
    };
    let host_keys = state.config.keypair()?;
    let sig_b64 = sign_relay_host_auth(state.config.host_id, &host_keys, &nonce_b64)?;
    let reg = serde_json::to_string(&RelayEnvelope::RegisterHost {
        host_id: state.config.host_id,
        host_ed25519_pk: host_keys.public_b64(),
        signature_b64: sig_b64,
    })?;
    ws_tx.send(TMsg::Text(reg)).await?;

    let (out_tx, mut out_rx) = mpsc::channel::<TMsg>(256);
    let writer = tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            if ws_tx.send(msg).await.is_err() {
                break;
            }
        }
    });

    let sessions: Arc<Mutex<HashMap<Uuid, SessionCipher>>> = Arc::new(Mutex::new(HashMap::new()));
    let (rpc_out_tx, mut rpc_out_rx) = mpsc::channel::<(Uuid, HostMessage)>(256);

    let host_id = state.config.host_id;
    let enc_sessions = sessions.clone();
    let enc_out_tx = out_tx.clone();
    let enc_task = tokio::spawn(async move {
        while let Some((cid, resp)) = rpc_out_rx.recv().await {
            let Ok(bytes) = serde_json::to_vec(&resp) else {
                continue;
            };
            let frame_res = {
                let mut map = enc_sessions.lock().await;
                map.get_mut(&cid).map(|c| c.encrypt(&bytes))
            };
            if let Some(Ok(ef)) = frame_res {
                if let Ok(payload_json) = serde_json::to_string(&ef) {
                    if let Ok(route) = serde_json::to_string(&RelayEnvelope::Route {
                        host_id,
                        client_id: cid,
                        kind: RelayKind::EncryptedFrame,
                        payload_json,
                    }) {
                        let _ = enc_out_tx.send(TMsg::Text(route)).await;
                    }
                }
            }
        }
    });

    let fwd_tx = out_tx.clone();
    let fwd_sessions = sessions.clone();

    let forwarder = spawn_broadcast_forwarder(state, move |host_msg| {
        let Ok(pt) = serde_json::to_vec(&host_msg) else {
            return;
        };
        let fwd_sessions = fwd_sessions.clone();
        let fwd_tx = fwd_tx.clone();
        tokio::spawn(async move {
            let mut routes = Vec::new();
            {
                let mut map = fwd_sessions.lock().await;
                for (client_id, cipher) in map.iter_mut() {
                    if let Ok(frame) = cipher.encrypt(&pt) {
                        if let Ok(payload_json) = serde_json::to_string(&frame) {
                            if let Ok(route) = serde_json::to_string(&RelayEnvelope::Route {
                                host_id,
                                client_id: *client_id,
                                kind: RelayKind::EncryptedFrame,
                                payload_json,
                            }) {
                                routes.push(route);
                            }
                        }
                    }
                }
            }
            for route in routes {
                let _ = fwd_tx.try_send(TMsg::Text(route));
            }
        });
    });

    const RELAY_PING_INTERVAL: Duration = Duration::from_secs(30);
    const RELAY_READ_TIMEOUT: Duration = Duration::from_secs(90);

    let mut ping_interval = tokio::time::interval(RELAY_PING_INTERVAL);
    ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // Skip immediate first tick so we start pinging after 30s.
    ping_interval.tick().await;
    let read_deadline = tokio::time::sleep(RELAY_READ_TIMEOUT);
    tokio::pin!(read_deadline);

    loop {
        let next_msg = tokio::select! {
            _ = ping_interval.tick() => {
                if out_tx.send(TMsg::Ping(Vec::new())).await.is_err() {
                    break;
                }
                continue;
            }
            _ = &mut read_deadline => {
                warn!("relay connection read timeout; reconnecting");
                break;
            }
            msg = ws_rx.next() => match msg {
                Some(m) => m,
                None => break,
            }
        };

        read_deadline
            .as_mut()
            .reset(tokio::time::Instant::now() + RELAY_READ_TIMEOUT);

        let raw = match next_msg? {
            TMsg::Text(raw) => raw,
            TMsg::Ping(payload) => {
                let _ = out_tx.send(TMsg::Pong(payload)).await;
                continue;
            }
            TMsg::Pong(_) => continue,
            TMsg::Close(_) => break,
            _ => continue,
        };
        let Ok(env) = serde_json::from_str::<RelayEnvelope>(&raw) else {
            continue;
        };
        match env {
            RelayEnvelope::PeerOffline {
                host_id: msg_host,
                client_id: Some(cid),
            } if msg_host == host_id => {
                sessions.lock().await.remove(&cid);
                debug!("cleared relay session for offline client {}", cid);
            }
            RelayEnvelope::Route {
                host_id: msg_host,
                client_id,
                kind,
                payload_json,
            } if msg_host == host_id => match kind {
                RelayKind::HandshakeInit => {
                    let Ok(init) = serde_json::from_str::<HandshakeInit>(&payload_json) else {
                        continue;
                    };
                    if init.client_id != client_id {
                        warn!(
                            "rejected relay HandshakeInit client_id mismatch ({} vs {})",
                            client_id, init.client_id
                        );
                        continue;
                    }
                    match verify_and_accept_handshake(state, &init).await {
                        Ok((ack, cipher)) => {
                            sessions.lock().await.insert(client_id, cipher);
                            let route = serde_json::to_string(&RelayEnvelope::Route {
                                host_id,
                                client_id,
                                kind: RelayKind::HandshakeAck,
                                payload_json: serde_json::to_string(&ack)?,
                            })?;
                            let _ = out_tx.send(TMsg::Text(route)).await;
                        }
                        Err(e) => {
                            warn!("relay handshake rejected: {}", e);
                        }
                    }
                }
                RelayKind::EncryptedFrame => {
                    let Ok(frame) = serde_json::from_str::<EncryptedFrame>(&payload_json) else {
                        continue;
                    };
                    let pt = {
                        let mut map = sessions.lock().await;
                        let Some(cipher) = map.get_mut(&client_id) else {
                            continue;
                        };
                        match cipher.decrypt(&frame) {
                            Ok(pt) => pt,
                            Err(e) => {
                                // Do not delete active SessionCipher on invalid/spoofed outer frame.
                                warn!("relay decrypt error for {}: {}", client_id, e);
                                continue;
                            }
                        }
                    };
                    let Ok(req) = serde_json::from_slice::<ClientMessage>(&pt) else {
                        continue;
                    };
                    let st = state.clone();
                    let tx = rpc_out_tx.clone();
                    tokio::spawn(async move {
                        let responses = handle_rpc(&st, req).await;
                        for resp in responses {
                            if tx.send((client_id, resp)).await.is_err() {
                                break;
                            }
                        }
                    });
                }
                RelayKind::HandshakeAck => {}
            },
            _ => {}
        }
    }

    forwarder.abort();
    enc_task.abort();
    writer.abort();
    Ok(())
}

fn spawn_ws_writer(
    mut ws_tx: futures_util::stream::SplitSink<WebSocket, Message>,
    mut out_rx: mpsc::Receiver<Message>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            if ws_tx.send(msg).await.is_err() {
                break;
            }
        }
    })
}

fn spawn_broadcast_forwarder<F>(state: &DaemonState, mut on_msg: F) -> tokio::task::JoinHandle<()>
where
    F: FnMut(HostMessage) + Send + 'static,
{
    let mut events_rx = state.runner.subscribe();
    let mut quota_rx = state.quota.subscribe();
    let mut desktop_rx = state.desktop_tx.subscribe();
    tokio::spawn(async move {
        loop {
            let host_msg = tokio::select! {
                res = events_rx.recv() => match res {
                    Ok(env) => HostMessage::JobEventEnvelope(env),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                },
                res = quota_rx.recv() => match res {
                    Ok(quotas) => HostMessage::QuotasSnapshot { quotas },
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                },
                res = desktop_rx.recv() => match res {
                    Ok(msg) => msg,
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                },
            };
            on_msg(host_msg);
        }
    })
}

fn verify_and_consume_pairing(
    reg: &mut crate::config::DevicesRegistry,
    paths: &crate::config::HippoPaths,
    init: &HandshakeInit,
    now: i64,
    missing_msg: &str,
) -> std::result::Result<(), String> {
    let Some(pending) = reg.pending_pairing_secret.as_mut() else {
        return Err(missing_msg.into());
    };
    if pending.expires_at_unix < now {
        reg.pending_pairing_secret = None;
        let _ = save_devices(paths, reg);
        return Err("pairing code expired — run `hippo pair`".into());
    }
    if !verify_pairing_proof(init, &pending.secret).unwrap_or(false) {
        pending.failed_attempts = pending.failed_attempts.saturating_add(1);
        if pending.failed_attempts >= MAX_PAIRING_ATTEMPTS {
            reg.pending_pairing_secret = None;
        }
        let _ = save_devices(paths, reg);
        return Err("invalid pairing proof".into());
    }
    Ok(())
}

async fn verify_and_accept_handshake(
    state: &DaemonState,
    init: &HandshakeInit,
) -> std::result::Result<(hippo_proto::HandshakeAck, SessionCipher), String> {
    let now = Utc::now().timestamp();
    if (now - init.timestamp_unix).abs() > MAX_HANDSHAKE_SKEW_SECS {
        return Err("handshake timestamp skewed or expired".into());
    }

    // Reject replayed HandshakeInit nonces within the active skew window.
    {
        let mut seen = state.seen_handshakes.lock().await;
        while let Some((_, _, ts)) = seen.front() {
            if (now - *ts).abs() > MAX_HANDSHAKE_SKEW_SECS {
                seen.pop_front();
            } else {
                break;
            }
        }
        if seen
            .iter()
            .any(|(cid, nonce, _)| *cid == init.client_id && nonce == &init.client_nonce_b64)
        {
            return Err("replayed handshake nonce".into());
        }
    }

    let _guard = state.devices_lock.lock().await;
    let mut reg = load_devices(&state.paths).map_err(|e| e.to_string())?;
    let host_keys = state.config.keypair().map_err(|e| e.to_string())?;

    let res = if let Some(existing) = reg.devices.get(&init.client_id).cloned() {
        if existing.revoked {
            return Err("device is revoked".into());
        }
        if existing.ed25519_public_b64 != init.client_ed25519_pk {
            if init.pairing_proof_b64.is_none() {
                return Err(
                    "device public key mismatch — scan a fresh QR from `hippo pair`".into(),
                );
            }
            verify_and_consume_pairing(
                &mut reg,
                &state.paths,
                init,
                now,
                "device public key mismatch and no active pairing session — run `hippo pair`",
            )?;
            let (ack, cipher) = accept_client_handshake(init, state.config.host_id, &host_keys)
                .map_err(|e| format!("handshake verification failed: {e}"))?;
            if let Some(dev) = reg.devices.get_mut(&init.client_id) {
                dev.name = init.client_name.clone();
                dev.ed25519_public_b64 = init.client_ed25519_pk.clone();
                dev.paired_at = Utc::now();
            }
            reg.pending_pairing_secret = None;
            save_devices(&state.paths, &reg).map_err(|e| e.to_string())?;
            info!(
                "re-paired existing device '{}' ({}) with updated key",
                init.client_name, init.client_id
            );
            (ack, cipher)
        } else {
            accept_client_handshake(init, state.config.host_id, &host_keys)
                .map_err(|e| format!("handshake verification failed: {e}"))?
        }
    } else {
        verify_and_consume_pairing(
            &mut reg,
            &state.paths,
            init,
            now,
            "unknown device and no active pairing session — run `hippo pair`",
        )?;
        let (ack, cipher) = accept_client_handshake(init, state.config.host_id, &host_keys)
            .map_err(|e| format!("handshake verification failed: {e}"))?;
        reg.devices.insert(
            init.client_id,
            PairedDevice {
                client_id: init.client_id,
                name: init.client_name.clone(),
                ed25519_public_b64: init.client_ed25519_pk.clone(),
                paired_at: Utc::now(),
                revoked: false,
            },
        );
        reg.pending_pairing_secret = None;
        save_devices(&state.paths, &reg).map_err(|e| e.to_string())?;
        info!(
            "paired new device '{}' ({})",
            init.client_name, init.client_id
        );
        (ack, cipher)
    };

    let mut seen = state.seen_handshakes.lock().await;
    if seen.len() >= MAX_REPLAY_CACHE {
        seen.pop_front();
    }
    seen.push_back((
        init.client_id,
        init.client_nonce_b64.clone(),
        init.timestamp_unix,
    ));

    Ok(res)
}

async fn run_blocking_ws<T, F>(f: F) -> std::result::Result<T, Box<HostMessage>>
where
    T: Send + 'static,
    F: FnOnce() -> std::result::Result<T, crate::workspace::WorkspaceError> + Send + 'static,
{
    match tokio::task::spawn_blocking(f).await {
        Ok(Ok(v)) => Ok(v),
        Ok(Err(e)) => Err(Box::new(err_msg(None, e.code, e.message))),
        Err(e) => Err(Box::new(err_msg(None, ErrorCode::Internal, e.to_string()))),
    }
}

async fn run_blocking_store<T, F>(f: F) -> std::result::Result<T, Box<HostMessage>>
where
    T: Send + 'static,
    F: FnOnce() -> anyhow::Result<T> + Send + 'static,
{
    match tokio::task::spawn_blocking(f).await {
        Ok(Ok(v)) => Ok(v),
        Ok(Err(e)) => Err(Box::new(err_msg(None, ErrorCode::Internal, e.to_string()))),
        Err(e) => Err(Box::new(err_msg(None, ErrorCode::Internal, e.to_string()))),
    }
}

async fn merge_ide_conversations(
    state: &DaemonState,
    workspace_id: &str,
    mut list: Vec<hippo_proto::ConversationSummary>,
    external_id_map: std::collections::HashMap<String, String>,
) -> Vec<hippo_proto::ConversationSummary> {
    let Some(ws) = state.find_workspace(workspace_id).await else {
        return list;
    };
    let known_external_ids: std::collections::HashSet<String> =
        external_id_map.values().cloned().collect();
    let ws_id = workspace_id.to_string();
    let root = ws.root_path.clone();
    let root_oc = ws.root_path.clone();
    let root_claude = ws.root_path.clone();
    let known_oc = known_external_ids.clone();
    let known_claude = known_external_ids.clone();
    let (ide_items, oc_items, claude_items, running_agy, running_oc) = tokio::join!(
        tokio::task::spawn_blocking(move || {
            crate::agy_history::list_workspace_ide_conversations(&root, &known_external_ids)
        }),
        tokio::task::spawn_blocking(move || {
            crate::opencode_history::list_workspace_opencode_sessions(&root_oc, &known_oc)
        }),
        tokio::task::spawn_blocking(move || {
            crate::claude_history::list_workspace_claude_sessions(&root_claude, &known_claude)
        }),
        tokio::task::spawn_blocking(crate::agy_history::running_ide_conversation_ids),
        tokio::task::spawn_blocking(crate::opencode_history::running_opencode_session_ids)
    );

    let running_agy = running_agy.unwrap_or_default();
    let running_oc = running_oc.unwrap_or_default();
    for conv in &mut list {
        if conv.active_status.is_some() {
            continue;
        }
        if let Some(ext_id) = external_id_map.get(&conv.id) {
            let is_running = match conv.adapter.as_str() {
                "agy" => running_agy.contains(ext_id),
                "opencode" => running_oc.contains(ext_id),
                _ => false,
            };
            if is_running {
                conv.active_status = Some("running".to_string());
            }
        }
    }

    for item in ide_items.unwrap_or_default() {
        list.push(hippo_proto::ConversationSummary {
            id: format!(
                "{}{}",
                crate::agy_history::AGY_IDE_CONV_PREFIX,
                item.conversation_id
            ),
            workspace_id: ws_id.clone(),
            adapter: "agy".to_string(),
            title: item.title,
            updated_at: item.updated_at,
            message_count: item.message_count,
            active_status: item.active_status,
        });
    }
    for item in oc_items.unwrap_or_default() {
        list.push(hippo_proto::ConversationSummary {
            id: format!(
                "{}{}",
                crate::opencode_history::OPENCODE_SYS_CONV_PREFIX,
                item.session_id
            ),
            workspace_id: ws_id.clone(),
            adapter: "opencode".to_string(),
            title: item.title,
            updated_at: item.updated_at,
            message_count: item.message_count,
            active_status: item.active_status,
        });
    }
    for item in claude_items.unwrap_or_default() {
        list.push(hippo_proto::ConversationSummary {
            id: format!(
                "{}{}",
                crate::claude_history::CLAUDE_SYS_CONV_PREFIX,
                item.session_id
            ),
            workspace_id: ws_id.clone(),
            adapter: "claude".to_string(),
            title: item.title,
            updated_at: item.updated_at,
            message_count: item.message_count,
            active_status: None,
        });
    }
    list.sort_by_key(|a| std::cmp::Reverse(a.updated_at));
    list.truncate(40);
    list
}

async fn mutate_and_list_conversations<F>(state: &DaemonState, op: F) -> Vec<HostMessage>
where
    F: FnOnce(&crate::store::Store) -> anyhow::Result<Option<String>> + Send + 'static,
{
    let store = state.store.clone();
    match run_blocking_store(move || {
        let Some(ws_id) = op(&store)? else {
            return Ok(None);
        };
        let list = store.list_conversations(&ws_id)?;
        let ext_map = store.list_external_session_id_map(&ws_id)?;
        Ok(Some((ws_id, list, ext_map)))
    })
    .await
    {
        Ok(Some((workspace_id, list, ext_map))) => {
            let conversations = merge_ide_conversations(state, &workspace_id, list, ext_map).await;
            vec![HostMessage::ConversationsList {
                workspace_id,
                conversations,
            }]
        }
        Ok(None) => vec![err_msg(None, ErrorCode::NotFound, "unknown conversation")],
        Err(e) => vec![*e],
    }
}

async fn handle_rpc(state: &DaemonState, msg: ClientMessage) -> Vec<HostMessage> {
    match msg {
        ClientMessage::Ping => vec![HostMessage::Pong {
            server_time: Utc::now(),
        }],
        ClientMessage::ListWorkspaces => {
            let cfg = state.get_workspaces().await;
            let mut out = Vec::with_capacity(cfg.workspaces.len());
            for w in cfg.workspaces {
                let root_str = w.root_path.to_string_lossy().into_owned();
                let ide_connected = state.ide_bridge.context_for_root(&root_str).await.is_some();
                out.push(WorkspaceInfo {
                    id: w.id,
                    name: w.name,
                    root_path: root_str,
                    ide_connected,
                });
            }
            let host_cfg = state.get_config().await;
            let pending_resumes = state
                .store
                .list_pending_quota_resumes()
                .unwrap_or_default()
                .into_iter()
                .map(|r| r.to_proto())
                .collect();
            let mut msgs = vec![HostMessage::WorkspacesList {
                workspaces: out,
                daemon_version: Some(crate::updater::CURRENT_VERSION.to_string()),
                auto_resume_on_quota_reset: host_cfg.auto_resume_on_quota_reset,
                pending_quota_resumes: pending_resumes,
            }];
            let direct_urls = crate::collect_direct_urls(&state.paths, &host_cfg);
            if !direct_urls.is_empty() || host_cfg.relay_url.is_some() {
                msgs.push(HostMessage::HostEndpoints {
                    direct_urls,
                    relay_url: host_cfg.relay_url.clone(),
                });
            }
            msgs
        }
        ClientMessage::ListAdapters => {
            let ide_ctxs = state.ide_bridge.all_contexts().await;
            let adapters = state.runner.available_adapters(&ide_ctxs).await;
            vec![HostMessage::AdaptersList { adapters }]
        }
        ClientMessage::GetTree { workspace_id, path } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            let p_clone = path.clone();
            match run_blocking_ws(move || list_tree(&ws.root_path, &p_clone)).await {
                Ok(entries) => vec![HostMessage::TreeListing {
                    workspace_id,
                    path,
                    entries,
                }],
                Err(e) => vec![*e],
            }
        }
        ClientMessage::ReadFile {
            workspace_id,
            path,
            max_bytes,
        } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            let root_str = ws.root_path.to_string_lossy().into_owned();
            let dirty = state.ide_bridge.is_file_dirty(&root_str, &path).await;
            let p_clone = path.clone();
            match run_blocking_ws(move || {
                read_file_checked_with_limit(&ws.root_path, &p_clone, max_bytes)
            })
            .await
            {
                Ok((content, sha256, truncated)) => vec![HostMessage::FileContent {
                    workspace_id,
                    path,
                    content,
                    sha256,
                    dirty_in_ide: dirty,
                    truncated,
                }],
                Err(e) => vec![*e],
            }
        }
        ClientMessage::ReadFileBytes {
            workspace_id,
            path,
            offset,
            limit,
            max_bytes,
        } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            let p_clone = path.clone();
            match run_blocking_ws(move || {
                read_file_bytes_checked_with_limit(
                    &ws.root_path,
                    &p_clone,
                    offset,
                    limit,
                    max_bytes,
                )
            })
            .await
            {
                Ok(chunk) => vec![HostMessage::FileBytes {
                    workspace_id,
                    path,
                    offset: chunk.offset,
                    total_bytes: chunk.total_bytes,
                    data_b64: chunk.data_b64,
                    mime_type: chunk.mime_type,
                    sha256: chunk.sha256,
                    eof: chunk.eof,
                }],
                Err(e) => vec![*e],
            }
        }
        ClientMessage::WriteFile {
            workspace_id,
            path,
            content,
            base_sha256,
            force_dirty,
        } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            let root_str = ws.root_path.to_string_lossy().into_owned();
            let dirty = state.ide_bridge.is_file_dirty(&root_str, &path).await;
            let p_clone = path.clone();
            match run_blocking_ws(move || {
                write_file_optimistic(
                    &ws.root_path,
                    &p_clone,
                    &content,
                    &base_sha256,
                    dirty,
                    force_dirty,
                )
            })
            .await
            {
                Ok(new_sha256) => {
                    state.ide_bridge.notify_file_updated(&root_str, &path).await;
                    vec![HostMessage::FileWriteResult {
                        workspace_id,
                        path,
                        new_sha256,
                    }]
                }
                Err(e) => vec![*e],
            }
        }
        ClientMessage::GetDiff { workspace_id } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            match git_diff(&ws.root_path).await {
                Ok(diff) => vec![HostMessage::DiffResult { workspace_id, diff }],
                Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
            }
        }
        ClientMessage::GetGitHistory {
            workspace_id,
            limit,
            offset,
        } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            let off = offset.unwrap_or(0);
            match git_history(&ws.root_path, limit.unwrap_or(25), off).await {
                Ok(data) => vec![HostMessage::GitHistory {
                    workspace_id,
                    is_git_repo: data.is_git_repo,
                    branch: data.branch,
                    working_files: data.working_files,
                    working_diff: data.working_diff,
                    commits: data.commits,
                    has_more_commits: data.has_more_commits,
                    offset: off,
                }],
                Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
            }
        }
        ClientMessage::GetCommitFileDiff {
            workspace_id,
            commit_hash,
            path,
            old_path,
        } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            match git_commit_file_diff(&ws.root_path, &commit_hash, &path, old_path.as_deref())
                .await
            {
                Ok((diff, file_content, truncated)) => vec![HostMessage::CommitFileDiff {
                    workspace_id,
                    commit_hash,
                    path,
                    diff,
                    file_content,
                    truncated,
                }],
                Err(e) => vec![err_msg(None, e.code, e.message)],
            }
        }
        ClientMessage::GetWorkingFileDiff { workspace_id, path } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            match git_working_file_diff(&ws.root_path, &path).await {
                Ok((diff, file_content, truncated)) => vec![HostMessage::WorkingFileDiff {
                    workspace_id,
                    path,
                    diff,
                    file_content,
                    truncated,
                }],
                Err(e) => vec![err_msg(None, e.code, e.message)],
            }
        }
        ClientMessage::RunPrompt {
            request_id,
            workspace_id,
            adapter,
            model,
            conversation_id,
            prompt,
            mode,
            include_ide_context,
            images,
            files,
        } => {
            let Some(ws) = state.find_workspace(&workspace_id).await else {
                return vec![err_msg(
                    Some(request_id),
                    ErrorCode::NotFound,
                    "unknown workspace",
                )];
            };
            let ide_ctx = if include_ide_context {
                state
                    .ide_bridge
                    .context_for_root(&ws.root_path.to_string_lossy())
                    .await
            } else {
                None
            };
            if let Some(ref cid) = conversation_id {
                let _ = state
                    .store
                    .delete_pending_quota_resume_for_conversation(cid);
                state.auto_resume_attempts.lock().await.remove(cid);
                broadcast_auto_resume_state(state).await;
            }
            match state.runner.spawn_prompt(
                workspace_id,
                ws.root_path,
                adapter,
                model,
                conversation_id,
                prompt,
                mode,
                ide_ctx,
                images,
                files,
            ) {
                Ok((job_id, conv_id)) => vec![HostMessage::JobAccepted {
                    request_id,
                    job_id,
                    conversation_id: Some(conv_id),
                }],
                Err(e) => vec![err_msg(
                    Some(request_id),
                    ErrorCode::InvalidRequest,
                    e.to_string(),
                )],
            }
        }
        ClientMessage::ListConversations { workspace_id } => {
            if state.find_workspace(&workspace_id).await.is_none() {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            }
            let store = state.store.clone();
            let ws_clone = workspace_id.clone();
            match run_blocking_store(move || {
                let list = store.list_conversations(&ws_clone)?;
                let ext_map = store.list_external_session_id_map(&ws_clone)?;
                Ok((list, ext_map))
            })
            .await
            {
                Ok((list, ext_map)) => {
                    let conversations =
                        merge_ide_conversations(state, &workspace_id, list, ext_map).await;
                    vec![HostMessage::ConversationsList {
                        workspace_id,
                        conversations,
                    }]
                }
                Err(e) => vec![*e],
            }
        }
        ClientMessage::LoadConversation { conversation_id } => {
            if let Some(agy_id) =
                conversation_id.strip_prefix(crate::agy_history::AGY_IDE_CONV_PREFIX)
            {
                let agy_id = agy_id.to_string();
                let store = state.store.clone();
                let cid = conversation_id.clone();
                let stored = run_blocking_store(move || store.load_conversation(&cid)).await;
                if let Ok(Some((workspace_id, adapter, mobile_turns))) = stored {
                    let Some(ws) = state.find_workspace(&workspace_id).await else {
                        return vec![err_msg(
                            None,
                            ErrorCode::PathForbidden,
                            "workspace not registered",
                        )];
                    };
                    let root = ws.root_path.clone();
                    let ide_turns = tokio::task::spawn_blocking(move || {
                        crate::agy_history::load_ide_conversation_turns(&root, &agy_id)
                    })
                    .await
                    .ok()
                    .flatten()
                    .unwrap_or_default();
                    let known_prompts: std::collections::HashSet<&str> =
                        mobile_turns.iter().map(|t| t.prompt.trim()).collect();
                    let mut turns: Vec<hippo_proto::ConversationTurn> = ide_turns
                        .into_iter()
                        .filter(|t| !known_prompts.contains(t.prompt.trim()))
                        .collect();
                    turns.extend(mobile_turns);
                    return vec![HostMessage::ConversationLoaded {
                        conversation_id,
                        workspace_id,
                        adapter,
                        turns,
                    }];
                }

                let workspaces = state.get_workspaces().await.workspaces;
                let found = tokio::task::spawn_blocking(move || {
                    for w in workspaces {
                        if let Some(turns) =
                            crate::agy_history::load_ide_conversation_turns(&w.root_path, &agy_id)
                        {
                            return Some((w.id, turns));
                        }
                    }
                    None
                })
                .await
                .ok()
                .flatten();

                return match found {
                    Some((workspace_id, turns)) => vec![HostMessage::ConversationLoaded {
                        conversation_id,
                        workspace_id,
                        adapter: "agy".to_string(),
                        turns,
                    }],
                    None => vec![err_msg(None, ErrorCode::NotFound, "unknown conversation")],
                };
            }

            if let Some(oc_id) =
                conversation_id.strip_prefix(crate::opencode_history::OPENCODE_SYS_CONV_PREFIX)
            {
                let oc_id = oc_id.to_string();
                let store = state.store.clone();
                let cid = conversation_id.clone();
                let stored = run_blocking_store(move || store.load_conversation(&cid)).await;
                if let Ok(Some((workspace_id, adapter, mobile_turns))) = stored {
                    let Some(ws) = state.find_workspace(&workspace_id).await else {
                        return vec![err_msg(
                            None,
                            ErrorCode::PathForbidden,
                            "workspace not registered",
                        )];
                    };
                    let root = ws.root_path.clone();
                    let sys_turns = tokio::task::spawn_blocking(move || {
                        crate::opencode_history::load_opencode_session_turns(&root, &oc_id)
                    })
                    .await
                    .ok()
                    .flatten()
                    .unwrap_or_default();
                    let known_prompts: std::collections::HashSet<&str> =
                        mobile_turns.iter().map(|t| t.prompt.trim()).collect();
                    let mut turns: Vec<hippo_proto::ConversationTurn> = sys_turns
                        .into_iter()
                        .filter(|t| !known_prompts.contains(t.prompt.trim()))
                        .collect();
                    turns.extend(mobile_turns);
                    return vec![HostMessage::ConversationLoaded {
                        conversation_id,
                        workspace_id,
                        adapter,
                        turns,
                    }];
                }

                let workspaces = state.get_workspaces().await.workspaces;
                let found = tokio::task::spawn_blocking(move || {
                    for w in workspaces {
                        if let Some(turns) = crate::opencode_history::load_opencode_session_turns(
                            &w.root_path,
                            &oc_id,
                        ) {
                            return Some((w.id, turns));
                        }
                    }
                    None
                })
                .await
                .ok()
                .flatten();

                return match found {
                    Some((workspace_id, turns)) => vec![HostMessage::ConversationLoaded {
                        conversation_id,
                        workspace_id,
                        adapter: "opencode".to_string(),
                        turns,
                    }],
                    None => vec![err_msg(None, ErrorCode::NotFound, "unknown conversation")],
                };
            }

            if let Some(claude_id) =
                conversation_id.strip_prefix(crate::claude_history::CLAUDE_SYS_CONV_PREFIX)
            {
                let claude_id = claude_id.to_string();
                let store = state.store.clone();
                let cid = conversation_id.clone();
                let stored = run_blocking_store(move || store.load_conversation(&cid)).await;
                if let Ok(Some((workspace_id, adapter, mobile_turns))) = stored {
                    let Some(ws) = state.find_workspace(&workspace_id).await else {
                        return vec![err_msg(
                            None,
                            ErrorCode::PathForbidden,
                            "workspace not registered",
                        )];
                    };
                    let root = ws.root_path.clone();
                    let sys_turns = tokio::task::spawn_blocking(move || {
                        crate::claude_history::load_claude_session_turns(&root, &claude_id)
                    })
                    .await
                    .ok()
                    .flatten()
                    .unwrap_or_default();
                    let known_prompts: std::collections::HashSet<&str> =
                        mobile_turns.iter().map(|t| t.prompt.trim()).collect();
                    let mut turns: Vec<hippo_proto::ConversationTurn> = sys_turns
                        .into_iter()
                        .filter(|t| !known_prompts.contains(t.prompt.trim()))
                        .collect();
                    turns.extend(mobile_turns);
                    return vec![HostMessage::ConversationLoaded {
                        conversation_id,
                        workspace_id,
                        adapter,
                        turns,
                    }];
                }

                let workspaces = state.get_workspaces().await.workspaces;
                let found = tokio::task::spawn_blocking(move || {
                    for w in workspaces {
                        if let Some(turns) = crate::claude_history::load_claude_session_turns(
                            &w.root_path,
                            &claude_id,
                        ) {
                            return Some((w.id, turns));
                        }
                    }
                    None
                })
                .await
                .ok()
                .flatten();

                return match found {
                    Some((workspace_id, turns)) => vec![HostMessage::ConversationLoaded {
                        conversation_id,
                        workspace_id,
                        adapter: "claude".to_string(),
                        turns,
                    }],
                    None => vec![err_msg(None, ErrorCode::NotFound, "unknown conversation")],
                };
            }

            let store = state.store.clone();
            let cid = conversation_id.clone();
            match run_blocking_store(move || store.load_conversation(&cid)).await {
                Ok(Some((workspace_id, adapter, turns))) => {
                    if state.find_workspace(&workspace_id).await.is_none() {
                        return vec![err_msg(
                            None,
                            ErrorCode::PathForbidden,
                            "workspace not registered",
                        )];
                    }
                    vec![HostMessage::ConversationLoaded {
                        conversation_id,
                        workspace_id,
                        adapter,
                        turns,
                    }]
                }
                Ok(None) => vec![err_msg(None, ErrorCode::NotFound, "unknown conversation")],
                Err(e) => vec![*e],
            }
        }
        ClientMessage::RenameConversation {
            conversation_id,
            title,
        } => {
            mutate_and_list_conversations(state, move |store| {
                store.rename_conversation(&conversation_id, &title)
            })
            .await
        }
        ClientMessage::DeleteConversation { conversation_id } => {
            state
                .runner
                .drop_conversation_process(&conversation_id)
                .await;
            mutate_and_list_conversations(state, move |store| {
                store.delete_conversation(&conversation_id)
            })
            .await
        }
        ClientMessage::ResumeJob {
            job_id,
            last_seen_seq,
        } => {
            let store = state.store.clone();
            match run_blocking_store(move || store.events_since(job_id, last_seen_seq)).await {
                Ok(events) => events
                    .into_iter()
                    .map(HostMessage::JobEventEnvelope)
                    .collect(),
                Err(e) => vec![*e],
            }
        }
        ClientMessage::CancelJob { job_id } => {
            if !state.runner.cancel_job(job_id).await {
                return vec![err_msg(None, ErrorCode::NotFound, "job not active")];
            }
            vec![]
        }
        ClientMessage::ApprovalDecision {
            approval_id,
            approved,
            ..
        } => {
            if !state.runner.resolve_approval(approval_id, approved).await {
                return vec![err_msg(
                    None,
                    ErrorCode::NotFound,
                    "approval request expired or unknown",
                )];
            }
            vec![]
        }
        ClientMessage::ResetSession {
            workspace_id,
            adapter,
        } => {
            if let Err(e) = state.runner.reset_session(&workspace_id, &adapter).await {
                return vec![err_msg(None, ErrorCode::Internal, e.to_string())];
            }
            vec![HostMessage::SessionReset {
                workspace_id,
                adapter,
            }]
        }
        ClientMessage::GetQuotas { workspace_id } => {
            let cfg = state.get_config().await;
            let workspace_root = match workspace_id.as_deref() {
                Some(id) => state.find_workspace(id).await.map(|ws| ws.root_path),
                None => None,
            };
            state.quota.set_active_workspace(workspace_root.clone());
            state.quota.trigger_agy_refresh_if_stale(cfg.clone());
            let quota = state.quota.clone();
            let quotas = tokio::task::spawn_blocking(move || {
                quota.snapshot_for_workspace(&cfg, workspace_root.as_deref())
            })
            .await
            .unwrap_or_default();
            vec![HostMessage::QuotasSnapshot { quotas }]
        }
        ClientMessage::SetQuotaBudget {
            provider,
            max_requests,
            window_hours,
        } => {
            let mut cfg = state.get_config().await;
            match max_requests {
                Some(reqs) if reqs > 0 => {
                    cfg.quota_budgets.insert(
                        provider,
                        QuotaBudgetConfig {
                            max_requests: reqs,
                            window_hours: window_hours.unwrap_or(1).max(1),
                        },
                    );
                }
                _ => {
                    cfg.quota_budgets.remove(&provider);
                }
            }
            if let Err(e) = state.update_config(&cfg).await {
                return vec![err_msg(None, ErrorCode::Internal, e.to_string())];
            }
            let quota = state.quota.clone();
            let quotas = tokio::task::spawn_blocking(move || quota.snapshot(&cfg))
                .await
                .unwrap_or_default();
            vec![HostMessage::QuotasSnapshot { quotas }]
        }
        ClientMessage::SetAutoResumeOnQuotaReset { enabled } => {
            let mut cfg = state.get_config().await;
            cfg.auto_resume_on_quota_reset = enabled;
            if let Err(e) = state.update_config(&cfg).await {
                return vec![err_msg(None, ErrorCode::Internal, e.to_string())];
            }
            if !enabled {
                if let Ok(rows) = state.store.list_pending_quota_resumes() {
                    for r in rows {
                        let _ = state.store.delete_pending_quota_resume(&r.id);
                    }
                }
                state.auto_resume_attempts.lock().await.clear();
            }
            let msg = current_auto_resume_state_msg(state, &cfg).await;
            let _ = state.desktop_tx.send(msg.clone());
            vec![msg]
        }
        ClientMessage::CancelQuotaResume { id } => {
            let _ = state.store.delete_pending_quota_resume(&id);
            let cfg = state.get_config().await;
            let msg = current_auto_resume_state_msg(state, &cfg).await;
            let _ = state.desktop_tx.send(msg.clone());
            vec![msg]
        }
        ClientMessage::ListPreviewPorts => {
            let blocked = blocked_internal_ports(state).await;
            let ports = crate::preview::discover_preview_ports(&blocked).await;
            vec![HostMessage::PreviewPortsList { ports }]
        }
        ClientMessage::ProxyHttpRequest {
            request_id,
            port,
            method,
            path_and_query,
            headers,
            body_b64,
        } => {
            let blocked = blocked_internal_ports(state).await;
            let res = crate::preview::proxy_loopback_http(
                port,
                &blocked,
                &method,
                &path_and_query,
                headers,
                &body_b64,
            )
            .await;
            vec![crate::preview::make_proxy_response(request_id, res)]
        }
    }
}

const MAX_AUTO_RESUME_ATTEMPTS: u32 = 5;

async fn current_auto_resume_state_msg(state: &DaemonState, cfg: &HostConfig) -> HostMessage {
    let store = state.store.clone();
    let pending = tokio::task::spawn_blocking(move || {
        store
            .list_pending_quota_resumes()
            .unwrap_or_default()
            .into_iter()
            .map(|r| r.to_proto())
            .collect()
    })
    .await
    .unwrap_or_default();
    HostMessage::AutoResumeState {
        enabled: cfg.auto_resume_on_quota_reset,
        pending,
    }
}

async fn broadcast_auto_resume_state(state: &DaemonState) {
    let cfg = state.get_config().await;
    let msg = current_auto_resume_state_msg(state, &cfg).await;
    let _ = state.desktop_tx.send(msg);
}

pub(crate) async fn handle_quota_paused_event(
    state: &DaemonState,
    ev: crate::runner::QuotaPausedEvent,
) {
    let cfg = state.get_config().await;
    if ev.adapter == "agy" {
        state.quota.trigger_agy_refresh_if_stale(cfg.clone());
    }
    state.quota.broadcast_snapshot(&cfg);
    if !cfg.auto_resume_on_quota_reset {
        return;
    }

    let now = Utc::now();
    let attempts = {
        let mut guard = state.auto_resume_attempts.lock().await;
        match guard.get(&ev.conversation_id) {
            Some((prev, last_at)) if now.signed_duration_since(*last_at).num_minutes() < 60 => {
                *prev
            }
            _ => {
                guard.remove(&ev.conversation_id);
                0
            }
        }
    };
    if attempts >= MAX_AUTO_RESUME_ATTEMPTS {
        warn!(
            "skipping auto-resume for conversation {} after {} attempts",
            ev.conversation_id, attempts
        );
        return;
    }

    let min_retry_at = now + chrono::Duration::seconds(60 * (attempts as i64 + 1));
    let detected_reset = state
        .quota
        .earliest_reset_for(&cfg, &ev.adapter, ev.model.as_deref())
        .or(ev.reset_hint);
    let resume_at = Some(match detected_reset {
        Some(ts) if ts > min_retry_at => ts,
        _ => min_retry_at,
    });

    let store = state.store.clone();
    let ws_id = ev.workspace_id.clone();
    let ws_root = ev.workspace_root.clone();
    let conv_id = ev.conversation_id.clone();
    let adapter = ev.adapter.clone();
    let model = ev.model.clone();
    let prompt = ev.resume_prompt.clone();
    let mode = ev.mode;
    let _ = tokio::task::spawn_blocking(move || {
        store.upsert_pending_quota_resume(crate::store::NewPendingQuotaResume {
            workspace_id: &ws_id,
            workspace_root: &ws_root,
            conversation_id: &conv_id,
            adapter: &adapter,
            model: model.as_deref(),
            prompt: &prompt,
            mode,
            resume_at,
            attempts,
        })
    })
    .await;

    info!(
        "queued quota auto-resume for conversation {} ({}) at {:?}",
        ev.conversation_id, ev.adapter, resume_at
    );
    broadcast_auto_resume_state(state).await;
}

pub(crate) async fn try_process_quota_auto_resume(state: &DaemonState) -> usize {
    let cfg = state.get_config().await;
    if !cfg.auto_resume_on_quota_reset {
        return 0;
    }
    let store = state.store.clone();
    let Ok(rows) = tokio::task::spawn_blocking(move || store.list_pending_quota_resumes()).await
    else {
        return 0;
    };
    let Ok(rows) = rows else {
        return 0;
    };
    if rows.is_empty() {
        return 0;
    }

    let now = Utc::now();
    if rows
        .iter()
        .any(|r| r.adapter == "agy" && r.resume_at.is_none_or(|t| t <= now))
    {
        state.quota.trigger_agy_refresh_if_stale(cfg.clone());
    }

    let mut resumed_count = 0usize;
    let mut state_changed = false;
    for row in rows {
        let exhausted = state
            .quota
            .quota_exhausted_until(&cfg, &row.adapter, row.model.as_deref());
        if let Some(Some(live_reset)) = exhausted {
            if live_reset > now {
                if row.resume_at != Some(live_reset) {
                    let store = state.store.clone();
                    let row_clone = row.clone();
                    let _ = tokio::task::spawn_blocking(move || {
                        store.upsert_pending_quota_resume(crate::store::NewPendingQuotaResume {
                            workspace_id: &row_clone.workspace_id,
                            workspace_root: &row_clone.workspace_root,
                            conversation_id: &row_clone.conversation_id,
                            adapter: &row_clone.adapter,
                            model: row_clone.model.as_deref(),
                            prompt: &row_clone.prompt,
                            mode: row_clone.mode,
                            resume_at: Some(live_reset),
                            attempts: row_clone.attempts,
                        })
                    })
                    .await;
                    state_changed = true;
                }
                continue;
            }
        }

        if let Some(target_at) = row.resume_at {
            if now < target_at {
                continue;
            }
        }

        let store_check = state.store.clone();
        let conv_check = row.conversation_id.clone();
        let active = tokio::task::spawn_blocking(move || {
            store_check
                .has_active_job_in_conversation(&conv_check)
                .unwrap_or(false)
        })
        .await
        .unwrap_or(false);
        if active {
            continue;
        }

        let store_del = state.store.clone();
        let id_del = row.id.clone();
        let _ = tokio::task::spawn_blocking(move || store_del.delete_pending_quota_resume(&id_del))
            .await;
        state_changed = true;

        {
            let mut guard = state.auto_resume_attempts.lock().await;
            guard.insert(row.conversation_id.clone(), (row.attempts + 1, now));
        }

        let ws_root = state
            .find_workspace(&row.workspace_id)
            .await
            .map(|w| w.root_path)
            .unwrap_or(row.workspace_root);
        let ide_ctx = state
            .ide_bridge
            .context_for_root(&ws_root.to_string_lossy())
            .await;

        match state.runner.spawn_prompt(
            row.workspace_id,
            ws_root,
            row.adapter.clone(),
            row.model,
            Some(row.conversation_id.clone()),
            row.prompt,
            row.mode,
            ide_ctx,
            Vec::new(),
            Vec::new(),
        ) {
            Ok((job_id, _)) => {
                info!(
                    "auto-resumed quota-paused conversation {} (job {})",
                    row.conversation_id, job_id
                );
                resumed_count += 1;
            }
            Err(e) => {
                warn!(
                    "failed to auto-resume conversation {}: {}",
                    row.conversation_id, e
                );
            }
        }
    }

    if state_changed {
        state.quota.broadcast_snapshot(&cfg);
        broadcast_auto_resume_state(state).await;
    }
    resumed_count
}

pub fn spawn_quota_auto_resume_loop(state: DaemonState) {
    tokio::spawn(async move {
        let mut paused_rx = state.runner.subscribe_quota_paused();
        let mut tick = tokio::time::interval(Duration::from_secs(30));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        tick.tick().await;

        loop {
            tokio::select! {
                res = paused_rx.recv() => match res {
                    Ok(ev) => {
                        handle_quota_paused_event(&state, ev).await;
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                },
                _ = tick.tick() => {
                    let _ = try_process_quota_auto_resume(&state).await;
                }
            }
        }
    });
}

async fn blocked_internal_ports(state: &DaemonState) -> Vec<u16> {
    let cfg = state.get_config().await;
    let mut blocked = vec![cfg.ide_bridge_port];
    if let Ok(addr) = cfg.bind_addr.parse::<std::net::SocketAddr>() {
        blocked.push(addr.port());
    } else if let Some((_, port_str)) = cfg.bind_addr.rsplit_once(':') {
        if let Ok(p) = port_str.parse::<u16>() {
            blocked.push(p);
        }
    }
    blocked
}

fn err_msg(request_id: Option<Uuid>, code: ErrorCode, message: impl Into<String>) -> HostMessage {
    HostMessage::Error {
        request_id,
        code,
        message: message.into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{
        load_or_init_host_config, save_workspaces, PendingPairing, RegisteredWorkspace,
        WorkspacesConfig,
    };
    use hippo_proto::{
        crypto::{finish_client_handshake, start_client_handshake},
        DeviceKeypair,
    };

    #[tokio::test]
    async fn e2ee_pairing_and_rpc_workspace_flow() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().to_path_buf())).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();

        let repo_dir = dir.path().join("repo");
        std::fs::create_dir_all(&repo_dir).unwrap();
        std::fs::write(repo_dir.join("main.rs"), "fn main() {}\n").unwrap();

        save_workspaces(
            &paths,
            &WorkspacesConfig {
                workspaces: vec![RegisteredWorkspace {
                    id: "ws1".into(),
                    name: "demo".into(),
                    root_path: repo_dir,
                }],
            },
        )
        .unwrap();

        let mut reg = load_devices(&paths).unwrap();
        reg.pending_pairing_secret = Some(PendingPairing {
            secret: "pair-ok".into(),
            expires_at_unix: Utc::now().timestamp() + 300,
            failed_attempts: 0,
        });
        save_devices(&paths, &reg).unwrap();

        let store = Store::open(&paths.db_file()).unwrap();
        let quota = QuotaManager::new(store.clone());
        let runner = JobRunner::new(store.clone(), quota.clone(), &cfg);
        let state = DaemonState::new(
            paths,
            cfg.clone(),
            store,
            quota,
            runner,
            IdeBridgeState::new("tok".into()),
        );

        let client_id = Uuid::new_v4();
        let client_keys = DeviceKeypair::generate();
        let host_pk = cfg.keypair().unwrap().verifying_key();

        // Wrong pairing proof must be rejected without pairing.
        let (bad_init, _) = start_client_handshake(
            cfg.host_id,
            host_pk,
            client_id,
            "Pixel 9".into(),
            &client_keys,
            Some("wrong-secret".into()),
        );
        assert!(verify_and_accept_handshake(&state, &bad_init)
            .await
            .is_err());

        let (init, pending) = start_client_handshake(
            cfg.host_id,
            host_pk,
            client_id,
            "Pixel 9".into(),
            &client_keys,
            Some("pair-ok".into()),
        );

        let (ack, mut host_cipher) = verify_and_accept_handshake(&state, &init).await.unwrap();
        let mut client_cipher = finish_client_handshake(pending, &ack).unwrap();

        // Replaying the exact same HandshakeInit nonce must be rejected.
        assert!(verify_and_accept_handshake(&state, &init).await.is_err());

        let req_bytes = serde_json::to_vec(&ClientMessage::ReadFile {
            workspace_id: "ws1".into(),
            path: "main.rs".into(),
            max_bytes: None,
        })
        .unwrap();
        let frame = client_cipher.encrypt(&req_bytes).unwrap();
        let pt = host_cipher.decrypt(&frame).unwrap();
        let req: ClientMessage = serde_json::from_slice(&pt).unwrap();
        let resps = handle_rpc(&state, req).await;
        assert_eq!(resps.len(), 1);

        let resp_frame = host_cipher
            .encrypt(&serde_json::to_vec(&resps[0]).unwrap())
            .unwrap();
        let resp: HostMessage =
            serde_json::from_slice(&client_cipher.decrypt(&resp_frame).unwrap()).unwrap();
        assert!(matches!(
            resp,
            HostMessage::FileContent { content, .. } if content.contains("fn main()")
        ));

        let cid = state
            .store
            .create_conversation("ws1", "agy", "Explain main.rs")
            .unwrap();
        let jid = Uuid::new_v4();
        state
            .store
            .create_job(jid, "ws1", "agy", &cid, "Explain main.rs")
            .unwrap();
        state
            .store
            .append_event(
                jid,
                &hippo_proto::JobEvent::OutputChunk {
                    text: "Empty main entrypoint.".into(),
                    is_stderr: false,
                },
            )
            .unwrap();

        let list_resp = handle_rpc(
            &state,
            ClientMessage::ListConversations {
                workspace_id: "ws1".into(),
            },
        )
        .await;
        assert!(matches!(
            &list_resp[0],
            HostMessage::ConversationsList { conversations, .. } if conversations.len() == 1 && conversations[0].id == cid
        ));

        let load_resp = handle_rpc(
            &state,
            ClientMessage::LoadConversation {
                conversation_id: cid.clone(),
            },
        )
        .await;
        assert!(matches!(
            &load_resp[0],
            HostMessage::ConversationLoaded { conversation_id, turns, .. }
                if conversation_id == &cid && turns.len() == 1 && turns[0].output == "Empty main entrypoint."
        ));

        // Same client_id with a rotated keypair cannot reconnect without a pairing proof,
        // but succeeds once a fresh pairing secret is active.
        let rotated_keys = DeviceKeypair::generate();
        let (no_proof_rot, _) = start_client_handshake(
            cfg.host_id,
            host_pk,
            client_id,
            "Pixel 9".into(),
            &rotated_keys,
            None,
        );
        assert!(verify_and_accept_handshake(&state, &no_proof_rot)
            .await
            .is_err());

        {
            let mut reg = load_devices(&state.paths).unwrap();
            reg.pending_pairing_secret = Some(PendingPairing {
                secret: "rotate-ok".into(),
                expires_at_unix: Utc::now().timestamp() + 120,
                failed_attempts: 0,
            });
            save_devices(&state.paths, &reg).unwrap();
        }
        let (rot_init, rot_pending) = start_client_handshake(
            cfg.host_id,
            host_pk,
            client_id,
            "Pixel 9".into(),
            &rotated_keys,
            Some("rotate-ok".into()),
        );
        let (rot_ack, _) = verify_and_accept_handshake(&state, &rot_init)
            .await
            .unwrap();
        assert!(finish_client_handshake(rot_pending, &rot_ack).is_ok());
    }

    #[tokio::test]
    async fn quota_auto_resume_persists_setting_and_continues_on_restore() {
        let dir = tempfile::tempdir().unwrap();
        let paths = HippoPaths::resolve(Some(dir.path().to_path_buf())).unwrap();
        let (cfg, _) = load_or_init_host_config(&paths).unwrap();
        let repo_dir = dir.path().join("repo");
        std::fs::create_dir_all(&repo_dir).unwrap();

        save_workspaces(
            &paths,
            &WorkspacesConfig {
                workspaces: vec![RegisteredWorkspace {
                    id: "ws1".into(),
                    name: "demo".into(),
                    root_path: repo_dir.clone(),
                }],
            },
        )
        .unwrap();

        let store = Store::open(&paths.db_file()).unwrap();
        let quota = QuotaManager::with_home(store.clone(), dir.path().join("empty_home"));
        let runner = JobRunner::new(store.clone(), quota.clone(), &cfg);
        let state = DaemonState::new(
            paths,
            cfg.clone(),
            store.clone(),
            quota.clone(),
            runner,
            IdeBridgeState::new("tok".into()),
        );

        // Toggle auto-resume ON via RPC and confirm persistence in config.toml.
        let resps = handle_rpc(
            &state,
            ClientMessage::SetAutoResumeOnQuotaReset { enabled: true },
        )
        .await;
        assert!(matches!(
            &resps[0],
            HostMessage::AutoResumeState { enabled: true, pending } if pending.is_empty()
        ));
        assert!(state.get_config().await.auto_resume_on_quota_reset);

        let conv_id = store
            .create_conversation("ws1", "agy", "Fix tests")
            .unwrap();
        // Record a quota-paused event while observed limit is active in the future.
        quota.observe_rate_limit(
            "agy",
            Some(Utc::now() + chrono::Duration::hours(1)),
            "429 quota exhausted".into(),
        );
        handle_quota_paused_event(
            &state,
            crate::runner::QuotaPausedEvent {
                workspace_id: "ws1".into(),
                workspace_root: repo_dir.clone(),
                conversation_id: conv_id.clone(),
                adapter: "agy".into(),
                model: None,
                mode: hippo_proto::ApprovalMode::AutoSafe,
                resume_prompt: "Continue".into(),
                reset_hint: None,
            },
        )
        .await;

        let pending = store.list_pending_quota_resumes().unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].prompt, "Continue");

        // While quota is still exhausted, auto-resume must not dispatch.
        assert_eq!(try_process_quota_auto_resume(&state).await, 0);
        assert_eq!(store.list_pending_quota_resumes().unwrap().len(), 1);

        // Simulate quota window expired & restored.
        quota.observe_rate_limit(
            "agy",
            Some(Utc::now() - chrono::Duration::seconds(5)),
            "restored".into(),
        );
        store
            .upsert_pending_quota_resume(crate::store::NewPendingQuotaResume {
                workspace_id: "ws1",
                workspace_root: &repo_dir,
                conversation_id: &conv_id,
                adapter: "agy",
                model: None,
                prompt: "Continue",
                mode: hippo_proto::ApprovalMode::AutoSafe,
                resume_at: Some(Utc::now() - chrono::Duration::seconds(1)),
                attempts: 0,
            })
            .unwrap();

        let resumed = try_process_quota_auto_resume(&state).await;
        assert_eq!(resumed, 1);
        assert!(store.list_pending_quota_resumes().unwrap().is_empty());
    }
}
