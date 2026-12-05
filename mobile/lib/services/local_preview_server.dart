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
        req.response.write(_renderErrorHtml(proxyResp.error!, targetPort));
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
        req.response.write(_renderErrorHtml(e.toString(), targetPort));
        await req.response.close();
      } catch (_) {}
    }
  }

  static String _renderErrorHtml(String message, int port) {
    final esc = const HtmlEscape().convert(message);
    return '''<!doctype html>
<html>
<head>
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<style>
  body { font-family: -apple-system, system-ui, sans-serif; background: #fff; color: #09090b; padding: 28px 20px; margin: 0; }
  .card { border: 1px solid #e2e8f0; border-radius: 16px; padding: 20px; background: #f8fafc; }
  .tag { display: inline-block; font-size: 12px; font-weight: 600; color: #0f766e; background: #ccfbf1; padding: 4px 10px; border-radius: 999px; margin-bottom: 12px; }
  h2 { font-size: 18px; margin: 0 0 8px 0; }
  p { font-size: 14px; color: #475569; line-height: 1.5; margin: 0 0 12px 0; }
  code { font-family: monospace; font-size: 12px; background: #e2e8f0; padding: 2px 6px; border-radius: 6px; word-break: break-word; }
</style>
</head>
<body>
  <div class="card">
    <div class="tag">HippO E2EE Preview</div>
    <h2>Could not reach localhost:$port</h2>
    <p>$esc</p>
    <p>Start a dev server on your workstation (e.g. <code>npm run dev</code> on port <code>$port</code>) or pick an active port above.</p>
  </div>
</body>
</html>''';
  }
}
