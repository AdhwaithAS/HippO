use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    http::StatusCode,
    response::IntoResponse,
    routing::get,
    Router,
};
use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use clap::Parser;
use futures_util::{SinkExt, StreamExt};
use hippo_proto::{
    crypto::{verify_relay_client_auth, verify_relay_host_auth},
    RelayEnvelope,
};
use rand::rngs::OsRng;
use rand::RngCore;
use serde::Deserialize;
use std::{
    collections::HashMap,
    net::SocketAddr,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};
use tokio::sync::{mpsc, RwLock, Semaphore};
use tracing::{info, warn};
use uuid::Uuid;

#[derive(Parser, Debug)]
#[command(
    name = "hippo-relay",
    about = "Stateless E2EE WebSocket relay for Hippo"
)]
struct Args {
    #[arg(long, env = "HIPPO_RELAY_BIND", default_value = "0.0.0.0:8443")]
    bind: SocketAddr,
    #[arg(long, env = "HIPPO_RELAY_MAX_CONNECTIONS", default_value_t = 1024)]
    max_connections: usize,
    #[arg(long, env = "HIPPO_RELAY_RATE_PER_SEC", default_value_t = 120)]
    rate_per_sec: u32,
}

#[derive(Clone)]
struct RegisteredPeer {
    conn_id: u64,
    pk_bytes: [u8; 32],
    tx: mpsc::Sender<String>,
}

struct RelayState {
    hosts: RwLock<HashMap<Uuid, RegisteredPeer>>,
    clients: RwLock<HashMap<(Uuid, Uuid), RegisteredPeer>>,
    conn_seq: AtomicU64,
    conn_sem: Arc<Semaphore>,
    rate_per_sec: u32,
}

impl RelayState {
    fn new(max_connections: usize, rate_per_sec: u32) -> Self {
        Self {
            hosts: RwLock::new(HashMap::new()),
            clients: RwLock::new(HashMap::new()),
            conn_seq: AtomicU64::new(1),
            conn_sem: Arc::new(Semaphore::new(max_connections.max(1))),
            rate_per_sec: rate_per_sec.max(1),
        }
    }
}

#[derive(Clone, Copy)]
enum ConnRole {
    Unauthenticated,
    Host {
        conn_id: u64,
        host_id: Uuid,
    },
    Client {
        conn_id: u64,
        host_id: Uuid,
        client_id: Uuid,
    },
}

/// Lightweight routing view used to forward `Route` frames without re-serializing `payload_json`.
#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum InboundHeader {
    RegisterHost {
        host_id: Uuid,
        host_ed25519_pk: String,
        signature_b64: String,
    },
    RegisterClient {
        host_id: Uuid,
        client_id: Uuid,
        client_ed25519_pk: String,
        signature_b64: String,
    },
    Route {
        host_id: Uuid,
        client_id: Uuid,
    },
    PeerOffline {},
}

struct TokenBucket {
    tokens: f64,
    capacity: f64,
    refill_per_sec: f64,
    last: Instant,
}

impl TokenBucket {
    fn new(rate_per_sec: u32) -> Self {
        let cap = (rate_per_sec as f64).max(10.0);
        Self {
            tokens: cap,
            capacity: cap,
            refill_per_sec: rate_per_sec as f64,
            last: Instant::now(),
        }
    }

    fn allow(&mut self) -> bool {
        let now = Instant::now();
        let elapsed = now.duration_since(self.last).as_secs_f64();
        self.last = now;
        self.tokens = (self.tokens + elapsed * self.refill_per_sec).min(self.capacity);
        if self.tokens >= 1.0 {
            self.tokens -= 1.0;
            true
        } else {
            false
        }
    }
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
    let state = Arc::new(RelayState::new(args.max_connections, args.rate_per_sec));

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
    let Ok(permit) = state.conn_sem.clone().try_acquire_owned() else {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            "relay connection limit reached",
        )
            .into_response();
    };
    ws.max_message_size(192 * 1024 * 1024)
        .on_upgrade(move |socket| async move {
            let _permit = permit;
            handle_socket(socket, state).await;
        })
        .into_response()
}

async fn handle_socket(socket: WebSocket, state: Arc<RelayState>) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (tx, mut rx) = mpsc::channel::<String>(256);

    let mut challenge_nonce = [0u8; 32];
    OsRng.fill_bytes(&mut challenge_nonce);
    let challenge = match serde_json::to_string(&RelayEnvelope::Challenge {
        nonce_b64: B64.encode(challenge_nonce),
    }) {
        Ok(c) => c,
        Err(_) => return,
    };
    if ws_tx.send(Message::Text(challenge)).await.is_err() {
        return;
    }

    let writer = tokio::spawn(async move {
        while let Some(payload) = rx.recv().await {
            if ws_tx.send(Message::Text(payload)).await.is_err() {
                break;
            }
        }
    });

    let conn_id = state.conn_seq.fetch_add(1, Ordering::Relaxed);
    let mut role = ConnRole::Unauthenticated;
    let mut bucket = TokenBucket::new(state.rate_per_sec);
    let auth_deadline = Instant::now() + Duration::from_secs(5);
    let idle_timeout = Duration::from_secs(120);

    loop {
        let wait_dur = match role {
            ConnRole::Unauthenticated => {
                let now = Instant::now();
                if now >= auth_deadline {
                    warn!("relay auth timeout for conn {}", conn_id);
                    break;
                }
                auth_deadline - now
            }
            _ => idle_timeout,
        };

        let next_msg = tokio::time::timeout(wait_dur, ws_rx.next()).await;
        let msg = match next_msg {
            Ok(Some(Ok(m))) => m,
            Ok(Some(Err(_))) | Ok(None) => break,
            Err(_) => {
                warn!("relay socket idle/auth timeout for conn {}", conn_id);
                break;
            }
        };

        let text = match msg {
            Message::Text(t) => t,
            Message::Close(_) => break,
            Message::Ping(_) | Message::Pong(_) => continue,
            _ => continue,
        };

        if !bucket.allow() {
            warn!("relay rate limit exceeded on conn {}", conn_id);
            break;
        }

        let header: InboundHeader = match serde_json::from_str(&text) {
            Ok(h) => h,
            Err(err) => {
                warn!("invalid relay envelope: {}", err);
                continue;
            }
        };

        match (role, header) {
            (
                ConnRole::Unauthenticated,
                InboundHeader::RegisterHost {
                    host_id,
                    host_ed25519_pk,
                    signature_b64,
                },
            ) => {
                let Ok(pk_bytes) = verify_relay_host_auth(
                    host_id,
                    &host_ed25519_pk,
                    &challenge_nonce,
                    &signature_b64,
                ) else {
                    warn!("rejected RegisterHost auth for {}", host_id);
                    break;
                };
                if !register_peer(
                    &state.hosts,
                    host_id,
                    pk_bytes,
                    conn_id,
                    &tx,
                    &format!("host {host_id}"),
                )
                .await
                {
                    break;
                }
                role = ConnRole::Host { conn_id, host_id };
                info!("registered host {} (conn={})", host_id, conn_id);
            }
            (
                ConnRole::Unauthenticated,
                InboundHeader::RegisterClient {
                    host_id,
                    client_id,
                    client_ed25519_pk,
                    signature_b64,
                },
            ) => {
                let Ok(pk_bytes) = verify_relay_client_auth(
                    host_id,
                    client_id,
                    &client_ed25519_pk,
                    &challenge_nonce,
                    &signature_b64,
                ) else {
                    warn!(
                        "rejected RegisterClient auth for ({}, {})",
                        host_id, client_id
                    );
                    break;
                };
                if !register_peer(
                    &state.clients,
                    (host_id, client_id),
                    pk_bytes,
                    conn_id,
                    &tx,
                    &format!("client ({host_id}, {client_id})"),
                )
                .await
                {
                    break;
                }
                role = ConnRole::Client {
                    conn_id,
                    host_id,
                    client_id,
                };
            }
            (ConnRole::Unauthenticated, _) => {
                warn!("unauthenticated relay message on conn {}", conn_id);
                break;
            }
            (_, InboundHeader::PeerOffline {}) => {}
            (active_role, InboundHeader::Route { host_id, client_id }) => {
                route_frame(&state, active_role, host_id, client_id, text, &tx, conn_id).await;
            }
            _ => {
                warn!("unauthorized relay route/register on conn {}", conn_id);
            }
        }
    }

    cleanup_peer(&state, role).await;
    writer.abort();
}

async fn register_peer<K: Eq + std::hash::Hash>(
    map: &RwLock<HashMap<K, RegisteredPeer>>,
    key: K,
    pk_bytes: [u8; 32],
    conn_id: u64,
    tx: &mpsc::Sender<String>,
    label: &str,
) -> bool {
    let mut guard = map.write().await;
    if let Some(existing) = guard.get(&key) {
        if existing.pk_bytes != pk_bytes {
            warn!("rejected key mismatch for {}", label);
            return false;
        }
    }
    guard.insert(
        key,
        RegisteredPeer {
            conn_id,
            pk_bytes,
            tx: tx.clone(),
        },
    );
    true
}

async fn route_frame(
    state: &RelayState,
    role: ConnRole,
    host_id: Uuid,
    client_id: Uuid,
    text: String,
    tx: &mpsc::Sender<String>,
    conn_id: u64,
) {
    match role {
        ConnRole::Host {
            host_id: reg_host, ..
        } if reg_host == host_id => {
            if let Some(client_tx) = state
                .clients
                .read()
                .await
                .get(&(host_id, client_id))
                .map(|p| p.tx.clone())
            {
                // Forward original raw JSON frame without re-serializing `payload_json`.
                let _ = client_tx.try_send(text);
            }
        }
        ConnRole::Client {
            host_id: reg_host,
            client_id: reg_client,
            ..
        } if reg_host == host_id && reg_client == client_id => {
            let target = state.hosts.read().await.get(&host_id).map(|p| p.tx.clone());
            if target.is_none_or(|host_tx| host_tx.try_send(text).is_err()) {
                send_offline(tx, host_id, Some(client_id));
            }
        }
        _ => {
            warn!("unauthorized relay route on conn {}", conn_id);
        }
    }
}

async fn cleanup_peer(state: &RelayState, role: ConnRole) {
    match role {
        ConnRole::Host { conn_id, host_id } => {
            let removed = {
                let mut hosts = state.hosts.write().await;
                if hosts.get(&host_id).is_some_and(|p| p.conn_id == conn_id) {
                    hosts.remove(&host_id);
                    info!("host {} disconnected", host_id);
                    true
                } else {
                    false
                }
            };
            if removed {
                let targets: Vec<mpsc::Sender<String>> = state
                    .clients
                    .read()
                    .await
                    .iter()
                    .filter(|((h, _), _)| *h == host_id)
                    .map(|(_, p)| p.tx.clone())
                    .collect();
                for client_tx in targets {
                    send_offline(&client_tx, host_id, None);
                }
            }
        }
        ConnRole::Client {
            conn_id,
            host_id,
            client_id,
        } => {
            let removed = {
                let mut clients = state.clients.write().await;
                if clients
                    .get(&(host_id, client_id))
                    .is_some_and(|p| p.conn_id == conn_id)
                {
                    clients.remove(&(host_id, client_id));
                    true
                } else {
                    false
                }
            };
            if removed {
                if let Some(host_tx) = state.hosts.read().await.get(&host_id).map(|p| p.tx.clone())
                {
                    send_offline(&host_tx, host_id, Some(client_id));
                }
            }
        }
        ConnRole::Unauthenticated => {}
    }
}

fn send_offline(tx: &mpsc::Sender<String>, host_id: Uuid, client_id: Option<Uuid>) {
    if let Ok(msg) = serde_json::to_string(&RelayEnvelope::PeerOffline { host_id, client_id }) {
        let _ = tx.try_send(msg);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use hippo_proto::crypto::{sign_relay_client_auth, sign_relay_host_auth};
    use hippo_proto::DeviceKeypair;

    #[tokio::test]
    async fn relay_auth_keys_prevent_host_slot_hijack() {
        let host_id = Uuid::new_v4();
        let host_keys = DeviceKeypair::generate();
        let attacker_keys = DeviceKeypair::generate();
        let nonce = [3u8; 32];
        let nonce_b64 = B64.encode(nonce);

        let sig = sign_relay_host_auth(host_id, &host_keys, &nonce_b64).unwrap();
        let pk = verify_relay_host_auth(host_id, &host_keys.public_b64(), &nonce, &sig).unwrap();

        let attacker_sig = sign_relay_host_auth(host_id, &attacker_keys, &nonce_b64).unwrap();
        let attacker_pk =
            verify_relay_host_auth(host_id, &attacker_keys.public_b64(), &nonce, &attacker_sig)
                .unwrap();

        assert_ne!(pk, attacker_pk);

        let client_id = Uuid::new_v4();
        let csig = sign_relay_client_auth(host_id, client_id, &attacker_keys, &nonce_b64).unwrap();
        assert!(verify_relay_client_auth(
            host_id,
            client_id,
            &attacker_keys.public_b64(),
            &nonce,
            &csig
        )
        .is_ok());
    }
}
