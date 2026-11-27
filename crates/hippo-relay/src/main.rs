use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    response::IntoResponse,
    routing::get,
    Router,
};
use clap::Parser;
use futures_util::{SinkExt, StreamExt};
use hippo_proto::RelayEnvelope;
use std::{collections::HashMap, net::SocketAddr, sync::Arc};
use tokio::sync::{mpsc, RwLock};
use tracing::{info, warn};
use uuid::Uuid;

#[derive(Parser, Debug)]
#[command(name = "hippo-relay", about = "Stateless E2EE WebSocket relay for Hippo")]
struct Args {
    #[arg(long, env = "HIPPO_RELAY_BIND", default_value = "0.0.0.0:8443")]
    bind: SocketAddr,
}

#[derive(Default)]
struct RelayState {
    hosts: RwLock<HashMap<Uuid, mpsc::Sender<String>>>,
    clients: RwLock<HashMap<(Uuid, Uuid), mpsc::Sender<String>>>,
}

#[derive(Clone, Copy)]
enum ConnRole {
    Unknown,
    Host(Uuid),
    Client(Uuid, Uuid),
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "hippo_relay=info".into()),
        )
        .init();

    let args = Args::parse();
    let state = Arc::new(RelayState::default());

    let app = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/ws", get(ws_handler))
        .with_state(state);

    info!("hippo-relay listening on {}", args.bind);
    let listener = tokio::net::TcpListener::bind(args.bind).await?;
    axum::serve(listener, app).await?;
    Ok(())
}

async fn ws_handler(
    ws: WebSocketUpgrade,
    State(state): State<Arc<RelayState>>,
) -> impl IntoResponse {
    ws.max_message_size(4 * 1024 * 1024)
        .on_upgrade(move |socket| handle_socket(socket, state))
}

async fn handle_socket(socket: WebSocket, state: Arc<RelayState>) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (tx, mut rx) = mpsc::channel::<String>(256);

    let writer = tokio::spawn(async move {
        while let Some(payload) = rx.recv().await {
            if ws_tx.send(Message::Text(payload)).await.is_err() {
                break;
            }
        }
    });

    let mut role = ConnRole::Unknown;

    while let Some(Ok(msg)) = ws_rx.next().await {
        let text = match msg {
            Message::Text(t) => t,
            Message::Close(_) => break,
            _ => continue,
        };

        let env: RelayEnvelope = match serde_json::from_str(&text) {
            Ok(e) => e,
            Err(err) => {
                warn!("invalid relay envelope: {}", err);
                continue;
            }
        };

        match env {
            RelayEnvelope::RegisterHost { host_id } => {
                role = ConnRole::Host(host_id);
                state.hosts.write().await.insert(host_id, tx.clone());
                info!("registered host {}", host_id);
            }
            RelayEnvelope::Route {
                host_id,
                client_id,
                kind,
                payload_json,
            } => {
                let outbound = match serde_json::to_string(&RelayEnvelope::Route {
                    host_id,
                    client_id,
                    kind,
                    payload_json,
                }) {
                    Ok(s) => s,
                    Err(_) => continue,
                };

                match role {
                    ConnRole::Host(registered_host) if registered_host == host_id => {
                        let target = state
                            .clients
                            .read()
                            .await
                            .get(&(host_id, client_id))
                            .cloned();
                        if let Some(client_tx) = target {
                            let _ = client_tx.try_send(outbound);
                        }
                    }
                    _ => {
                        role = ConnRole::Client(host_id, client_id);
                        state
                            .clients
                            .write()
                            .await
                            .insert((host_id, client_id), tx.clone());

                        let target = state.hosts.read().await.get(&host_id).cloned();
                        if let Some(host_tx) = target {
                            if host_tx.try_send(outbound).is_err() {
                                send_offline(&tx, host_id, Some(client_id));
                            }
                        } else {
                            send_offline(&tx, host_id, Some(client_id));
                        }
                    }
                }
            }
            RelayEnvelope::PeerOffline { .. } => {}
        }
    }

    match role {
        ConnRole::Host(host_id) => {
            state.hosts.write().await.remove(&host_id);
            info!("host {} disconnected", host_id);
        }
        ConnRole::Client(host_id, client_id) => {
            state.clients.write().await.remove(&(host_id, client_id));
        }
        ConnRole::Unknown => {}
    }

    writer.abort();
}

fn send_offline(tx: &mpsc::Sender<String>, host_id: Uuid, client_id: Option<Uuid>) {
    if let Ok(msg) = serde_json::to_string(&RelayEnvelope::PeerOffline { host_id, client_id }) {
        let _ = tx.try_send(msg);
    }
}
