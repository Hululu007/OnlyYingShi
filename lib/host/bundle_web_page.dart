/// In-app WebView for bundle pages: the source config center
/// (`http://127.0.0.1:<port>/`, pan QR login lives there) and
/// `openInternalWebview` targets.
///
/// Windows has no webview_flutter implementation, so it falls back to
/// showing the URL as selectable text — loopback config-center URLs
/// open fine in the system browser on the same machine.
library;

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../ui/theme/cupo_theme.dart';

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

  static bool get supportsEmbeddedWebView =>
      kIsWeb || !(Platform.isWindows || Platform.isLinux);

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
