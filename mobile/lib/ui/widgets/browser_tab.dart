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

/// E2EE localhost browser preview tab with port discovery, DOM inspection,
/// screenshot capture, and direct AI correction prompt dispatch.
class BrowserTab extends StatefulWidget {
  final HippoClient client;

  const BrowserTab({super.key, required this.client});

  @override
  State<BrowserTab> createState() => _BrowserTabState();
}

class _BrowserTabState extends State<BrowserTab> {
  static const _commonPorts = <int>[3000, 5173, 8080, 4321, 8000, 4200];

  late final LocalPreviewServer _bridge;
  WebViewController? _webView;
  final TextEditingController _pathCtrl = TextEditingController(text: '/');
  final TextEditingController _fixCtrl = TextEditingController();
  final GlobalKey _captureKey = GlobalKey();

  bool _bridgeReady = false;
  String? _bridgeError;
  bool _loadingPage = false;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _inspectMode = false;
  bool _desktopViewport = false;
  bool _attachScreenshot = true;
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
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageStarted: (url) {
              if (!mounted) return;
              _syncPathFromUrl(url);
              setState(() => _loadingPage = true);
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
              // Strict origin isolation: allow only our local E2EE bridge origin.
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
    unawaited(_bridge.stop());
    super.dispose();
  }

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

  Future<void> _applyViewportWidth(bool desktop) async {
    final wv = _webView;
    if (wv == null) return;
    final script = desktop
        ? '''(function(){
          var m = document.querySelector('meta[name="viewport"]');
          if(!m){m=document.createElement('meta');m.name='viewport';document.head.appendChild(m);}
          m.setAttribute('data-hippo-orig', m.content || '');
          m.content = 'width=1280, initial-scale=0.35';
        })();'''
        : '''(function(){
          var m = document.querySelector('meta[name="viewport"]');
          if(m){
            var orig = m.getAttribute('data-hippo-orig');
            m.content = orig || 'width=device-width, initial-scale=1.0';
          }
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

  Future<void> _pickPortSheet() async {
    final c = widget.client;
    unawaited(c.loadPreviewPorts());
    final portCtrl = TextEditingController(
      text: '${c.selectedPreviewPort ?? _bridge.targetPort}',
    );
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => ListenableBuilder(
        listenable: c.browserNotifier,
        builder: (ctx, _) {
          final theme = Theme.of(ctx);
          final discovered = c.previewPorts;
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
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh),
                        onPressed: () => c.loadPreviewPorts(),
                      ),
                    ],
                  ),
                  Text(
                    'Proxied end-to-end over ChaCha20-Poly1305 to 127.0.0.1 only.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(
                        alpha: 0.65,
                      ),
                    ),
                  ),
                  const SizedBox(height: HippoSpacing.s16),
                  if (discovered.isNotEmpty) ...[
                    Text(
                      'DETECTED PORTS',
                      style: theme.textTheme.labelSmall?.copyWith(
                        letterSpacing: 0.6,
                        color: theme.colorScheme.onSurface.withValues(
                          alpha: 0.55,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 200),
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final p in discovered)
                            ListTile(
                              dense: true,
                              leading: const Icon(Icons.lan_outlined, size: 18),
                              title: Text(p.label),
                              trailing:
                                  (c.selectedPreviewPort ??
                                          _bridge.targetPort) ==
                                      p.port
                                  ? const Icon(Icons.check, size: 18)
                                  : null,
                              onTap: () {
                                c.selectPreviewPort(p.port);
                                Navigator.of(ctx).pop();
                              },
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: HippoSpacing.s8),
                  ],
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final p in _commonPorts)
                        ChoiceChip(
                          label: Text(':$p'),
                          selected:
                              (c.selectedPreviewPort ?? _bridge.targetPort) ==
                              p,
                          onSelected: (_) {
                            c.selectPreviewPort(p);
                            Navigator.of(ctx).pop();
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: HippoSpacing.s16),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: portCtrl,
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
                          final parsed = int.tryParse(portCtrl.text.trim());
                          if (parsed != null &&
                              parsed >= 1 &&
                              parsed <= 65535) {
                            c.selectPreviewPort(parsed);
                            Navigator.of(ctx).pop();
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
      ),
    );
    portCtrl.dispose();
  }

  Future<void> _submitCorrection() async {
    final text = _fixCtrl.text.trim();
    if (text.isEmpty || _sendingFix) return;
    setState(() => _sendingFix = true);
    try {
      final png = _attachScreenshot ? await _capturePreviewPng() : null;
      final port = widget.client.selectedPreviewPort ?? _bridge.targetPort;
      await widget.client.sendCorrectionPrompt(
        prompt: text,
        routeLabel: 'http://localhost:$port$_currentPath',
        selectedElement: _selectedElement,
        screenshotPng: png,
      );
      if (!mounted) return;
      _fixCtrl.clear();
      setState(() {
        _selectedElement = null;
        if (_inspectMode) {
          _inspectMode = false;
          unawaited(_applyInspectorScript(false));
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            widget.client.isPromptBusy
                ? 'Sent correction to agent — preview will auto-reload on finish.'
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
    final c = widget.client;
    final activePort = c.selectedPreviewPort ?? _bridge.targetPort;

    return Column(
      children: [
        _buildTopBar(theme, c, activePort),
        if (_loadingPage)
          const LinearProgressIndicator(minHeight: 2)
        else
          Divider(height: 1, color: theme.dividerColor),
        Expanded(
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
              ? Center(
                  child: Padding(
                    padding: HippoSpacing.p24,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.public_outlined,
                          size: 36,
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.6,
                          ),
                        ),
                        const SizedBox(height: HippoSpacing.s16),
                        Text(
                          'E2EE Localhost Browser',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: HippoSpacing.s8),
                        Text(
                          'Proxying localhost:$activePort$_currentPath over encrypted tunnel.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.65,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : RepaintBoundary(
                  key: _captureKey,
                  child: WebViewWidget(controller: _webView!),
                ),
        ),
        _buildCorrectionBar(theme, c),
      ],
    );
  }

  Widget _buildTopBar(ThemeData theme, HippoClient c, int activePort) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      color: theme.colorScheme.surface,
      child: Column(
        children: [
          Row(
            children: [
              InkWell(
                key: const ValueKey('browser_port_chip'),
                borderRadius: BorderRadius.circular(999),
                onTap: _pickPortSheet,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: theme.colorScheme.primary.withValues(alpha: 0.35),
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
              const SizedBox(width: 8),
              Expanded(
                child: Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: theme.scaffoldBackgroundColor,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: theme.dividerColor),
                  ),
                  alignment: Alignment.centerLeft,
                  child: TextField(
                    controller: _pathCtrl,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.5,
                    ),
                    decoration: const InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.zero,
                      hintText: '/route',
                    ),
                    textInputAction: TextInputAction.go,
                    onSubmitted: _loadPath,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Back',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.arrow_back_ios_new, size: 16),
                onPressed: _canGoBack ? () => _webView?.goBack() : null,
              ),
              IconButton(
                tooltip: 'Forward',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.arrow_forward_ios, size: 16),
                onPressed: _canGoForward ? () => _webView?.goForward() : null,
              ),
              IconButton(
                key: const ValueKey('browser_reload_btn'),
                tooltip: 'Reload',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.refresh, size: 19),
                onPressed: () => _webView?.reload(),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              FilterChip(
                key: const ValueKey('browser_inspect_chip'),
                visualDensity: VisualDensity.compact,
                avatar: const Icon(Icons.ads_click, size: 15),
                label: const Text('Inspect'),
                selected: _inspectMode,
                onSelected: (v) {
                  setState(() => _inspectMode = v);
                  unawaited(_applyInspectorScript(v));
                },
              ),
              const SizedBox(width: 6),
              FilterChip(
                key: const ValueKey('browser_desktop_chip'),
                visualDensity: VisualDensity.compact,
                avatar: Icon(
                  _desktopViewport ? Icons.desktop_windows : Icons.smartphone,
                  size: 15,
                ),
                label: Text(_desktopViewport ? 'Desktop' : 'Mobile'),
                selected: _desktopViewport,
                onSelected: (v) {
                  setState(() => _desktopViewport = v);
                  unawaited(_applyViewportWidth(v));
                },
              ),
              const Spacer(),
              ListenableBuilder(
                listenable: c.chatNotifier,
                builder: (_, _) {
                  if (!c.isPromptBusy) return const SizedBox.shrink();
                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primary.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 10,
                          height: 10,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: theme.colorScheme.primary,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Agent editing',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCorrectionBar(ThemeData theme, HippoClient c) {
    final sel = _selectedElement;
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(top: BorderSide(color: theme.dividerColor)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (sel != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: theme.colorScheme.primary.withValues(alpha: 0.25),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.code,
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
                      onTap: () => setState(() => _selectedElement = null),
                      child: const Icon(Icons.close, size: 16),
                    ),
                  ],
                ),
              ),
            ),
          Row(
            children: [
              IconButton(
                tooltip: _attachScreenshot
                    ? 'Screenshot attached (tap to disable)'
                    : 'Attach preview screenshot',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  _attachScreenshot
                      ? Icons.add_a_photo
                      : Icons.add_a_photo_outlined,
                  size: 20,
                  color: _attachScreenshot
                      ? theme.colorScheme.primary
                      : theme.colorScheme.onSurface.withValues(alpha: 0.6),
                ),
                onPressed: () =>
                    setState(() => _attachScreenshot = !_attachScreenshot),
              ),
              Expanded(
                child: TextField(
                  key: const ValueKey('browser_fix_input'),
                  controller: _fixCtrl,
                  minLines: 1,
                  maxLines: 3,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _submitCorrection(),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: sel != null
                        ? 'Describe fix for selected element...'
                        : 'Tell AI what to change on this page...',
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(22),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              IconButton.filled(
                key: const ValueKey('browser_fix_send'),
                tooltip: 'Send correction to AI',
                onPressed: _sendingFix ? null : _submitCorrection,
                icon: _sendingFix
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.arrow_upward_rounded, size: 19),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
