use crate::{
    config::{
        load_devices, load_or_init_host_config, load_workspaces, save_devices, save_host_config,
        HippoPaths, HostConfig, PairedDevice, QuotaBudgetConfig, RegisteredWorkspace,
    },
    ide_bridge::IdeBridgeState,
    quota::QuotaManager,
    runner::JobRunner,
    store::Store,
    workspace::{git_diff, list_tree, read_file_checked, write_file_optimistic},
};
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    response::IntoResponse,
    routing::get,
    Router,
};
use chrono::Utc;
use futures_util::{SinkExt, StreamExt};
use hippo_proto::{
    crypto::{accept_client_handshake, EncryptedFrame, HandshakeInit, SessionCipher},
    ClientMessage, ErrorCode, HostMessage, RelayEnvelope, RelayKind, WorkspaceInfo,
};
use std::{collections::HashMap, net::SocketAddr, sync::Arc, time::Duration};
use tokio::sync::{mpsc, Mutex};
use tokio_tungstenite::{connect_async, tungstenite::Message as TMsg};
use tracing::{error, info, warn};
use uuid::Uuid;

#[derive(Clone)]
pub struct DaemonState {
    pub paths: HippoPaths,
    pub config: HostConfig,
    pub store: Store,
    pub quota: QuotaManager,
    pub runner: JobRunner,
    pub ide_bridge: IdeBridgeState,
    pub devices_lock: Arc<Mutex<()>>,
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum DirectPacket {
    HandshakeInit(HandshakeInit),
    HandshakeAck(hippo_proto::HandshakeAck),
    Frame(EncryptedFrame),
    Rejected { reason: String },
}

pub async fn serve_direct_ws(state: DaemonState) -> anyhow::Result<()> {
    let addr: SocketAddr = state.config.bind_addr.parse()?;
    let app = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/ws", get(direct_ws_handler))
        .with_state(state);

    info!("direct E2EE WebSocket listening on {}", addr);
    let listener = tokio::net::TcpListener::bind(addr).await?;
    axum::serve(listener, app).await?;
    Ok(())
}

async fn direct_ws_handler(
    ws: WebSocketUpgrade,
    State(state): State<DaemonState>,
) -> impl IntoResponse {
    ws.max_message_size(4 * 1024 * 1024)
        .on_upgrade(move |socket| handle_direct_socket(socket, state))
}

async fn handle_direct_socket(socket: WebSocket, state: DaemonState) {
    info!("direct WebSocket client connected");
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (out_tx, mut out_rx) = mpsc::channel::<String>(256);

    let writer = tokio::spawn(async move {
        while let Some(txt) = out_rx.recv().await {
            if ws_tx.send(Message::Text(txt)).await.is_err() {
                break;
            }
        }
    });

    let mut authenticated = false;
    let mut events_rx = state.runner.subscribe();
    let mut quota_rx = state.quota.subscribe();
    let cipher_shared: Arc<Mutex<Option<SessionCipher>>> = Arc::new(Mutex::new(None));

    // Forward live JobEventEnvelopes and QuotaSnapshots to authenticated direct clients.
    let fwd_tx = out_tx.clone();
    let fwd_cipher = cipher_shared.clone();
    let forwarder = tokio::spawn(async move {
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
            };
            let mut guard = fwd_cipher.lock().await;
            if let Some(c) = guard.as_mut() {
                if let Ok(pt) = serde_json::to_vec(&host_msg) {
                    if let Ok(frame) = c.encrypt(&pt) {
                        if let Ok(raw) = serde_json::to_string(&DirectPacket::Frame(frame)) {
                            let _ = fwd_tx.try_send(raw);
                        }
                    }
                }
            }
        }
    });

    while let Some(Ok(msg)) = ws_rx.next().await {
        let Message::Text(raw) = msg else { continue };
        let pkt: DirectPacket = match serde_json::from_str(&raw) {
            Ok(p) => p,
            Err(_) => continue,
        };

        match pkt {
            DirectPacket::HandshakeInit(init) => {
                match verify_and_accept_handshake(&state, &init).await {
                    Ok((ack, session_cipher)) => {
                        *cipher_shared.lock().await = Some(session_cipher);
                        authenticated = true;
                        if let Ok(s) = serde_json::to_string(&DirectPacket::HandshakeAck(ack)) {
                            let _ = out_tx.send(s).await;
                        }
                    }
                    Err(reason) => {
                        warn!("rejected handshake from {}: {}", init.client_id, reason);
                        if let Ok(s) = serde_json::to_string(&DirectPacket::Rejected { reason }) {
                            let _ = out_tx.send(s).await;
                        }
                        break;
                    }
                }
            }
            DirectPacket::Frame(frame) if authenticated => {
                let pt = {
                    let mut guard = cipher_shared.lock().await;
                    match guard.as_mut().map(|c| c.decrypt(&frame)) {
                        Some(Ok(pt)) => pt,
                        _ => break,
                    }
                };
                let Ok(req) = serde_json::from_slice::<ClientMessage>(&pt) else {
                    continue;
                };
                let responses = handle_rpc(&state, req).await;
                let mut guard = cipher_shared.lock().await;
                if let Some(c) = guard.as_mut() {
                    for resp in responses {
                        if let Ok(bytes) = serde_json::to_vec(&resp) {
                            if let Ok(ef) = c.encrypt(&bytes) {
                                if let Ok(txt) = serde_json::to_string(&DirectPacket::Frame(ef)) {
                                    let _ = out_tx.send(txt).await;
                                }
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }

    forwarder.abort();
    writer.abort();
}

pub async fn run_relay_loop(relay_url: String, state: DaemonState) {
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
    let (out_tx, mut out_rx) = mpsc::channel::<String>(256);

    let reg = serde_json::to_string(&RelayEnvelope::RegisterHost {
        host_id: state.config.host_id,
    })?;
    ws_tx.send(TMsg::Text(reg.into())).await?;

    let writer = tokio::spawn(async move {
        while let Some(txt) = out_rx.recv().await {
            if ws_tx.send(TMsg::Text(txt.into())).await.is_err() {
                break;
            }
        }
    });

    let sessions: Arc<Mutex<HashMap<Uuid, SessionCipher>>> = Arc::new(Mutex::new(HashMap::new()));
    let mut events_rx = state.runner.subscribe();
    let mut quota_rx = state.quota.subscribe();
    let fwd_tx = out_tx.clone();
    let fwd_sessions = sessions.clone();
    let host_id = state.config.host_id;

    let forwarder = tokio::spawn(async move {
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
            };
            let Ok(pt) = serde_json::to_vec(&host_msg) else {
                continue;
            };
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
                            let _ = fwd_tx.try_send(route);
                        }
                    }
                }
            }
        }
    });

    while let Some(msg) = ws_rx.next().await {
        let TMsg::Text(raw) = msg? else { continue };
        let Ok(RelayEnvelope::Route {
            host_id: msg_host,
            client_id,
            kind,
            payload_json,
        }) = serde_json::from_str::<RelayEnvelope>(&raw)
        else {
            continue;
        };
        if msg_host != state.config.host_id {
            continue;
        }

        match kind {
            RelayKind::HandshakeInit => {
                let Ok(init) = serde_json::from_str::<HandshakeInit>(&payload_json) else {
                    continue;
                };
                match verify_and_accept_handshake(state, &init).await {
                    Ok((ack, cipher)) => {
                        sessions.lock().await.insert(client_id, cipher);
                        let route = serde_json::to_string(&RelayEnvelope::Route {
                            host_id,
                            client_id,
                            kind: RelayKind::HandshakeAck,
                            payload_json: serde_json::to_string(&ack)?,
                        })?;
                        let _ = out_tx.send(route).await;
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
                            error!("relay decrypt error: {}", e);
                            map.remove(&client_id);
                            continue;
                        }
                    }
                };
                let Ok(req) = serde_json::from_slice::<ClientMessage>(&pt) else {
                    continue;
                };
                let responses = handle_rpc(state, req).await;
                let mut map = sessions.lock().await;
                if let Some(cipher) = map.get_mut(&client_id) {
                    for resp in responses {
                        if let Ok(bytes) = serde_json::to_vec(&resp) {
                            if let Ok(ef) = cipher.encrypt(&bytes) {
                                if let Ok(route) = serde_json::to_string(&RelayEnvelope::Route {
                                    host_id,
                                    client_id,
                                    kind: RelayKind::EncryptedFrame,
                                    payload_json: serde_json::to_string(&ef)?,
                                }) {
                                    let _ = out_tx.send(route).await;
                                }
                            }
                        }
                    }
                }
            }
            RelayKind::HandshakeAck => {}
        }
    }

    forwarder.abort();
    writer.abort();
    Ok(())
}

async fn verify_and_accept_handshake(
    state: &DaemonState,
    init: &HandshakeInit,
) -> std::result::Result<(hippo_proto::HandshakeAck, SessionCipher), String> {
    let _guard = state.devices_lock.lock().await;
    let mut reg = load_devices(&state.paths).map_err(|e| e.to_string())?;
    let host_keys = state.config.keypair().map_err(|e| e.to_string())?;

    if let Some(existing) = reg.devices.get(&init.client_id) {
        if existing.revoked {
            return Err("device is revoked".into());
        }
        if existing.ed25519_public_b64 != init.client_ed25519_pk {
            return Err("device public key mismatch".into());
        }
    } else {
        let Some(pending) = reg.pending_pairing_secret.as_ref() else {
            return Err("unknown device and no active pairing session".into());
        };
        if pending.expires_at_unix < Utc::now().timestamp() {
            return Err("pairing code expired".into());
        }
        if init.pairing_secret.as_deref() != Some(pending.secret.as_str()) {
            return Err("invalid pairing secret".into());
        }
        let (ack, cipher) = accept_client_handshake(init, state.config.host_id, &host_keys)
            .map_err(|e| e.to_string())?;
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
        info!("paired new device '{}' ({})", init.client_name, init.client_id);
        return Ok((ack, cipher));
    }

    accept_client_handshake(init, state.config.host_id, &host_keys).map_err(|e| e.to_string())
}

async fn handle_rpc(state: &DaemonState, msg: ClientMessage) -> Vec<HostMessage> {
    match msg {
        ClientMessage::Ping => vec![HostMessage::Pong {
            server_time: Utc::now(),
        }],
        ClientMessage::ListWorkspaces => {
            let cfg = load_workspaces(&state.paths).unwrap_or_default();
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
            vec![HostMessage::WorkspacesList { workspaces: out }]
        }
        ClientMessage::ListAdapters => {
            let ide_ctxs = state.ide_bridge.all_contexts().await;
            vec![HostMessage::AdaptersList {
                adapters: state.runner.available_adapters(&ide_ctxs),
            }]
        }
        ClientMessage::GetTree { workspace_id, path } => {
            let Some(ws) = find_workspace(&state.paths, &workspace_id) else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            match list_tree(&ws.root_path, &path) {
                Ok(entries) => vec![HostMessage::TreeListing {
                    workspace_id,
                    path,
                    entries,
                }],
                Err(e) => vec![err_msg(None, e.code, e.message)],
            }
        }
        ClientMessage::ReadFile { workspace_id, path } => {
            let Some(ws) = find_workspace(&state.paths, &workspace_id) else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            let root_str = ws.root_path.to_string_lossy().into_owned();
            let dirty = state.ide_bridge.is_file_dirty(&root_str, &path).await;
            match read_file_checked(&ws.root_path, &path) {
                Ok((content, sha256, truncated)) => vec![HostMessage::FileContent {
                    workspace_id,
                    path,
                    content,
                    sha256,
                    dirty_in_ide: dirty,
                    truncated,
                }],
                Err(e) => vec![err_msg(None, e.code, e.message)],
            }
        }
        ClientMessage::WriteFile {
            workspace_id,
            path,
            content,
            base_sha256,
            force_dirty,
        } => {
            let Some(ws) = find_workspace(&state.paths, &workspace_id) else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            let root_str = ws.root_path.to_string_lossy().into_owned();
            let dirty = state.ide_bridge.is_file_dirty(&root_str, &path).await;
            match write_file_optimistic(
                &ws.root_path,
                &path,
                &content,
                &base_sha256,
                dirty,
                force_dirty,
            ) {
                Ok(new_sha256) => {
                    state.ide_bridge.notify_file_updated(&root_str, &path).await;
                    vec![HostMessage::FileWriteResult {
                        workspace_id,
                        path,
                        new_sha256,
                    }]
                }
                Err(e) => vec![err_msg(None, e.code, e.message)],
            }
        }
        ClientMessage::GetDiff { workspace_id } => {
            let Some(ws) = find_workspace(&state.paths, &workspace_id) else {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            };
            match git_diff(&ws.root_path) {
                Ok(diff) => vec![HostMessage::DiffResult { workspace_id, diff }],
                Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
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
        } => {
            let Some(ws) = find_workspace(&state.paths, &workspace_id) else {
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
            match state.runner.spawn_prompt(
                workspace_id,
                ws.root_path,
                adapter,
                model,
                conversation_id,
                prompt,
                mode,
                ide_ctx,
            ) {
                Ok((job_id, conv_id)) => vec![HostMessage::JobAccepted {
                    request_id,
                    job_id,
                    conversation_id: Some(conv_id),
                }],
                Err(e) => vec![err_msg(Some(request_id), ErrorCode::Internal, e.to_string())],
            }
        }
        ClientMessage::ListConversations { workspace_id } => {
            if find_workspace(&state.paths, &workspace_id).is_none() {
                return vec![err_msg(None, ErrorCode::NotFound, "unknown workspace")];
            }
            match state.store.list_conversations(&workspace_id) {
                Ok(conversations) => vec![HostMessage::ConversationsList {
                    workspace_id,
                    conversations,
                }],
                Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
            }
        }
        ClientMessage::LoadConversation { conversation_id } => {
            match state.store.load_conversation(&conversation_id) {
                Ok(Some((workspace_id, adapter, turns))) => vec![HostMessage::ConversationLoaded {
                    conversation_id,
                    workspace_id,
                    adapter,
                    turns,
                }],
                Ok(None) => vec![err_msg(None, ErrorCode::NotFound, "unknown conversation")],
                Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
            }
        }
        ClientMessage::RenameConversation {
            conversation_id,
            title,
        } => match state.store.rename_conversation(&conversation_id, &title) {
            Ok(Some(workspace_id)) => match state.store.list_conversations(&workspace_id) {
                Ok(conversations) => vec![HostMessage::ConversationsList {
                    workspace_id,
                    conversations,
                }],
                Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
            },
            Ok(None) => vec![err_msg(None, ErrorCode::NotFound, "unknown conversation")],
            Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
        },
        ClientMessage::DeleteConversation { conversation_id } => {
            state.runner.drop_conversation_process(&conversation_id).await;
            match state.store.delete_conversation(&conversation_id) {
                Ok(Some(workspace_id)) => match state.store.list_conversations(&workspace_id) {
                    Ok(conversations) => vec![HostMessage::ConversationsList {
                        workspace_id,
                        conversations,
                    }],
                    Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
                },
                Ok(None) => vec![err_msg(None, ErrorCode::NotFound, "unknown conversation")],
                Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
            }
        }
        ClientMessage::ResumeJob {
            job_id,
            last_seen_seq,
        } => match state.store.events_since(job_id, last_seen_seq) {
            Ok(events) => events
                .into_iter()
                .map(HostMessage::JobEventEnvelope)
                .collect(),
            Err(e) => vec![err_msg(None, ErrorCode::Internal, e.to_string())],
        },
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
        ClientMessage::GetQuotas => {
            let cfg = load_or_init_host_config(&state.paths)
                .map(|(c, _)| c)
                .unwrap_or_else(|_| state.config.clone());
            state.quota.trigger_agy_refresh_if_stale(cfg.clone());
            let installed = state.runner.installed_map();
            vec![HostMessage::QuotasSnapshot {
                quotas: state.quota.snapshot(&cfg, &installed),
            }]
        }
        ClientMessage::SetQuotaBudget {
            provider,
            max_requests,
            window_hours,
        } => {
            let mut cfg = load_or_init_host_config(&state.paths)
                .map(|(c, _)| c)
                .unwrap_or_else(|_| state.config.clone());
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
            if let Err(e) = save_host_config(&state.paths, &cfg) {
                return vec![err_msg(None, ErrorCode::Internal, e.to_string())];
            }
            let installed = state.runner.installed_map();
            vec![HostMessage::QuotasSnapshot {
                quotas: state.quota.snapshot(&cfg, &installed),
            }]
        }
    }
}

fn find_workspace(paths: &HippoPaths, id: &str) -> Option<RegisteredWorkspace> {
    load_workspaces(paths)
        .ok()?
        .workspaces
        .into_iter()
        .find(|w| w.id == id)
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
    use crate::config::{load_or_init_host_config, save_workspaces, PendingPairing, RegisteredWorkspace, WorkspacesConfig};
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
        });
        save_devices(&paths, &reg).unwrap();

        let store = Store::open(&paths.db_file()).unwrap();
        let quota = QuotaManager::new(store.clone());
        let runner = JobRunner::new(store.clone(), quota.clone(), &cfg);
        let state = DaemonState {
            paths,
            config: cfg.clone(),
            store,
            quota,
            runner,
            ide_bridge: IdeBridgeState::new("tok".into()),
            devices_lock: Arc::new(Mutex::new(())),
        };

        let client_id = Uuid::new_v4();
        let client_keys = DeviceKeypair::generate();
        let host_pk = cfg.keypair().unwrap().verifying_key();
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

        let req_bytes = serde_json::to_vec(&ClientMessage::ReadFile {
            workspace_id: "ws1".into(),
            path: "main.rs".into(),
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
    }
}
