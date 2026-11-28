use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    routing::get,
    Router,
};
use futures_util::{SinkExt, StreamExt};
use hippo_proto::{crypto::constant_time_eq_str, IdeBridgeMessage, IdeContext};
use std::{
    collections::HashMap,
    net::SocketAddr,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::sync::{mpsc, RwLock};
use tracing::{info, warn};

#[derive(Clone)]
pub struct IdeBridgeState {
    local_token: String,
    contexts: Arc<RwLock<HashMap<String, IdeContext>>>,
    connections: Arc<RwLock<HashMap<u64, mpsc::Sender<String>>>>,
    norm_cache: Arc<RwLock<HashMap<String, String>>>,
    conn_seq: Arc<AtomicU64>,
}

impl IdeBridgeState {
    pub fn new(local_token: String) -> Self {
        Self {
            local_token,
            contexts: Arc::new(RwLock::new(HashMap::new())),
            connections: Arc::new(RwLock::new(HashMap::new())),
            norm_cache: Arc::new(RwLock::new(HashMap::new())),
            conn_seq: Arc::new(AtomicU64::new(1)),
        }
    }

    async fn normalize_cached(&self, root: &str) -> String {
        if let Some(cached) = self.norm_cache.read().await.get(root).cloned() {
            return cached;
        }
        let norm = normalize_path(root);
        let mut cache = self.norm_cache.write().await;
        if cache.len() > 256 {
            cache.clear();
        }
        cache.insert(root.to_string(), norm.clone());
        norm
    }

    pub async fn context_for_root(&self, root: &str) -> Option<IdeContext> {
        let norm = self.normalize_cached(root).await;
        let map = self.contexts.read().await;
        map.get(&norm).cloned()
    }

    pub async fn all_contexts(&self) -> Vec<IdeContext> {
        self.contexts.read().await.values().cloned().collect()
    }

    pub async fn is_file_dirty(&self, root: &str, rel_path: &str) -> bool {
        if let Some(ctx) = self.context_for_root(root).await {
            let norm_rel = rel_path.replace('\\', "/");
            return ctx
                .dirty_files
                .iter()
                .any(|p| p.replace('\\', "/") == norm_rel);
        }
        false
    }

    pub async fn notify_file_updated(&self, workspace_root: &str, rel_path: &str) {
        let msg = IdeBridgeMessage::FileUpdatedByMobile {
            workspace_root: workspace_root.to_string(),
            path: rel_path.to_string(),
        };
        if let Ok(json) = serde_json::to_string(&msg) {
            let conns = self.connections.read().await;
            for tx in conns.values() {
                let _ = tx.try_send(json.clone());
            }
        }
    }
}

#[allow(dead_code)]
pub async fn serve_ide_bridge(port: u16, state: IdeBridgeState) -> anyhow::Result<()> {
    let addr: SocketAddr = format!("127.0.0.1:{port}").parse()?;
    let listener = tokio::net::TcpListener::bind(addr).await?;
    serve_ide_bridge_on_listener(listener, state).await
}

pub async fn serve_ide_bridge_on_listener(
    listener: tokio::net::TcpListener,
    state: IdeBridgeState,
) -> anyhow::Result<()> {
    let local_addr = listener.local_addr()?;
    let app = Router::new()
        .route("/ide", get(ws_handler))
        .with_state(state);
    info!("IDE bridge listening on {}", local_addr);
    axum::serve(listener, app).await?;
    Ok(())
}

async fn ws_handler(
    ws: WebSocketUpgrade,
    headers: HeaderMap,
    State(state): State<IdeBridgeState>,
) -> impl IntoResponse {
    if let Some(origin) = headers.get("origin").and_then(|v| v.to_str().ok()) {
        let lower = origin.trim().to_ascii_lowercase();
        // Block web page Cross-Site WebSocket Hijacking; native/Node extension clients omit Origin.
        if lower.starts_with("http://") || lower.starts_with("https://") {
            warn!("rejected browser Origin on IDE bridge: {}", origin);
            return (StatusCode::FORBIDDEN, "forbidden origin").into_response();
        }
    }
    ws.max_message_size(512 * 1024)
        .on_upgrade(move |socket| handle_ide_socket(socket, state))
        .into_response()
}

async fn handle_ide_socket(socket: WebSocket, state: IdeBridgeState) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (tx, mut rx) = mpsc::channel::<String>(64);

    let writer = tokio::spawn(async move {
        while let Some(txt) = rx.recv().await {
            if ws_tx.send(Message::Text(txt)).await.is_err() {
                break;
            }
        }
    });

    let conn_id = state.conn_seq.fetch_add(1, Ordering::Relaxed);
    let mut authed = false;
    let mut owned_roots: Vec<String> = Vec::new();
    let auth_deadline = tokio::time::Instant::now() + Duration::from_secs(3);

    loop {
        let next_msg = if authed {
            ws_rx.next().await
        } else {
            match tokio::time::timeout_at(auth_deadline, ws_rx.next()).await {
                Ok(m) => m,
                Err(_) => {
                    warn!("IDE bridge auth timeout (conn={})", conn_id);
                    break;
                }
            }
        };

        let Some(Ok(msg)) = next_msg else { break };
        let Message::Text(raw) = msg else { continue };
        let parsed: IdeBridgeMessage = match serde_json::from_str(&raw) {
            Ok(m) => m,
            Err(e) => {
                warn!("invalid IDE bridge message: {}", e);
                continue;
            }
        };
        match parsed {
            IdeBridgeMessage::Auth { local_token } => {
                if authed {
                    continue;
                }
                if constant_time_eq_str(&local_token, &state.local_token) {
                    authed = true;
                    state.connections.write().await.insert(conn_id, tx.clone());
                    info!("IDE extension connected (conn={})", conn_id);
                } else {
                    warn!("IDE extension failed local_token auth");
                    break;
                }
            }
            IdeBridgeMessage::ContextUpdate { context } if authed => {
                let key = state.normalize_cached(&context.workspace_root).await;
                if !owned_roots.contains(&key) {
                    owned_roots.push(key.clone());
                }
                state.contexts.write().await.insert(key, context);
            }
            _ => {
                if !authed {
                    warn!("unauthenticated IDE bridge message");
                    break;
                }
            }
        }
    }

    if authed {
        state.connections.write().await.remove(&conn_id);
    }
    if !owned_roots.is_empty() {
        let mut map = state.contexts.write().await;
        for r in owned_roots {
            map.remove(&r);
        }
    }
    writer.abort();
}

fn normalize_path(p: &str) -> String {
    std::fs::canonicalize(p)
        .map(|pb| pb.to_string_lossy().into_owned())
        .unwrap_or_else(|_| p.trim_end_matches(['/', '\\']).to_string())
}
