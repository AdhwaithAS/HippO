import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../protocol/hippo_messages.dart';

typedef ProxyForwarder =
    Future<ProxyHttpResponse> Function({
      required int port,
      required String method,
      required String pathAndQuery,
      required List<HttpHeaderEntry> headers,
      required String bodyB64,
    });

/// Loopback-only HTTP bridge backing the mobile WebView over HippO's E2EE tunnel.
///
/// Security invariants:
/// 1. Binds strictly to `127.0.0.1` on an ephemeral OS port.
/// 2. Rejects any non-loopback peer address and any cross-origin `Origin` header.
/// 3. Rejects WebSocket upgrades cleanly (426) without crashing dev clients.
/// 4. Forwards HTTP requests only through the authenticated `ProxyForwarder`.
class LocalPreviewServer {
  final ProxyForwarder forwarder;
  HttpServer? _server;
  int targetPort = 3000;
  bool isDarkTheme = false;

  LocalPreviewServer({required this.forwarder});

  int? get bridgePort => _server?.port;
  bool get isRunning => _server != null;

  String? urlForPath(String path) {
    final p = _server?.port;
    if (p == null) return null;
    final norm = path.startsWith('/') ? path : '/$path';
    return 'http://127.0.0.1:$p$norm';
  }

  Future<int> start() async {
    if (_server != null) return _server!.port;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = srv;
    unawaited(_serveLoop(srv));
    return srv.port;
  }

  Future<void> stop() async {
    final srv = _server;
    _server = null;
    if (srv != null) {
      await srv.close(force: true);
    }
  }

  bool isAllowedOriginHeader(String? origin) {
    if (origin == null || origin.trim().isEmpty || origin.trim() == 'null') {
      return true;
    }
    final port = _server?.port;
    if (port == null) return false;
    final norm = origin.trim().toLowerCase();
    return norm == 'http://127.0.0.1:$port' || norm == 'http://localhost:$port';
  }

  Future<void> _serveLoop(HttpServer srv) async {
    await for (final req in srv) {
      unawaited(_handleRequest(req));
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      final remoteAddr = req.connectionInfo?.remoteAddress;
      if (remoteAddr == null || !remoteAddr.isLoopback) {
        req.response.statusCode = HttpStatus.forbidden;
        req.response.write('Loopback access only');
        await req.response.close();
        return;
      }

      final origin = req.headers.value('origin');
      if (!isAllowedOriginHeader(origin)) {
        req.response.statusCode = HttpStatus.forbidden;
        req.response.write('Blocked cross-origin loopback request');
        await req.response.close();
        return;
      }

      final upgrade = req.headers.value('upgrade')?.toLowerCase();
      if (upgrade == 'websocket') {
        req.response.statusCode = HttpStatus.upgradeRequired;
        req.response.write('WebSocket HMR not tunneled; use Reload button');
        await req.response.close();
        return;
      }

      final pathAndQuery = req.uri.hasQuery
          ? '${req.uri.path.isEmpty ? '/' : req.uri.path}?${req.uri.query}'
          : (req.uri.path.isEmpty ? '/' : req.uri.path);

      final reqHeaders = <HttpHeaderEntry>[];
      req.headers.forEach((name, values) {
        for (final v in values) {
          reqHeaders.add(HttpHeaderEntry(name: name, value: v));
        }
      });

      final bodyChunks = <int>[];
      await for (final chunk in req) {
        bodyChunks.addAll(chunk);
        if (bodyChunks.length > 1500000) {
          req.response.statusCode = HttpStatus.requestEntityTooLarge;
          req.response.write('Request body too large');
          await req.response.close();
          return;
        }
      }
      final bodyB64 = bodyChunks.isEmpty
          ? ''
          : base64Encode(Uint8List.fromList(bodyChunks));

      final proxyResp = await forwarder(
        port: targetPort,
        method: req.method,
        pathAndQuery: pathAndQuery,
        headers: reqHeaders,
        bodyB64: bodyB64,
      );

      if (proxyResp.error != null && proxyResp.bodyB64.isEmpty) {
        req.response.statusCode = proxyResp.status;
        req.response.headers.contentType = ContentType.html;
        req.response.write(
          _renderErrorHtml(proxyResp.error!, targetPort, isDark: isDarkTheme),
        );
        await req.response.close();
        return;
      }

      req.response.statusCode = proxyResp.status;
      for (final h in proxyResp.headers) {
        final lower = h.name.toLowerCase();
        if (lower == 'content-length' || lower == 'transfer-encoding') {
          continue;
        }
        try {
          req.response.headers.add(h.name, h.value);
        } catch (_) {}
      }

      if (proxyResp.bodyB64.isNotEmpty) {
        final bytes = base64Decode(proxyResp.bodyB64);
        req.response.add(bytes);
      }
      await req.response.close();
    } catch (e) {
      try {
        req.response.statusCode = HttpStatus.badGateway;
        req.response.headers.contentType = ContentType.html;
        req.response.write(
          _renderErrorHtml(e.toString(), targetPort, isDark: isDarkTheme),
        );
        await req.response.close();
      } catch (_) {}
    }
  }

  static String _renderErrorHtml(
    String message,
    int port, {
    bool isDark = false,
  }) {
    final esc = const HtmlEscape().convert(message);
    final themeAttr = isDark ? 'dark' : 'light';
    return '''<!doctype html>
<html data-theme="$themeAttr">
<head>
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<meta name="color-scheme" content="$themeAttr">
<style>
  :root {
    --bg: #f8fafc;
    --card: #ffffff;
    --border: #e2e8f0;
    --text: #0f172a;
    --muted: #64748b;
    --detail-bg: #f1f5f9;
    --accent: #0f766e;
    --accent-soft: rgba(15, 118, 110, 0.10);
  }
  :root[data-theme="dark"] {
    --bg: #0f1115;
    --card: #181a20;
    --border: #272a34;
    --text: #f1f5f9;
    --muted: #94a3b8;
    --detail-bg: #111318;
    --accent: #2dd4bf;
    --accent-soft: rgba(45, 212, 191, 0.12);
  }
  * { box-sizing: border-box; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    background: var(--bg);
    color: var(--text);
    margin: 0;
    padding: 24px 18px;
    min-height: 100vh;
    display: flex;
    align-items: center;
    justify-content: center;
  }
  .card {
    width: 100%;
    max-width: 380px;
    background: var(--card);
    border: 1px solid var(--border);
    border-radius: 20px;
    padding: 24px 20px;
    text-align: center;
    box-shadow: 0 8px 24px rgba(0, 0, 0, 0.06);
  }
  .icon-wrap {
    width: 52px;
    height: 52px;
    margin: 0 auto 14px auto;
    border-radius: 50%;
    background: var(--accent-soft);
    color: var(--accent);
    display: flex;
    align-items: center;
    justify-content: center;
  }
  h2 {
    font-size: 17px;
    font-weight: 700;
    margin: 0 0 8px 0;
    letter-spacing: -0.01em;
  }
  .hint {
    font-size: 13.5px;
    color: var(--muted);
    line-height: 1.5;
    margin: 0 0 16px 0;
  }
  .detail {
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 11.5px;
    color: var(--muted);
    background: var(--detail-bg);
    border: 1px solid var(--border);
    border-radius: 10px;
    padding: 10px 12px;
    word-break: break-word;
    text-align: left;
  }
  code {
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 12.5px;
    color: var(--text);
    background: var(--detail-bg);
    padding: 2px 6px;
    border-radius: 6px;
  }
</style>
</head>
<body>
  <div class="card">
    <div class="icon-wrap" aria-hidden="true">
      <svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
        <rect x="2" y="3" width="20" height="14" rx="2"/>
        <path d="M8 21h8"/>
        <path d="M12 17v4"/>
        <path d="m9.5 8.5 5 5"/>
        <path d="m14.5 8.5-5 5"/>
      </svg>
    </div>
    <h2>Could not reach localhost:$port</h2>
    <p class="hint">Start a dev server on port <code>$port</code> on your workstation, or pick an active port from the bar above.</p>
    <div class="detail">$esc</div>
  </div>
</body>
</html>''';
  }
}
