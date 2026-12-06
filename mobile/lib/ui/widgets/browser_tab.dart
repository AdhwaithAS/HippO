import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import '../../services/hippo_client.dart';
import '../../services/local_preview_server.dart';
import '../../theme/hippo_theme.dart';
import '../adapter_logo.dart';

enum ConsoleLogLevel { log, info, warn, error }

class BrowserConsoleEntry {
  final ConsoleLogLevel level;
  final String message;
  final String? source;
  final DateTime timestamp;

  const BrowserConsoleEntry({
    required this.level,
    required this.message,
    this.source,
    required this.timestamp,
  });

  String get formattedSummary {
    final lvl = level.name.toUpperCase();
    return source != null && source!.isNotEmpty
        ? '[$lvl] $message ($source)'
        : '[$lvl] $message';
  }
}

/// E2EE localhost browser preview tab with port discovery, DOM inspection,
/// live console log viewer, screenshot capture, and direct AI correction handoff.
class BrowserTab extends StatefulWidget {
  final HippoClient client;

  const BrowserTab({super.key, required this.client});

  @override
  State<BrowserTab> createState() => _BrowserTabState();
}

class _BrowserTabState extends State<BrowserTab> {
  static const _commonPorts = <int>[3000, 5173, 8080, 4321, 8000, 4200];
  static const _maxConsoleEntries = 250;
  static const _desktopUserAgent =
      'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  late final LocalPreviewServer _bridge;
  WebViewController? _webView;
  final TextEditingController _pathCtrl = TextEditingController(text: '/');
  final TextEditingController _fixCtrl = TextEditingController();
  final GlobalKey _captureKey = GlobalKey();
  final ValueNotifier<int> _consoleRevision = ValueNotifier<int>(0);
  final List<BrowserConsoleEntry> _consoleLogs = [];

  bool _bridgeReady = false;
  String? _bridgeError;
  bool _loadingPage = false;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _inspectMode = false;
  bool _desktopViewport = false;
  bool _toolbarCollapsed = false;
  bool _dockCollapsed = false;
  Uint8List? _capturedScreenshot;
  bool _capturingScreenshot = false;
  bool _attachConsoleErrors = true;
  bool _sendingFix = false;
  String _currentPath = '/';
  int _lastReloadSeq = 0;
  Map<String, dynamic>? _selectedElement;

  @override
  void initState() {
    super.initState();
    _lastReloadSeq = widget.client.previewReloadSeq;
    _bridge = LocalPreviewServer(
      forwarder:
          ({
            required port,
            required method,
            required pathAndQuery,
            required headers,
            required bodyB64,
          }) => widget.client.sendProxyHttpRequest(
            port: port,
            method: method,
            pathAndQuery: pathAndQuery,
            headers: headers,
            bodyB64: bodyB64,
          ),
    );

    try {
      _webView = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..enableZoom(true)
        ..addJavaScriptChannel(
          'HippoInspector',
          onMessageReceived: (msg) {
            try {
              final parsed = jsonDecode(msg.message) as Map<String, dynamic>;
              if (mounted) {
                setState(() => _selectedElement = parsed);
              }
            } catch (_) {}
          },
        )
        ..addJavaScriptChannel(
          'HippoConsole',
          onMessageReceived: (msg) {
            try {
              final parsed = jsonDecode(msg.message) as Map<String, dynamic>;
              final levelStr = (parsed['level'] as String? ?? 'log')
                  .toLowerCase();
              final level = switch (levelStr) {
                'error' => ConsoleLogLevel.error,
                'warn' || 'warning' => ConsoleLogLevel.warn,
                'info' => ConsoleLogLevel.info,
                _ => ConsoleLogLevel.log,
              };
              _appendConsoleLog(
                BrowserConsoleEntry(
                  level: level,
                  message: parsed['message'] as String? ?? '',
                  source: parsed['source'] as String?,
                  timestamp: DateTime.now(),
                ),
              );
            } catch (_) {}
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageStarted: (url) {
              if (!mounted) return;
              _syncPathFromUrl(url);
              setState(() => _loadingPage = true);
              unawaited(_installConsoleHook());
            },
            onPageFinished: (url) async {
              if (!mounted) return;
              _syncPathFromUrl(url);
              final wv = _webView;
              final back = wv != null ? await wv.canGoBack() : false;
              final fwd = wv != null ? await wv.canGoForward() : false;
              if (!mounted) return;
              setState(() {
                _loadingPage = false;
                _canGoBack = back;
                _canGoForward = fwd;
              });
              unawaited(_installConsoleHook());
              if (_inspectMode) {
                unawaited(_applyInspectorScript(true));
              }
              if (_desktopViewport) {
                unawaited(_applyViewportWidth(true));
              }
            },
            onNavigationRequest: (req) {
              final uri = Uri.tryParse(req.url);
              if (uri == null) return NavigationDecision.prevent;
              final bridgePort = _bridge.bridgePort;
              final isAllowedBridge =
                  bridgePort != null &&
                  (uri.scheme == 'http') &&
                  (uri.host == '127.0.0.1' || uri.host == 'localhost') &&
                  uri.port == bridgePort;
              if (isAllowedBridge) {
                return NavigationDecision.navigate;
              }
              if (req.isMainFrame && mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      'Blocked navigation outside E2EE preview (${uri.scheme}://${uri.host})',
                    ),
                  ),
                );
              }
              return NavigationDecision.prevent;
            },
          ),
        );
    } catch (_) {
      // Headless widget tests do not register a platform WebView implementation.
      _webView = null;
    }

    widget.client.browserNotifier.addListener(_onBrowserDomainUpdate);
    if (_webView != null) {
      unawaited(_initBridgeAndLoad());
    }
  }

  @override
  void dispose() {
    widget.client.browserNotifier.removeListener(_onBrowserDomainUpdate);
    _pathCtrl.dispose();
    _fixCtrl.dispose();
    _consoleRevision.dispose();
    unawaited(_bridge.stop());
    super.dispose();
  }

  void _appendConsoleLog(BrowserConsoleEntry entry) {
    if (!mounted) return;
    setState(() {
      _consoleLogs.add(entry);
      if (_consoleLogs.length > _maxConsoleEntries) {
        _consoleLogs.removeRange(0, _consoleLogs.length - _maxConsoleEntries);
      }
      _consoleRevision.value++;
    });
  }

  int get _errorCount =>
      _consoleLogs.where((e) => e.level == ConsoleLogLevel.error).length;

  int get _warnCount =>
      _consoleLogs.where((e) => e.level == ConsoleLogLevel.warn).length;

  void _onBrowserDomainUpdate() {
    if (!mounted) return;
    final c = widget.client;
    final targetPort = c.selectedPreviewPort ?? _bridge.targetPort;
    final portChanged = targetPort != _bridge.targetPort;
    if (portChanged) {
      _bridge.targetPort = targetPort;
      if (_bridgeReady) {
        unawaited(_loadPath(_currentPath));
      }
    }
    if (c.previewReloadSeq != _lastReloadSeq) {
      _lastReloadSeq = c.previewReloadSeq;
      if (_bridgeReady) {
        final wv = _webView;
        if (wv != null) {
          unawaited(wv.reload());
        }
      }
    }
    setState(() {});
  }

  Future<void> _initBridgeAndLoad() async {
    try {
      await _bridge.start();
      await widget.client.loadPreviewPorts();
      final initialPort =
          widget.client.selectedPreviewPort ??
          (widget.client.previewPorts.isNotEmpty
              ? widget.client.previewPorts.first.port
              : 3000);
      _bridge.targetPort = initialPort;
      widget.client.selectedPreviewPort ??= initialPort;
      if (!mounted) return;
      setState(() => _bridgeReady = true);
      await _loadPath('/');
    } catch (e) {
      if (!mounted) return;
      setState(() => _bridgeError = e.toString());
    }
  }

  void _syncPathFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final p = uri.hasQuery
        ? '${uri.path.isEmpty ? '/' : uri.path}?${uri.query}'
        : (uri.path.isEmpty ? '/' : uri.path);
    _currentPath = p;
    if (_pathCtrl.text != p) {
      _pathCtrl.text = p;
    }
  }

  Future<void> _loadPath(String rawPath) async {
    final trimmed = rawPath.trim().isEmpty ? '/' : rawPath.trim();
    final norm = trimmed.startsWith('/') ? trimmed : '/$trimmed';
    final bridgeUrl = _bridge.urlForPath(norm);
    final wv = _webView;
    if (bridgeUrl == null || wv == null) return;
    setState(() => _currentPath = norm);
    await wv.loadRequest(Uri.parse(bridgeUrl));
  }

  Future<void> _installConsoleHook() async {
    final wv = _webView;
    if (wv == null) return;
    const script = r'''(function(){
      if (window.__hippoConsoleHooked) return;
      window.__hippoConsoleHooked = true;
      function fmt(val) {
        if (val instanceof Error) return val.stack || (val.name + ': ' + val.message);
        if (typeof val === 'string') return val;
        if (val === undefined) return 'undefined';
        if (val === null) return 'null';
        try { return JSON.stringify(val); } catch (_) { return String(val); }
      }
      function emit(level, args, source) {
        try {
          var msg = Array.prototype.slice.call(args).map(fmt).join(' ');
          if (msg.length > 2000) msg = msg.slice(0, 2000) + '...';
          HippoConsole.postMessage(JSON.stringify({
            level: level,
            message: msg,
            source: source || ''
          }));
        } catch (_) {}
      }
      ['log', 'info', 'warn', 'error', 'debug'].forEach(function(lvl) {
        var orig = console[lvl];
        console[lvl] = function() {
          emit(lvl === 'debug' ? 'log' : lvl, arguments, '');
          if (orig) return orig.apply(console, arguments);
        };
      });
      window.addEventListener('error', function(e) {
        var src = e.filename ? (e.filename.replace(/^https?:\/\/[^/]+/, '') + ':' + (e.lineno || 0)) : '';
        emit('error', [e.message || 'Uncaught script error'], src);
      });
      window.addEventListener('unhandledrejection', function(e) {
        emit('error', ['Unhandled Promise rejection:', fmt(e.reason)], '');
      });
    })();''';
    try {
      await wv.runJavaScript(script);
    } catch (_) {}
  }

  Future<void> _evalConsoleExpression(String rawCode) async {
    final expr = rawCode.trim();
    if (expr.isEmpty) return;
    _appendConsoleLog(
      BrowserConsoleEntry(
        level: ConsoleLogLevel.info,
        message: '> $expr',
        timestamp: DateTime.now(),
      ),
    );
    final wv = _webView;
    if (wv == null) {
      _appendConsoleLog(
        BrowserConsoleEntry(
          level: ConsoleLogLevel.warn,
          message: 'WebView runtime unavailable in headless mode.',
          timestamp: DateTime.now(),
        ),
      );
      return;
    }
    try {
      final result = await wv.runJavaScriptReturningResult(expr);
      _appendConsoleLog(
        BrowserConsoleEntry(
          level: ConsoleLogLevel.log,
          message: '< $result',
          timestamp: DateTime.now(),
        ),
      );
    } catch (e) {
      _appendConsoleLog(
        BrowserConsoleEntry(
          level: ConsoleLogLevel.error,
          message: '$e',
          timestamp: DateTime.now(),
        ),
      );
    }
  }

  Future<void> _toggleDesktopMode(bool desktop) async {
    final wv = _webView;
    if (wv == null) return;
    try {
      await wv.setUserAgent(desktop ? _desktopUserAgent : null);
      await wv.enableZoom(true);
      await _applyViewportWidth(desktop);
      await wv.reload();
    } catch (_) {}
  }

  Future<void> _applyViewportWidth(bool desktop) async {
    final wv = _webView;
    if (wv == null) return;
    final script = desktop
        ? '''(function(){
          var m = document.querySelector('meta[name="viewport"]');
          if(!m){m=document.createElement('meta');m.name='viewport';document.head.appendChild(m);}
          if(!m.hasAttribute('data-hippo-orig')){m.setAttribute('data-hippo-orig', m.content || '');}
          var vw = Math.min(window.innerWidth || 390, screen.width || 390);
          if(vw <= 0) vw = 390;
          var scale = Math.max(0.25, Math.min(1, vw / 1280));
          m.content = 'width=1280, initial-scale=' + scale.toFixed(3) + ', user-scalable=yes';
          if(window.innerWidth < 1024){
            document.documentElement.style.minWidth = '1280px';
          }
        })();'''
        : '''(function(){
          var m = document.querySelector('meta[name="viewport"]');
          if(m){
            var orig = m.getAttribute('data-hippo-orig');
            m.removeAttribute('data-hippo-orig');
            m.content = orig || 'width=device-width, initial-scale=1.0';
          }
          document.documentElement.style.minWidth = '';
        })();''';
    try {
      await wv.runJavaScript(script);
    } catch (_) {}
  }

  Future<void> _applyInspectorScript(bool enable) async {
    final wv = _webView;
    if (wv == null) return;
    final script = enable
        ? '''(function(){
          if(window.__hippoInspectorBound) { window.__hippoInspectorOn = true; return; }
          window.__hippoInspectorBound = true;
          window.__hippoInspectorOn = true;
          var box = document.createElement('div');
          box.id = '__hippo_inspect_box';
          box.style.cssText = 'position:fixed;pointer-events:none;border:2px solid #0f766e;background:rgba(15,118,110,0.12);z-index:2147483647;border-radius:4px;display:none;transition:all 80ms ease;';
          document.documentElement.appendChild(box);
          function cssPath(el){
            if(!el || el.nodeType !== 1) return '';
            if(el.id) return '#' + el.id;
            var parts = [];
            while(el && el.nodeType === 1 && parts.length < 4){
              var s = el.tagName.toLowerCase();
              if(el.classList && el.classList.length){
                s += '.' + Array.from(el.classList).slice(0,2).join('.');
              }
              parts.unshift(s);
              el = el.parentElement;
            }
            return parts.join(' > ');
          }
          document.addEventListener('click', function(e){
            if(!window.__hippoInspectorOn) return;
            e.preventDefault();
            e.stopPropagation();
            var el = e.target;
            if(!el || !el.getBoundingClientRect) return;
            var r = el.getBoundingClientRect();
            box.style.display = 'block';
            box.style.left = r.left + 'px';
            box.style.top = r.top + 'px';
            box.style.width = r.width + 'px';
            box.style.height = r.height + 'px';
            HippoInspector.postMessage(JSON.stringify({
              tag: el.tagName.toLowerCase(),
              id: el.id || '',
              selector: cssPath(el),
              text: (el.innerText || el.value || '').trim().slice(0, 160),
              width: Math.round(r.width),
              height: Math.round(r.height)
            }));
          }, true);
        })();'''
        : '''(function(){
          window.__hippoInspectorOn = false;
          var b = document.getElementById('__hippo_inspect_box');
          if(b) b.style.display = 'none';
        })();''';
    try {
      await wv.runJavaScript(script);
    } catch (_) {}
  }

  Future<Uint8List?> _capturePreviewPng() async {
    try {
      final ctx = _captureKey.currentContext;
      if (ctx == null) return null;
      final boundary = ctx.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return null;
      final image = await boundary.toImage(pixelRatio: 1.5);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      return byteData?.buffer.asUint8List();
    } catch (_) {
      return null;
    }
  }

  Future<void> _captureAndAttachScreenshot() async {
    if (_capturingScreenshot) return;
    setState(() => _capturingScreenshot = true);
    try {
      final png = await _capturePreviewPng();
      if (!mounted) return;
      if (png == null || png.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Load a page first to capture a screenshot.'),
          ),
        );
        return;
      }
      setState(() => _capturedScreenshot = png);
    } finally {
      if (mounted) setState(() => _capturingScreenshot = false);
    }
  }

  Future<void> _showConsoleSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _BrowserConsoleSheet(
        logs: _consoleLogs,
        revision: _consoleRevision,
        onClear: () {
          setState(() {
            _consoleLogs.clear();
            _consoleRevision.value++;
          });
        },
        onEval: _evalConsoleExpression,
        onFixEntry: (entry) {
          Navigator.of(ctx).pop();
          _fixCtrl.text = 'Fix this console error:\n${entry.formattedSummary}';
          unawaited(_submitCorrection(explicitLogs: [entry.formattedSummary]));
        },
      ),
    );
  }

  Future<void> _pickPortSheet() async {
    final c = widget.client;
    unawaited(c.loadPreviewPorts());
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _PortPickerSheet(
        client: c,
        fallbackPort: _bridge.targetPort,
        commonPorts: _commonPorts,
      ),
    );
  }

  Future<({bool isNew, String? conversationId})?> _pickSendTargetSheet() async {
    final c = widget.client;
    unawaited(c.loadConversations());
    return showModalBottomSheet<({bool isNew, String? conversationId})>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _SendTargetSheet(client: c),
    );
  }

  Future<void> _submitCorrection({List<String>? explicitLogs}) async {
    final text = _fixCtrl.text.trim();
    final png = _capturedScreenshot;
    if ((text.isEmpty && png == null) || _sendingFix) return;

    final target = await _pickSendTargetSheet();
    if (target == null || !mounted) return;

    setState(() => _sendingFix = true);
    try {
      final port = widget.client.selectedPreviewPort ?? _bridge.targetPort;
      final logs =
          explicitLogs ??
          (_attachConsoleErrors
              ? _consoleLogs
                    .where(
                      (e) =>
                          e.level == ConsoleLogLevel.error ||
                          e.level == ConsoleLogLevel.warn,
                    )
                    .map((e) => e.formattedSummary)
                    .toList()
              : const <String>[]);

      await widget.client.sendCorrectionPrompt(
        prompt: text,
        routeLabel: 'http://localhost:$port$_currentPath',
        selectedElement: _selectedElement,
        consoleLogs: logs,
        screenshotPng: png,
        newChat: target.isNew,
        targetConversationId: target.conversationId,
      );
      if (!mounted) return;
      _fixCtrl.clear();
      setState(() {
        _capturedScreenshot = null;
        _selectedElement = null;
        if (_inspectMode) {
          _inspectMode = false;
          unawaited(_applyInspectorScript(false));
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            target.isNew
                ? 'Sent to a new chat — preview auto-reloads when done.'
                : widget.client.isPromptBusy
                ? 'Sent correction to agent — preview auto-reloads when done.'
                : 'Queued correction for agent.',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _sendingFix = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    _bridge.isDarkTheme = theme.brightness == Brightness.dark;
    final c = widget.client;
    final activePort = c.selectedPreviewPort ?? _bridge.targetPort;

    return Column(
      children: [
        _buildHeaderChrome(theme, activePort),
        Divider(height: 1, color: theme.dividerColor),
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(
                child: _bridgeError != null
                    ? Center(
                        child: Padding(
                          padding: HippoSpacing.p24,
                          child: Text(
                            'Local preview bridge failed: $_bridgeError',
                            style: TextStyle(color: theme.colorScheme.error),
                          ),
                        ),
                      )
                    : (_webView == null || !_bridgeReady)
                    ? _buildEmptyOrHeadlessCanvas(theme, activePort)
                    : RepaintBoundary(
                        key: _captureKey,
                        child: WebViewWidget(controller: _webView!),
                      ),
              ),
              if (_inspectMode && _selectedElement == null)
                Positioned(
                  top: 12,
                  left: 16,
                  right: 16,
                  child: Center(
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary,
                          borderRadius: BorderRadius.circular(999),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.16),
                              blurRadius: 12,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.ads_click,
                              size: 15,
                              color: theme.colorScheme.onPrimary,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'Tap any element on page to inspect',
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: theme.colorScheme.onPrimary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        14,
                        0,
                        14,
                        _dockCollapsed ? 14 : 6,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_dockCollapsed) ...[
                            _FloatingPreviewAction(
                              key: const ValueKey('browser_dock_open_btn'),
                              icon: Icons.auto_awesome_outlined,
                              label: 'Ask AI',
                              selected: false,
                              onTap: () =>
                                  setState(() => _dockCollapsed = false),
                            ),
                            const SizedBox(width: 8),
                          ],
                          _FloatingPreviewAction(
                            key: const ValueKey('browser_inspect_chip'),
                            icon: _inspectMode
                                ? Icons.draw
                                : Icons.draw_outlined,
                            label: 'Inspect',
                            selected: _inspectMode,
                            onTap: () {
                              setState(() => _inspectMode = !_inspectMode);
                              unawaited(_applyInspectorScript(_inspectMode));
                            },
                          ),
                        ],
                      ),
                    ),
                    if (!_dockCollapsed) _buildCorrectionDock(theme, c),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildEmptyOrHeadlessCanvas(ThemeData theme, int activePort) {
    return Center(
      child: Padding(
        padding: HippoSpacing.p24,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                shape: BoxShape.circle,
                border: Border.all(color: theme.dividerColor),
              ),
              child: Icon(
                Icons.public_outlined,
                size: 28,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: HippoSpacing.s16),
            Text(
              'E2EE Localhost Browser',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: HippoSpacing.s8),
            Text(
              'Proxying localhost:$activePort$_currentPath over encrypted tunnel.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeaderChrome(ThemeData theme, int activePort) {
    final errCount = _errorCount;
    final warnCount = _warnCount;
    return Container(
      color: theme.scaffoldBackgroundColor,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Unified Safari/Arc-style omnibar with integrated progress edge
          Container(
            height: 44,
            decoration: BoxDecoration(
              color: theme.colorScheme.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: theme.dividerColor),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      InkWell(
                        key: const ValueKey('browser_port_chip'),
                        onTap: _pickPortSheet,
                        child: Container(
                          height: double.infinity,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.primary.withValues(
                              alpha: 0.10,
                            ),
                            border: Border(
                              right: BorderSide(color: theme.dividerColor),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.lock_outline,
                                size: 13,
                                color: theme.colorScheme.primary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                ':$activePort',
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: theme.colorScheme.primary,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              Icon(
                                Icons.expand_more,
                                size: 15,
                                color: theme.colorScheme.primary,
                              ),
                            ],
                          ),
                        ),
                      ),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          child: TextField(
                            controller: _pathCtrl,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 13,
                            ),
                            decoration: const InputDecoration(
                              isDense: true,
                              filled: false,
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              contentPadding: EdgeInsets.zero,
                              hintText: '/route',
                            ),
                            textInputAction: TextInputAction.go,
                            onSubmitted: _loadPath,
                          ),
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('browser_reload_btn'),
                        tooltip: 'Reload',
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 38,
                          minHeight: 40,
                        ),
                        icon: _loadingPage
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 19),
                        onPressed: () => _webView?.reload(),
                      ),
                      IconButton(
                        key: const ValueKey('browser_toolbar_toggle_btn'),
                        tooltip: _toolbarCollapsed
                            ? 'Show toolbar'
                            : 'Hide toolbar',
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 38,
                          minHeight: 40,
                        ),
                        icon: Icon(
                          _toolbarCollapsed
                              ? Icons.keyboard_arrow_down_rounded
                              : Icons.keyboard_arrow_up_rounded,
                          size: 20,
                        ),
                        onPressed: () => setState(
                          () => _toolbarCollapsed = !_toolbarCollapsed,
                        ),
                      ),
                    ],
                  ),
                ),
                if (_loadingPage) const LinearProgressIndicator(minHeight: 2),
              ],
            ),
          ),
          if (!_toolbarCollapsed) ...[
            const SizedBox(height: 8),
            // Balanced single-row DevTools action strip
            LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: constraints.maxWidth),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _NavPairButton(
                        canGoBack: _canGoBack,
                        canGoForward: _canGoForward,
                        onBack: () => _webView?.goBack(),
                        onForward: () => _webView?.goForward(),
                      ),
                      const SizedBox(width: 8),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _ToolPill(
                            key: const ValueKey('browser_console_btn'),
                            icon: Icons.terminal_rounded,
                            label: 'Console',
                            badgeText: errCount > 0
                                ? '$errCount'
                                : (warnCount > 0 ? '$warnCount' : null),
                            badgeColor: errCount > 0
                                ? theme.colorScheme.error
                                : (warnCount > 0
                                      ? const Color(0xFFD97706)
                                      : null),
                            onTap: _showConsoleSheet,
                          ),
                          const SizedBox(width: 8),
                          _ToolPill(
                            key: const ValueKey('browser_desktop_chip'),
                            icon: _desktopViewport
                                ? Icons.desktop_windows_outlined
                                : Icons.smartphone_outlined,
                            label: _desktopViewport ? 'Desktop' : 'Mobile',
                            selected: _desktopViewport,
                            onTap: () {
                              final next = !_desktopViewport;
                              setState(() => _desktopViewport = next);
                              unawaited(_toggleDesktopMode(next));
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCorrectionDock(ThemeData theme, HippoClient c) {
    final sel = _selectedElement;
    final errCount = _errorCount;
    return Container(
      color: Colors.transparent,
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListenableBuilder(
            listenable: c.chatNotifier,
            builder: (_, _) {
              if (!c.isPromptBusy) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Agent editing — preview auto-reloads when done',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            child: sel == null
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.primary.withValues(
                          alpha: 0.08,
                        ),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: theme.colorScheme.primary.withValues(
                            alpha: 0.25,
                          ),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.ads_click,
                            size: 14,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '${sel['selector']} (${sel['width']}×${sel['height']})',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.5,
                              ),
                            ),
                          ),
                          InkWell(
                            borderRadius: BorderRadius.circular(999),
                            onTap: () =>
                                setState(() => _selectedElement = null),
                            child: const Padding(
                              padding: EdgeInsets.all(2),
                              child: Icon(Icons.close, size: 16),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
          ),
          if (_capturedScreenshot != null) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.memory(
                        _capturedScreenshot!,
                        width: 60,
                        height: 60,
                        fit: BoxFit.cover,
                      ),
                    ),
                    Positioned(
                      top: -4,
                      right: -4,
                      child: InkWell(
                        key: const ValueKey('browser_screenshot_remove'),
                        onTap: () => setState(() => _capturedScreenshot = null),
                        child: Container(
                          padding: const EdgeInsets.all(2),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surface,
                            shape: BoxShape.circle,
                            border: Border.all(color: theme.dividerColor),
                          ),
                          child: const Icon(Icons.close_rounded, size: 14),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (errCount > 0)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  _MiniContextToggle(
                    icon: Icons.error_outline,
                    label: _attachConsoleErrors
                        ? 'Attach $errCount console ${errCount == 1 ? 'error' : 'errors'}'
                        : 'Console ignored',
                    active: _attachConsoleErrors,
                    activeColor: theme.colorScheme.error,
                    onTap: () => setState(
                      () => _attachConsoleErrors = !_attachConsoleErrors,
                    ),
                  ),
                ],
              ),
            ),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: HippoSpacing.s8,
              vertical: 6,
            ),
            decoration: BoxDecoration(
              color: theme.colorScheme.surface,
              borderRadius: BorderRadius.circular(26),
              border: Border.all(color: theme.dividerColor),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                IconButton(
                  key: const ValueKey('browser_screenshot_btn'),
                  tooltip: 'Capture screenshot',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 40,
                    minHeight: 40,
                  ),
                  onPressed: _capturingScreenshot
                      ? null
                      : _captureAndAttachScreenshot,
                  icon: _capturingScreenshot
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          _capturedScreenshot != null
                              ? Icons.add_a_photo
                              : Icons.add_a_photo_outlined,
                          size: 20,
                          color: _capturedScreenshot != null
                              ? theme.colorScheme.primary
                              : null,
                        ),
                ),
                Expanded(
                  child: TextField(
                    key: const ValueKey('browser_fix_input'),
                    controller: _fixCtrl,
                    minLines: 1,
                    maxLines: 5,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _submitCorrection(),
                    decoration: InputDecoration(
                      hintText: sel != null
                          ? 'Describe element change...'
                          : 'Tell AI what to change...',
                      hintMaxLines: 1,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      filled: false,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: HippoSpacing.s8,
                        vertical: 10,
                      ),
                    ),
                  ),
                ),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _fixCtrl,
                  builder: (_, val, _) {
                    final canSend =
                        !_sendingFix &&
                        (val.text.trim().isNotEmpty ||
                            _capturedScreenshot != null);
                    return IconButton.filled(
                      key: const ValueKey('browser_fix_send'),
                      tooltip: 'Send correction to AI',
                      onPressed: canSend ? () => _submitCorrection() : null,
                      icon: _sendingFix
                          ? SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: theme.colorScheme.onPrimary,
                              ),
                            )
                          : const Icon(Icons.arrow_upward_rounded, size: 20),
                    );
                  },
                ),
                IconButton(
                  key: const ValueKey('browser_dock_close_btn'),
                  tooltip: 'Hide AI drawer',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 36,
                    minHeight: 40,
                  ),
                  onPressed: () => setState(() => _dockCollapsed = true),
                  icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 22),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _NavPairButton extends StatelessWidget {
  final bool canGoBack;
  final bool canGoForward;
  final VoidCallback onBack;
  final VoidCallback onForward;

  const _NavPairButton({
    required this.canGoBack,
    required this.canGoForward,
    required this.onBack,
    required this.onForward,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      height: 36,
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: const BorderRadius.horizontal(
              left: Radius.circular(9),
            ),
            onTap: canGoBack ? onBack : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Icon(
                Icons.arrow_back_ios_new,
                size: 14,
                color: canGoBack
                    ? theme.colorScheme.onSurface
                    : theme.colorScheme.onSurface.withValues(alpha: 0.28),
              ),
            ),
          ),
          VerticalDivider(width: 1, thickness: 1, color: theme.dividerColor),
          InkWell(
            borderRadius: const BorderRadius.horizontal(
              right: Radius.circular(9),
            ),
            onTap: canGoForward ? onForward : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Icon(
                Icons.arrow_forward_ios,
                size: 14,
                color: canGoForward
                    ? theme.colorScheme.onSurface
                    : theme.colorScheme.onSurface.withValues(alpha: 0.28),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FloatingPreviewAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _FloatingPreviewAction({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bg = selected ? theme.colorScheme.primary : theme.colorScheme.surface;
    final fg = selected
        ? theme.colorScheme.onPrimary
        : theme.colorScheme.onSurface;
    return Material(
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: 0.25),
      color: bg,
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected ? theme.colorScheme.primary : theme.dividerColor,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 17, color: fg),
              const SizedBox(width: 6),
              Text(
                label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ToolPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final String? badgeText;
  final Color? badgeColor;
  final VoidCallback onTap;

  const _ToolPill({
    super.key,
    required this.icon,
    required this.label,
    this.selected = false,
    this.badgeText,
    this.badgeColor,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fg = selected
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurface;
    return Material(
      color: selected
          ? theme.colorScheme.primary.withValues(alpha: 0.12)
          : theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected
                  ? theme.colorScheme.primary.withValues(alpha: 0.45)
                  : theme.dividerColor,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: fg),
              const SizedBox(width: 6),
              Text(
                label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (badgeText != null) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: badgeColor ?? theme.colorScheme.primary,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    badgeText!,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: Colors.white,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniContextToggle extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final Color? activeColor;
  final VoidCallback onTap;

  const _MiniContextToggle({
    required this.icon,
    required this.label,
    required this.active,
    this.activeColor,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = activeColor ?? theme.colorScheme.primary;
    final fg = active
        ? accent
        : theme.colorScheme.onSurface.withValues(alpha: 0.6);
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: active ? accent.withValues(alpha: 0.08) : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: active ? accent.withValues(alpha: 0.35) : theme.dividerColor,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 5),
            Text(
              label,
              style: theme.textTheme.labelSmall?.copyWith(
                color: fg,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BrowserConsoleSheet extends StatefulWidget {
  final List<BrowserConsoleEntry> logs;
  final ValueNotifier<int> revision;
  final VoidCallback onClear;
  final Future<void> Function(String) onEval;
  final void Function(BrowserConsoleEntry) onFixEntry;

  const _BrowserConsoleSheet({
    required this.logs,
    required this.revision,
    required this.onClear,
    required this.onEval,
    required this.onFixEntry,
  });

  @override
  State<_BrowserConsoleSheet> createState() => _BrowserConsoleSheetState();
}

class _BrowserConsoleSheetState extends State<_BrowserConsoleSheet> {
  ConsoleLogLevel? _filter;
  final TextEditingController _evalCtrl = TextEditingController();

  @override
  void dispose() {
    _evalCtrl.dispose();
    super.dispose();
  }

  Future<void> _runEval() async {
    final code = _evalCtrl.text.trim();
    if (code.isEmpty) return;
    _evalCtrl.clear();
    await widget.onEval(code);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.revision,
      builder: (context, _) {
        final theme = Theme.of(context);
        final allLogs = widget.logs;
        final errCnt = allLogs
            .where((l) => l.level == ConsoleLogLevel.error)
            .length;
        final warnCnt = allLogs
            .where((l) => l.level == ConsoleLogLevel.warn)
            .length;
        final filtered =
            (_filter == null
                    ? allLogs
                    : allLogs.where((l) => l.level == _filter))
                .toList()
                .reversed
                .toList();

        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.62,
          minChildSize: 0.35,
          maxChildSize: 0.92,
          builder: (ctx, scrollCtrl) => Padding(
            padding: EdgeInsets.fromLTRB(
              HippoSpacing.s16,
              HippoSpacing.s8,
              HippoSpacing.s16,
              HippoSpacing.s16 + MediaQuery.of(ctx).viewInsets.bottom,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 12),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Row(
                  children: [
                    const Icon(Icons.terminal_rounded, size: 20),
                    const SizedBox(width: 8),
                    Text(
                      'Browser Console',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    if (allLogs.isNotEmpty)
                      TextButton.icon(
                        key: const ValueKey('console_copy_all_btn'),
                        icon: const Icon(Icons.copy_all_outlined, size: 17),
                        label: const Text('Copy'),
                        onPressed: () {
                          final dump = allLogs
                              .map((e) => e.formattedSummary)
                              .join('\n');
                          Clipboard.setData(ClipboardData(text: dump));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Copied console logs'),
                            ),
                          );
                        },
                      ),
                    IconButton(
                      key: const ValueKey('console_clear_btn'),
                      tooltip: 'Clear console',
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: allLogs.isEmpty ? null : widget.onClear,
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      ChoiceChip(
                        label: Text('All (${allLogs.length})'),
                        selected: _filter == null,
                        onSelected: (_) => setState(() => _filter = null),
                      ),
                      const SizedBox(width: 8),
                      ChoiceChip(
                        label: Text('Errors ($errCnt)'),
                        selected: _filter == ConsoleLogLevel.error,
                        onSelected: (_) =>
                            setState(() => _filter = ConsoleLogLevel.error),
                      ),
                      const SizedBox(width: 8),
                      ChoiceChip(
                        label: Text('Warnings ($warnCnt)'),
                        selected: _filter == ConsoleLogLevel.warn,
                        onSelected: (_) =>
                            setState(() => _filter = ConsoleLogLevel.warn),
                      ),
                      const SizedBox(width: 8),
                      ChoiceChip(
                        label: const Text('Logs'),
                        selected: _filter == ConsoleLogLevel.log,
                        onSelected: (_) =>
                            setState(() => _filter = ConsoleLogLevel.log),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: filtered.isEmpty
                      ? Center(
                          child: Text(
                            allLogs.isEmpty
                                ? 'No console output yet.\nRuntime logs and JS errors appear here.'
                                : 'No entries match this filter.',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurface.withValues(
                                alpha: 0.6,
                              ),
                            ),
                          ),
                        )
                      : ListView.separated(
                          controller: scrollCtrl,
                          itemCount: filtered.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 8),
                          itemBuilder: (_, i) {
                            final item = filtered[i];
                            final isErr = item.level == ConsoleLogLevel.error;
                            final isWarn = item.level == ConsoleLogLevel.warn;
                            final accent = isErr
                                ? theme.colorScheme.error
                                : isWarn
                                ? const Color(0xFFD97706)
                                : theme.colorScheme.onSurface;
                            return Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: isErr || isWarn
                                    ? accent.withValues(alpha: 0.08)
                                    : theme.colorScheme.surface,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: isErr || isWarn
                                      ? accent.withValues(alpha: 0.35)
                                      : theme.dividerColor,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        item.level.name.toUpperCase(),
                                        style: theme.textTheme.labelSmall
                                            ?.copyWith(
                                              color: accent,
                                              fontWeight: FontWeight.w700,
                                            ),
                                      ),
                                      if (item.source != null &&
                                          item.source!.isNotEmpty) ...[
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            item.source!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.labelSmall
                                                ?.copyWith(
                                                  fontFamily: 'monospace',
                                                  color: theme
                                                      .colorScheme
                                                      .onSurface
                                                      .withValues(alpha: 0.55),
                                                ),
                                          ),
                                        ),
                                      ] else
                                        const Spacer(),
                                      Text(
                                        '${item.timestamp.hour.toString().padLeft(2, '0')}:${item.timestamp.minute.toString().padLeft(2, '0')}:${item.timestamp.second.toString().padLeft(2, '0')}',
                                        style: theme.textTheme.labelSmall
                                            ?.copyWith(
                                              fontFamily: 'monospace',
                                              color: theme.colorScheme.onSurface
                                                  .withValues(alpha: 0.5),
                                            ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  SelectableText(
                                    item.message,
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: 12,
                                      height: 1.4,
                                      color: theme.colorScheme.onSurface,
                                    ),
                                  ),
                                  if (isErr || isWarn) ...[
                                    const SizedBox(height: 8),
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton.icon(
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                        ),
                                        onPressed: () =>
                                            widget.onFixEntry(item),
                                        icon: const Icon(
                                          Icons.auto_fix_high,
                                          size: 15,
                                        ),
                                        label: const Text('Ask AI to fix'),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            );
                          },
                        ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('console_eval_input'),
                        controller: _evalCtrl,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12.5,
                        ),
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _runEval(),
                        decoration: const InputDecoration(
                          isDense: true,
                          prefixText: '> ',
                          hintText: 'Evaluate JS expression...',
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 11,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey('console_eval_run'),
                      onPressed: _runEval,
                      child: const Text('Run'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Modal bottom sheet for selecting or entering a workstation preview port.
class _PortPickerSheet extends StatefulWidget {
  final HippoClient client;
  final int fallbackPort;
  final List<int> commonPorts;

  const _PortPickerSheet({
    required this.client,
    required this.fallbackPort,
    required this.commonPorts,
  });

  @override
  State<_PortPickerSheet> createState() => _PortPickerSheetState();
}

class _PortPickerSheetState extends State<_PortPickerSheet> {
  late final TextEditingController _portCtrl;

  @override
  void initState() {
    super.initState();
    _portCtrl = TextEditingController(
      text: '${widget.client.selectedPreviewPort ?? widget.fallbackPort}',
    );
  }

  @override
  void dispose() {
    _portCtrl.dispose();
    super.dispose();
  }

  void _selectAndClose(int port) {
    widget.client.selectPreviewPort(port);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.client;
    return ListenableBuilder(
      listenable: c.browserNotifier,
      builder: (ctx, _) {
        final theme = Theme.of(ctx);
        final discovered = c.previewPorts;
        final activePort = c.selectedPreviewPort ?? widget.fallbackPort;
        return SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              HippoSpacing.s16,
              HippoSpacing.s16,
              HippoSpacing.s16,
              HippoSpacing.s16 + MediaQuery.of(ctx).viewInsets.bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: HippoSpacing.s16),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Row(
                  children: [
                    Text(
                      'Workstation Preview Port',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Refresh active ports',
                      icon: c.previewPortsLoading
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh),
                      onPressed: () => c.loadPreviewPorts(),
                    ),
                  ],
                ),
                Text(
                  'Tunneled end-to-end over ChaCha20-Poly1305 to 127.0.0.1 only.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                  ),
                ),
                const SizedBox(height: HippoSpacing.s16),
                if (discovered.isNotEmpty) ...[
                  Text(
                    'DETECTED DEV SERVERS',
                    style: theme.textTheme.labelSmall?.copyWith(
                      letterSpacing: 0.6,
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.55,
                      ),
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 200),
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final p in discovered)
                          ListTile(
                            dense: true,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                            leading: const Icon(Icons.lan_outlined, size: 18),
                            title: Text(p.label),
                            trailing: activePort == p.port
                                ? Icon(
                                    Icons.check,
                                    size: 18,
                                    color: theme.colorScheme.primary,
                                  )
                                : null,
                            onTap: () => _selectAndClose(p.port),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s8),
                ],
                Wrap(
                  spacing: HippoSpacing.s8,
                  runSpacing: HippoSpacing.s8,
                  children: [
                    for (final p in widget.commonPorts)
                      ChoiceChip(
                        label: Text(':$p'),
                        selected: activePort == p,
                        onSelected: (_) => _selectAndClose(p),
                      ),
                  ],
                ),
                const SizedBox(height: HippoSpacing.s16),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _portCtrl,
                        keyboardType: TextInputType.number,
                        inputFormatters: [
                          FilteringTextInputFormatter.digitsOnly,
                        ],
                        decoration: const InputDecoration(
                          labelText: 'Custom localhost port',
                          hintText: '5173',
                        ),
                      ),
                    ),
                    const SizedBox(width: HippoSpacing.s8),
                    FilledButton(
                      onPressed: () {
                        final parsed = int.tryParse(_portCtrl.text.trim());
                        if (parsed != null && parsed >= 1 && parsed <= 65535) {
                          _selectAndClose(parsed);
                        }
                      },
                      child: const Text('Connect'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Modal bottom sheet allowing the user to send browser feedback to a new chat
/// or an existing chat session.
class _SendTargetSheet extends StatelessWidget {
  final HippoClient client;

  const _SendTargetSheet({required this.client});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: client.chatPickerNotifier,
      builder: (ctx, _) {
        final theme = Theme.of(ctx);
        final convs = client.orderedConversations;
        return SafeArea(
          child: Padding(
            padding: HippoSpacing.p16,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: HippoSpacing.s16),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Text(
                  'Send to Chat',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Choose a previous session or start a fresh chat.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurface.withValues(alpha: 0.65),
                  ),
                ),
                const SizedBox(height: HippoSpacing.s16),
                ListTile(
                  key: const ValueKey('browser_send_new_chat'),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: BorderSide(
                      color: theme.colorScheme.primary.withValues(alpha: 0.35),
                    ),
                  ),
                  tileColor: theme.colorScheme.primary.withValues(alpha: 0.08),
                  leading: Icon(
                    Icons.add_comment_outlined,
                    color: theme.colorScheme.primary,
                  ),
                  title: Text(
                    'Create New Chat',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  subtitle: const Text(
                    'Start a new session with this feedback',
                  ),
                  onTap: () => Navigator.of(
                    ctx,
                  ).pop((isNew: true, conversationId: null)),
                ),
                if (convs.isNotEmpty) ...[
                  const SizedBox(height: HippoSpacing.s16),
                  Text(
                    'PREVIOUS SESSIONS',
                    style: theme.textTheme.labelSmall?.copyWith(
                      letterSpacing: 0.6,
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.55,
                      ),
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 280),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: convs.length,
                      separatorBuilder: (_, _) =>
                          Divider(height: 1, color: theme.dividerColor),
                      itemBuilder: (_, idx) {
                        final conv = convs[idx];
                        final isCurrent =
                            client.activeConversationId == conv.id;
                        return ListTile(
                          key: ValueKey('browser_send_session_${conv.id}'),
                          dense: true,
                          leading: AdapterLogo(
                            adapterId: conv.adapter,
                            size: 24,
                          ),
                          title: Text(
                            conv.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${conv.adapter} • ${conv.messageCount} ${conv.messageCount == 1 ? 'turn' : 'turns'}',
                          ),
                          trailing: isCurrent
                              ? Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.primary.withValues(
                                      alpha: 0.12,
                                    ),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    'Current',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: theme.colorScheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                )
                              : null,
                          onTap: () => Navigator.of(
                            ctx,
                          ).pop((isNew: false, conversationId: conv.id)),
                        );
                      },
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
