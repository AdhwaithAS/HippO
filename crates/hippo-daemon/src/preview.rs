use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use bytes::Bytes;
use hippo_proto::{HttpHeaderEntry, PreviewPortInfo};
use http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use http_body_util::{BodyExt, Full};
use hyper_util::{
    client::legacy::{connect::HttpConnector, Client},
    rt::TokioExecutor,
};
use std::{
    net::{Ipv4Addr, SocketAddr},
    time::Duration,
};
use tokio::net::TcpStream;
use uuid::Uuid;

const MAX_REQUEST_BODY_BYTES: usize = 1_500_000;
const MAX_RESPONSE_BODY_BYTES: usize = 2_500_000;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(12);

const BLOCKED_INFRA_PORTS: &[u16] = &[
    22,    // SSH
    2375,  // Docker HTTP
    2376,  // Docker TLS
    3306,  // MySQL
    5432,  // PostgreSQL
    5900,  // VNC
    6379,  // Redis
    9222,  // Chrome DevTools remote debug
    11211, // Memcached
    27017, // MongoDB
];

const COMMON_DEV_PORTS: &[u16] = &[
    3000, 3001, 4000, 4200, 4321, 5000, 5173, 5174, 8000, 8080, 8081, 8888,
];

#[derive(Debug, Clone)]
pub struct PreviewProxyResult {
    pub status: u16,
    pub headers: Vec<HttpHeaderEntry>,
    pub body_b64: String,
    pub truncated: bool,
    pub error: Option<String>,
}

/// Validates whether a localhost target port may be exposed to the E2EE browser preview.
pub fn is_allowed_preview_port(port: u16, blocked_internal: &[u16]) -> bool {
    if port == 0 {
        return false;
    }
    if port < 1024 && port != 80 {
        return false;
    }
    if blocked_internal.contains(&port) || BLOCKED_INFRA_PORTS.contains(&port) {
        return false;
    }
    true
}

fn validate_path_and_query(raw: &str) -> Result<String, &'static str> {
    if !raw.starts_with('/') {
        return Err("path must start with '/'");
    }
    if raw.starts_with("//") {
        return Err("protocol-relative paths are forbidden");
    }
    if raw.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err("path contains control characters");
    }
    Ok(raw.to_string())
}

fn validate_method(raw: &str) -> Result<Method, &'static str> {
    let upper = raw.trim().to_ascii_uppercase();
    match upper.as_str() {
        "GET" => Ok(Method::GET),
        "HEAD" => Ok(Method::HEAD),
        "POST" => Ok(Method::POST),
        "PUT" => Ok(Method::PUT),
        "PATCH" => Ok(Method::PATCH),
        "DELETE" => Ok(Method::DELETE),
        "OPTIONS" => Ok(Method::OPTIONS),
        _ => Err("unsupported HTTP method for preview"),
    }
}

fn is_hop_or_forbidden_req_header(lower_name: &str) -> bool {
    matches!(
        lower_name,
        "host"
            | "connection"
            | "keep-alive"
            | "proxy-authenticate"
            | "proxy-authorization"
            | "te"
            | "trailers"
            | "transfer-encoding"
            | "upgrade"
            | "content-length"
            | "accept-encoding"
            | "x-forwarded-for"
            | "x-forwarded-host"
            | "x-forwarded-proto"
            | "x-real-ip"
    )
}

fn is_hop_or_forbidden_resp_header(lower_name: &str) -> bool {
    matches!(
        lower_name,
        "connection"
            | "keep-alive"
            | "proxy-authenticate"
            | "proxy-authorization"
            | "te"
            | "trailers"
            | "transfer-encoding"
            | "upgrade"
            | "content-length"
            | "content-security-policy-report-only"
    )
}

fn rewrite_loopback_header_url(val: &str, target_port: u16) -> String {
    for prefix in [
        "http://127.0.0.1:",
        "https://127.0.0.1:",
        "http://localhost:",
        "https://localhost:",
    ] {
        if let Some(rest) = val.strip_prefix(prefix) {
            if let Some((_, tail)) = rest.split_once('/') {
                return format!("http://127.0.0.1:{target_port}/{tail}");
            }
            return format!("http://127.0.0.1:{target_port}");
        }
    }
    val.to_string()
}

fn sanitize_location_header(val: &str, target_port: u16) -> Option<String> {
    let trimmed = val.trim();
    if trimmed.starts_with('/') && !trimmed.starts_with("//") {
        return Some(trimmed.to_string());
    }
    for prefix in [
        format!("http://127.0.0.1:{target_port}"),
        format!("http://localhost:{target_port}"),
    ] {
        if let Some(rest) = trimmed.strip_prefix(&prefix) {
            if rest.is_empty() {
                return Some("/".to_string());
            }
            if rest.starts_with('/') {
                return Some(rest.to_string());
            }
        }
    }
    // Block redirects to file://, cloud metadata, or arbitrary internal/external targets.
    None
}

fn sanitize_set_cookie(raw: &str) -> String {
    let mut parts = Vec::new();
    for (idx, seg) in raw.split(';').enumerate() {
        let trimmed = seg.trim();
        let lower = trimmed.to_ascii_lowercase();
        if idx > 0 && (lower == "secure" || lower.starts_with("domain=")) {
            continue;
        }
        parts.push(trimmed);
    }
    parts.join("; ")
}

fn error_result(status: u16, msg: impl Into<String>) -> PreviewProxyResult {
    PreviewProxyResult {
        status,
        headers: vec![HttpHeaderEntry {
            name: "content-type".to_string(),
            value: "text/plain; charset=utf-8".to_string(),
        }],
        body_b64: String::new(),
        truncated: false,
        error: Some(msg.into()),
    }
}

/// Proxies one HTTP request strictly to `127.0.0.1:{port}` over loopback.
pub async fn proxy_loopback_http(
    port: u16,
    blocked_internal: &[u16],
    method_raw: &str,
    path_and_query_raw: &str,
    headers: Vec<HttpHeaderEntry>,
    body_b64: &str,
) -> PreviewProxyResult {
    if !is_allowed_preview_port(port, blocked_internal) {
        return error_result(
            StatusCode::FORBIDDEN.as_u16(),
            format!("Preview port {port} is blocked by daemon security policy"),
        );
    }
    let method = match validate_method(method_raw) {
        Ok(m) => m,
        Err(e) => return error_result(StatusCode::METHOD_NOT_ALLOWED.as_u16(), e),
    };
    let path_and_query = match validate_path_and_query(path_and_query_raw) {
        Ok(p) => p,
        Err(e) => return error_result(StatusCode::BAD_REQUEST.as_u16(), e),
    };
    let body_bytes = if body_b64.is_empty() {
        Vec::new()
    } else {
        match B64.decode(body_b64) {
            Ok(b) if b.len() <= MAX_REQUEST_BODY_BYTES => b,
            Ok(_) => {
                return error_result(
                    StatusCode::PAYLOAD_TOO_LARGE.as_u16(),
                    "Preview request body exceeds 1.5 MB limit",
                )
            }
            Err(_) => {
                return error_result(
                    StatusCode::BAD_REQUEST.as_u16(),
                    "Invalid base64 request body",
                )
            }
        }
    };

    let uri_str = format!("http://127.0.0.1:{port}{path_and_query}");
    let mut builder = hyper::Request::builder().method(method).uri(uri_str);
    let mut req_headers = HeaderMap::new();
    if let Ok(hv) = HeaderValue::from_str(&format!("127.0.0.1:{port}")) {
        req_headers.insert(http::header::HOST, hv);
    }
    for entry in headers {
        let lower = entry.name.trim().to_ascii_lowercase();
        if is_hop_or_forbidden_req_header(&lower) {
            continue;
        }
        let Ok(name) = HeaderName::from_bytes(lower.as_bytes()) else {
            continue;
        };
        let sanitized_val = if lower == "origin" || lower == "referer" {
            rewrite_loopback_header_url(&entry.value, port)
        } else {
            entry.value
        };
        if let Ok(val) = HeaderValue::from_str(&sanitized_val) {
            req_headers.append(name, val);
        }
    }
    // Request uncompressed response so daemon enforces byte cap cleanly and rewrites reliably.
    req_headers.insert(
        http::header::ACCEPT_ENCODING,
        HeaderValue::from_static("identity"),
    );

    if let Some(map) = builder.headers_mut() {
        *map = req_headers;
    }
    let req = match builder.body(Full::new(Bytes::from(body_bytes))) {
        Ok(r) => r,
        Err(e) => {
            return error_result(
                StatusCode::BAD_REQUEST.as_u16(),
                format!("Bad request: {e}"),
            )
        }
    };

    let mut connector = HttpConnector::new();
    connector.set_connect_timeout(Some(CONNECT_TIMEOUT));
    let client: Client<HttpConnector, Full<Bytes>> =
        Client::builder(TokioExecutor::new()).build(connector);

    let resp = match tokio::time::timeout(REQUEST_TIMEOUT, client.request(req)).await {
        Ok(Ok(r)) => r,
        Ok(Err(e)) => {
            return error_result(
                StatusCode::BAD_GATEWAY.as_u16(),
                format!("No dev server responded on 127.0.0.1:{port} ({e})"),
            )
        }
        Err(_) => {
            return error_result(
                StatusCode::GATEWAY_TIMEOUT.as_u16(),
                format!("Preview request to 127.0.0.1:{port} timed out"),
            )
        }
    };

    let status = resp.status().as_u16();
    let mut out_headers = Vec::new();
    for (name, val) in resp.headers() {
        let lower = name.as_str().to_ascii_lowercase();
        if is_hop_or_forbidden_resp_header(&lower) {
            continue;
        }
        let Ok(raw_val) = val.to_str() else {
            continue;
        };
        if lower == "location" {
            if let Some(safe_loc) = sanitize_location_header(raw_val, port) {
                out_headers.push(HttpHeaderEntry {
                    name: lower,
                    value: safe_loc,
                });
            }
            continue;
        }
        if lower == "set-cookie" {
            out_headers.push(HttpHeaderEntry {
                name: lower,
                value: sanitize_set_cookie(raw_val),
            });
            continue;
        }
        out_headers.push(HttpHeaderEntry {
            name: lower,
            value: raw_val.to_string(),
        });
    }

    let mut body = resp.into_body();
    let mut collected = Vec::new();
    let mut truncated = false;
    while let Some(frame_res) = body.frame().await {
        match frame_res {
            Ok(frame) => {
                if let Some(chunk) = frame.data_ref() {
                    let remaining = MAX_RESPONSE_BODY_BYTES.saturating_sub(collected.len());
                    if chunk.len() > remaining {
                        collected.extend_from_slice(&chunk[..remaining]);
                        truncated = true;
                        break;
                    }
                    collected.extend_from_slice(chunk);
                }
            }
            Err(e) => {
                return error_result(
                    StatusCode::BAD_GATEWAY.as_u16(),
                    format!("Stream read error from 127.0.0.1:{port}: {e}"),
                )
            }
        }
    }

    PreviewProxyResult {
        status,
        headers: out_headers,
        body_b64: B64.encode(&collected),
        truncated,
        error: None,
    }
}

/// Discovers active local preview ports safely without running external shell commands.
pub async fn discover_preview_ports(blocked_internal: &[u16]) -> Vec<PreviewPortInfo> {
    #[cfg(target_os = "linux")]
    {
        let blocked = blocked_internal.to_vec();
        if let Ok(found) = tokio::task::spawn_blocking(move || discover_linux_ports(&blocked)).await
        {
            if !found.is_empty() {
                return found;
            }
        }
    }

    probe_common_ports(blocked_internal).await
}

async fn probe_common_ports(blocked_internal: &[u16]) -> Vec<PreviewPortInfo> {
    let mut handles = Vec::new();
    for &port in COMMON_DEV_PORTS {
        if !is_allowed_preview_port(port, blocked_internal) {
            continue;
        }
        handles.push(tokio::spawn(async move {
            let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
            let ok = tokio::time::timeout(Duration::from_millis(120), TcpStream::connect(addr))
                .await
                .is_ok_and(|r| r.is_ok());
            ok.then_some(PreviewPortInfo {
                port,
                process_name: None,
                label: format!("localhost:{port}"),
            })
        }));
    }
    let mut out = Vec::new();
    for h in handles {
        if let Ok(Some(info)) = h.await {
            out.push(info);
        }
    }
    out.sort_by_key(|p| p.port);
    out
}

#[cfg(target_os = "linux")]
fn discover_linux_ports(blocked_internal: &[u16]) -> Vec<PreviewPortInfo> {
    use std::{
        collections::{HashMap, HashSet},
        fs,
    };

    let mut listening: HashMap<u16, u64> = HashMap::new();
    for (path, is_v6) in [("/proc/net/tcp", false), ("/proc/net/tcp6", true)] {
        let Ok(contents) = fs::read_to_string(path) else {
            continue;
        };
        for line in contents.lines().skip(1) {
            let cols: Vec<&str> = line.split_whitespace().collect();
            if cols.len() < 10 {
                continue;
            }
            // st == 0A means TCP_LISTEN
            if cols[3] != "0A" {
                continue;
            }
            let Some((ip_hex, port_hex)) = cols[1].split_once(':') else {
                continue;
            };
            let is_local_or_wild = if is_v6 {
                ip_hex == "00000000000000000000000000000000"
                    || ip_hex == "00000000000000000000000001000000"
                    || ip_hex == "0000000000000000FFFF00000100007F"
            } else {
                ip_hex == "0100007F" || ip_hex == "00000000"
            };
            if !is_local_or_wild {
                continue;
            }
            let Ok(port) = u16::from_str_radix(port_hex, 16) else {
                continue;
            };
            if !is_allowed_preview_port(port, blocked_internal) {
                continue;
            }
            let inode = cols[9].parse::<u64>().unwrap_or(0);
            listening.entry(port).or_insert(inode);
        }
    }

    if listening.is_empty() {
        return Vec::new();
    }

    // Best-effort map socket inode -> process comm for current user's processes.
    let target_inodes: HashSet<u64> = listening.values().copied().filter(|&i| i > 0).collect();
    let mut inode_to_comm: HashMap<u64, String> = HashMap::new();
    if let Ok(entries) = fs::read_dir("/proc") {
        for entry in entries.flatten() {
            let pid_str = entry.file_name();
            let Some(pid_s) = pid_str.to_str() else {
                continue;
            };
            if !pid_s.bytes().all(|b| b.is_ascii_digit()) {
                continue;
            }
            let fd_dir = entry.path().join("fd");
            let Ok(fds) = fs::read_dir(&fd_dir) else {
                continue;
            };
            let mut matched_inodes = Vec::new();
            for fd in fds.flatten() {
                if let Ok(link) = fs::read_link(fd.path()) {
                    if let Some(s) = link.to_str() {
                        if let Some(inner) =
                            s.strip_prefix("socket:[").and_then(|x| x.strip_suffix(']'))
                        {
                            if let Ok(inode) = inner.parse::<u64>() {
                                if target_inodes.contains(&inode) {
                                    matched_inodes.push(inode);
                                }
                            }
                        }
                    }
                }
            }
            if !matched_inodes.is_empty() {
                if let Ok(comm) = fs::read_to_string(entry.path().join("comm")) {
                    let clean = comm.trim().to_string();
                    for inode in matched_inodes {
                        inode_to_comm.insert(inode, clean.clone());
                    }
                }
            }
        }
    }

    let mut out: Vec<PreviewPortInfo> = listening
        .into_iter()
        .map(|(port, inode)| {
            let process_name = inode_to_comm.get(&inode).cloned();
            let label = match &process_name {
                Some(p) => format!("{p} • :{port}"),
                None => format!("localhost:{port}"),
            };
            PreviewPortInfo {
                port,
                process_name,
                label,
            }
        })
        .collect();

    out.sort_by_key(|p| {
        let dev_rank = if COMMON_DEV_PORTS.contains(&p.port) {
            0
        } else {
            1
        };
        (dev_rank, p.port)
    });
    out
}

pub fn make_proxy_response(request_id: Uuid, res: PreviewProxyResult) -> hippo_proto::HostMessage {
    hippo_proto::HostMessage::ProxyHttpResponse {
        request_id,
        status: res.status,
        headers: res.headers,
        body_b64: res.body_b64,
        truncated: res.truncated,
        error: res.error,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{routing::get, Router};

    #[test]
    fn enforces_port_allowlist_and_blocks_internal_ports() {
        let blocked = vec![7749, 43123];
        assert!(!is_allowed_preview_port(0, &blocked));
        assert!(!is_allowed_preview_port(22, &blocked));
        assert!(!is_allowed_preview_port(7749, &blocked));
        assert!(!is_allowed_preview_port(43123, &blocked));
        assert!(!is_allowed_preview_port(5432, &blocked));
        assert!(!is_allowed_preview_port(6379, &blocked));
        assert!(!is_allowed_preview_port(9222, &blocked));
        assert!(is_allowed_preview_port(3000, &blocked));
        assert!(is_allowed_preview_port(5173, &blocked));
        assert!(is_allowed_preview_port(8080, &blocked));
        assert!(is_allowed_preview_port(80, &blocked));
    }

    #[test]
    fn rejects_invalid_paths_and_methods() {
        assert!(validate_path_and_query("/").is_ok());
        assert!(validate_path_and_query("/docs?q=1").is_ok());
        assert!(validate_path_and_query("http://169.254.169.254/").is_err());
        assert!(validate_path_and_query("//evil.com/steal").is_err());
        assert!(validate_path_and_query("/bad\r\nHost: evil").is_err());

        assert!(validate_method("GET").is_ok());
        assert!(validate_method("POST").is_ok());
        assert!(validate_method("CONNECT").is_err());
        assert!(validate_method("TRACE").is_err());
    }

    #[test]
    fn sanitizes_redirects_and_cookies() {
        assert_eq!(
            sanitize_location_header("http://127.0.0.1:5173/login?next=/app", 5173).as_deref(),
            Some("/login?next=/app")
        );
        assert_eq!(
            sanitize_location_header("/dashboard", 5173).as_deref(),
            Some("/dashboard")
        );
        assert_eq!(
            sanitize_location_header("http://169.254.169.254/latest", 5173),
            None
        );
        assert_eq!(sanitize_location_header("file:///etc/passwd", 5173), None);
        assert_eq!(
            sanitize_set_cookie("sid=abc123; Path=/; Domain=localhost; HttpOnly; Secure"),
            "sid=abc123; Path=/; HttpOnly"
        );
    }

    #[tokio::test]
    async fn proxies_loopback_http_server_and_blocks_internal_port() {
        let app = Router::new().route("/", get(|| async { "<h1>Hello HippO</h1>" }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            let _ = axum::serve(listener, app).await;
        });

        let blocked = vec![7749];
        let ok = proxy_loopback_http(port, &blocked, "GET", "/", vec![], "").await;
        assert_eq!(ok.status, 200);
        assert!(ok.error.is_none());
        let decoded = B64.decode(&ok.body_b64).unwrap();
        assert_eq!(String::from_utf8_lossy(&decoded), "<h1>Hello HippO</h1>");

        let denied = proxy_loopback_http(7749, &blocked, "GET", "/", vec![], "").await;
        assert_eq!(denied.status, 403);
        assert!(denied.error.is_some());
    }
}
