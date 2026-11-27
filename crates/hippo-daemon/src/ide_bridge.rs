use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    response::IntoResponse,
    routing::get,
    Router,
};
use futures_util::{SinkExt, StreamExt};
use hippo_proto::{IdeBridgeMessage, IdeContext};
use std::{collections::HashMap, net::SocketAddr, sync::Arc};
use tokio::sync::{mpsc, RwLock};
use tracing::{info, warn};

#[derive(Clone)]
pub struct IdeBridgeState {
    local_token: String,
    contexts: Arc<RwLock<HashMap<String, IdeContext>>>,
    connections: Arc<RwLock<Vec<mpsc::Sender<String>>>>,
}

impl IdeBridgeState {
    pub fn new(local_token: String) -> Self {
        Self {
            local_token,
            contexts: Arc::new(RwLock::new(HashMap::new())),
            connections: Arc::new(RwLock::new(Vec::new())),
        }
    }

    pub async fn context_for_root(&self, root: &str) -> Option<IdeContext> {
        let norm = normalize_path(root);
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
            for tx in conns.iter() {
                let _ = tx.try_send(json.clone());
            }
        }
    }
}

pub async fn serve_ide_bridge(port: u16, state: IdeBridgeState) -> anyhow::Result<()> {
    let addr: SocketAddr = format!("127.0.0.1:{port}").parse()?;
    let app = Router::new()
        .route("/ide", get(ws_handler))
        .with_state(state);
    info!("IDE bridge listening on {}", addr);
    let listener = tokio::net::TcpListener::bind(addr).await?;
    axum::serve(listener, app).await?;
    Ok(())
}

async fn ws_handler(ws: WebSocketUpgrade, State(state): State<IdeBridgeState>) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_ide_socket(socket, state))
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

    let mut authed = false;
    let mut owned_roots: Vec<String> = Vec::new();

    while let Some(Ok(msg)) = ws_rx.next().await {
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
                if local_token == state.local_token {
                    authed = true;
                    state.connections.write().await.push(tx.clone());
                    info!("IDE extension connected");
                } else {
                    warn!("IDE extension failed local_token auth");
                    break;
                }
            }
            IdeBridgeMessage::ContextUpdate { context } if authed => {
                let key = normalize_path(&context.workspace_root);
                if !owned_roots.contains(&key) {
                    owned_roots.push(key.clone());
                }
                state.contexts.write().await.insert(key, context);
            }
            _ => {}
        }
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
