/// In-app WebView for bundle pages: the source config center
/// (`http://127.0.0.1:<port>/`, pan QR login lives there) and
/// `openInternalWebview` targets.
///
/// Windows has no webview_flutter implementation, so it falls back to
/// showing the URL as selectable text — loopback config-center URLs
/// open fine in the system browser on the same machine.
library;

import 'dart:convert' show base64Decode;
import 'dart:io' show Platform, Process;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../ui/theme/cupo_theme.dart';
import 'bundle_host_graft.dart';
import 'pan_providers.dart';

class BundleWebPage extends StatefulWidget {
  const BundleWebPage({
    super.key,
    required this.url,
    required this.title,
    this.onClosed,
  });

  final String url;
  final String title;

  /// Fired when the page is popped (config-center pan credential
  /// sync-back hooks here).
  final VoidCallback? onClosed;

  // webview_flutter has NO macOS/Windows/Linux implementation:
  // constructing WebViewController there throws and the whole window
  // fell to the red ErrorWidget (danmaku search page on Mac, several
  // versions). Only Android/iOS embed; desktop shows the URL fallback.
  static bool get supportsEmbeddedWebView =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  @override
  State<BundleWebPage> createState() => _BundleWebPageState();
}

class _BundleWebPageState extends State<BundleWebPage> {
  WebViewController? _controller;
  bool _loading = true;
  String _error = '';

  @override
  void initState() {
    super.initState();
    if (BundleWebPage.supportsEmbeddedWebView) {
      final uri = Uri.tryParse(widget.url);
      if (uri != null) {
        try {
        _controller = WebViewController()
          ..setJavaScriptMode(JavaScriptMode.unrestricted)
          ..setBackgroundColor(CupoColors.canvas)
          ..setNavigationDelegate(
            NavigationDelegate(
              onPageStarted: (_) {
                if (mounted) setState(() => _loading = true);
              },
              onPageFinished: (_) {
                if (mounted) setState(() => _loading = false);
              },
              onWebResourceError: (error) {
                if (mounted && error.isForMainFrame != false) {
                  setState(() {
                    _loading = false;
                    _error = error.description;
                  });
                }
              },
            ),
          )
          ..loadRequest(uri);
        } catch (_) { _controller = null; }
      }
    }
  }

  @override
  void dispose() {
    widget.onClosed?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: CupoColors.canvas,
      appBar: AppBar(
        backgroundColor: CupoColors.surface,
        foregroundColor: CupoColors.textPrimary,
        title: Text(widget.title, style: const TextStyle(fontSize: 16)),
        actions: [
          if (_controller != null)
            IconButton(
              icon: const Icon(Icons.refresh_rounded),
              tooltip: '刷新',
              onPressed: () => _controller!.reload(),
            ),
        ],
      ),
      body: _controller == null
          ? Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '当前平台暂不支持内嵌网页，请复制下面的地址到浏览器打开：',
                    style: TextStyle(
                      color: CupoColors.textSecondary,
                      height: 1.7,
                    ),
                  ),
                  const SizedBox(height: 12),
                  SelectableText(
                    widget.url,
                    style: const TextStyle(
                      color: CupoColors.textPrimary,
                      height: 1.7,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Wrap(spacing: 10, children: [
                    FilledButton.icon(
                      onPressed: () async {
                        final cmd = Platform.isMacOS
                            ? 'open'
                            : Platform.isWindows
                                ? 'explorer'
                                : 'xdg-open';
                        await Process.run(cmd, [widget.url]);
                      },
                      icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                      label: const Text('用系统浏览器打开'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => Clipboard.setData(
                          ClipboardData(text: widget.url)),
                      icon: const Icon(Icons.copy_rounded, size: 16),
                      label: const Text('复制地址'),
                    ),
                  ]),
                ],
              ),
            )
          : Stack(
              children: [
                WebViewWidget(controller: _controller!),
                if (_loading)
                  const LinearProgressIndicator(
                    color: CupoColors.red,
                    backgroundColor: Colors.transparent,
                  ),
                if (_error.isNotEmpty)
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: 16,
                    child: Material(
                      color: CupoColors.surfaceElevated,
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Text(
                          '页面加载失败：$_error\n请确认猫源服务仍在运行后刷新。',
                          style: const TextStyle(
                            color: CupoColors.textSecondary,
                            height: 1.5,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}

/// Native config-center fallback for bundles that serve no config
/// web page (root route 404): pan QR login straight against the
/// bundle's documented `/website/<provider>/qrcode` endpoints, plus
/// paste-credential入库. Never shows the bundle's raw 404.
class BundleConfigCenterPage extends StatefulWidget {
  const BundleConfigCenterPage({
    super.key,
    required this.graft,
    required this.port,
    this.onClosed,
  });

  final BundleHostGraft graft;
  final int port;
  final VoidCallback? onClosed;

  @override
  State<BundleConfigCenterPage> createState() =>
      _BundleConfigCenterPageState();
}

class _BundleConfigCenterPageState extends State<BundleConfigCenterPage> {
  final Map<String, String> _qrImages = {};
  final Map<String, TextEditingController> _pasteControllers = {};
  String _busyId = '';
  String _status = '';

  @override
  void dispose() {
    for (final c in _pasteControllers.values) {
      c.dispose();
    }
    widget.onClosed?.call();
    super.dispose();
  }

  Future<void> _loadQr(PanProvider provider) async {
    setState(() {
      _busyId = provider.id;
      _status = '';
    });
    final image = await widget.graft.fetchPanQrImage(widget.port, provider);
    if (!mounted) return;
    setState(() {
      _busyId = '';
      if (image != null) {
        _qrImages[provider.id] = image;
      } else {
        _status = '${provider.name}：该源未提供扫码登录，可粘贴 Cookie 入库';
      }
    });
  }

  Future<void> _confirmScanned(PanProvider provider) async {
    setState(() => _busyId = provider.id);
    final ok = await widget.graft.syncPanCredentialFromBundle(
      widget.port,
      provider,
    );
    if (!mounted) return;
    setState(() {
      _busyId = '';
      _status = ok
          ? '${provider.name} 已登录入库'
          : '${provider.name} 尚未检测到登录，请扫码确认后再点';
    });
  }

  Future<void> _savePasted(PanProvider provider) async {
    final value = _pasteControllers[provider.id]?.text ?? '';
    if (value.trim().isEmpty) return;
    setState(() => _busyId = provider.id);
    final ok = await widget.graft.savePanCredential(
      widget.port,
      provider,
      value,
    );
    if (!mounted) return;
    setState(() {
      _busyId = '';
      _status = ok ? '${provider.name} 已入库' : '${provider.name} 入库失败，该源可能不支持';
      if (ok) _pasteControllers[provider.id]?.clear();
    });
  }

  Widget _qrImage(String source) {
    if (source.startsWith('data:image')) {
      final comma = source.indexOf(',');
      if (comma > 0) {
        try {
          return Image.memory(
            base64Decode(source.substring(comma + 1)),
            width: 220,
            height: 220,
            fit: BoxFit.contain,
          );
        } catch (_) {}
      }
    }
    return Image.network(source, width: 220, height: 220, fit: BoxFit.contain);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: CupoColors.canvas,
      appBar: AppBar(
        backgroundColor: CupoColors.surface,
        foregroundColor: CupoColors.textPrimary,
        title: const Text('源配置中心', style: TextStyle(fontSize: 16)),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            '该猫源未自带配置网页，已切换为内置扫码登录：用对应网盘 App 扫码，确认后点「扫码后点我」入库。',
            style: TextStyle(color: CupoColors.textSecondary, height: 1.6),
          ),
          if (_status.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              _status,
              style: const TextStyle(color: CupoColors.gold, height: 1.5),
            ),
          ],
          const SizedBox(height: 16),
          for (final provider in kPanProviders)
            Card(
              color: CupoColors.surface,
              margin: const EdgeInsets.only(bottom: 12),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      provider.name,
                      style: const TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (provider.hint.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          provider.hint,
                          style: const TextStyle(
                            color: CupoColors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    const SizedBox(height: 10),
                    if (_qrImages[provider.id] != null) ...[
                      Center(child: _qrImage(_qrImages[provider.id]!)),
                      const SizedBox(height: 10),
                    ],
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        if (provider.qrEndpoint != null)
                          FilledButton(
                            onPressed: _busyId == provider.id
                                ? null
                                : () => _loadQr(provider),
                            child: Text(
                              _qrImages[provider.id] == null
                                  ? '获取扫码二维码'
                                  : '刷新二维码',
                            ),
                          ),
                        if (provider.qrEndpoint != null)
                          OutlinedButton(
                            onPressed: _busyId == provider.id
                                ? null
                                : () => _confirmScanned(provider),
                            child: const Text('扫码后点我'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _pasteControllers.putIfAbsent(
                              provider.id,
                              TextEditingController.new,
                            ),
                            obscureText: true,
                            style: const TextStyle(
                              color: CupoColors.textPrimary,
                            ),
                            decoration: InputDecoration(
                              hintText: '或粘贴 ${provider.field} 入库',
                              hintStyle: const TextStyle(
                                color: CupoColors.textMuted,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        OutlinedButton(
                          onPressed: _busyId == provider.id
                              ? null
                              : () => _savePasted(provider),
                          child: const Text('入库'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
