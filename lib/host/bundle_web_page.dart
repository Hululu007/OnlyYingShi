/// In-app WebView for bundle pages: the source config center
/// (`http://127.0.0.1:<port>/`, pan QR login lives there) and
/// `openInternalWebview` targets.
///
/// Windows has no webview_flutter implementation, so it falls back to
/// showing the URL as selectable text — loopback config-center URLs
/// open fine in the system browser on the same machine.
library;

import 'dart:convert' show base64Decode, jsonDecode, jsonEncode;
import 'dart:io' show Platform, Process;
import 'dart:ui' show ImageFilter;

import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../core/models/site_config.dart';
import '../core/player/danmaku.dart';
import '../core/sources/source_manager.dart';
import '../core/utils/http_client.dart';
import '../ui/theme/cupo_theme.dart';
import 'bundle_host_graft.dart';
import 'pan_providers.dart';

class BundleWebPage extends StatefulWidget {
  const BundleWebPage({
    super.key,
    required this.url,
    required this.title,
    this.onClosed,
    this.embedded = false,
    this.onCommentRequest,
    this.pageScript,
  });

  final String url;
  final String title;

  /// Fired when the page is popped (config-center pan credential
  /// sync-back hooks here).
  final VoidCallback? onClosed;
  final bool embedded;
  final ValueChanged<String>? onCommentRequest;

  /// JS injected after each page load (LogVar manual-match deep
  /// link). The script must guard itself against re-running.
  final String? pageScript;

  // v1.4.9 root-cause fix: the config center was forcibly replaced
  // by our native QR page on Mac because this gate assumed
  // webview_flutter has no macOS implementation. That is outdated:
  // webview_flutter_wkwebview (locked 3.27.x) ships a macOS plugin
  // (already in macos GeneratedPluginRegistrant) and Info.plist
  // already allows arbitrary loads, so Mac embeds the bundle's own
  // config-center page UNMODIFIED, exactly like Android/iOS. The
  // native page is now only the fallback for bundles that serve no
  // config website at all (only-config scheme, every route
  // definitively 404/405). Windows/Linux have no WebView, so an
  // original-page URL there is handed to the system browser
  // unmodified instead of being replaced (v1.4.11).
  static bool get supportsEmbeddedWebView =>
      !kIsWeb &&
      (Platform.isAndroid || Platform.isIOS || Platform.isMacOS);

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
          ..addJavaScriptChannel('OnlyDanmu', onMessageReceived: (m) { final u=m.message.trim(); if (widget.onCommentRequest != null && DanmakuSources.isCommentUrl(u)) { widget.onCommentRequest!(u); } })
      ..setNavigationDelegate(
            NavigationDelegate(
              onNavigationRequest: (request) { if (widget.onCommentRequest != null && DanmakuSources.isCommentUrl(request.url)) { widget.onCommentRequest!(request.url); return NavigationDecision.prevent; } return NavigationDecision.navigate; },
          onPageStarted: (_) {
                if (mounted) setState(() => _loading = true);
              },
              onPageFinished: (_) {
                if (mounted) setState(() => _loading = false);
            _injectCommentHook();
            final pageScript = widget.pageScript;
            if (pageScript != null && pageScript.isNotEmpty) {
              _controller?.runJavaScript(pageScript);
            }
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
        // v1.4.12 root-cause fix: NEVER call setBackgroundColor on
        // macOS. webview_flutter_wkwebview 3.27.x throws
        // UnimplementedError('backgroundColor is not implemented on
        // macOS') SYNCHRONOUSLY (setOpaque/scrollView evaluated
        // inside Future.wait), so the old cascade threw, the catch
        // nulled the controller, and Mac fell back to the
        // "用系统浏览器打开" page instead of embedding the bundle's
        // original config-center page. Background color is cosmetic:
        // apply it only where implemented, in its own try, so it
        // can never kill the embedded page again.
        if (!Platform.isMacOS) {
          try {
            _controller!.setBackgroundColor(CupoColors.canvas);
          } catch (_) {}
        }
        } catch (e) {
          _controller = null;
          _error = '$e';
        }
      }
    }
  }

  @override
  void dispose() {
    widget.onClosed?.call();
    super.dispose();
  }

  Future<void> _injectCommentHook() async {
    if (widget.onCommentRequest == null || _controller == null) return;
    try { await _controller!.runJavaScript('''
(function(){if(window.__onlyDanmuHook)return;window.__onlyDanmuHook=true;function report(u){try{var a=new URL(u,location.href);if(a.pathname.toLowerCase().indexOf('/comment/')>=0)OnlyDanmu.postMessage(a.href);}catch(e){}}var of=window.fetch;if(of)window.fetch=function(i){try{report(typeof i==='string'?i:i.url);}catch(e){}return of.apply(this,arguments);};var oo=XMLHttpRequest.prototype.open;XMLHttpRequest.prototype.open=function(m,u){try{report(u);}catch(e){}return oo.apply(this,arguments);};document.addEventListener('click',function(ev){var a=ev.target&&ev.target.closest?ev.target.closest('a[href]'):null;if(a)report(a.href);},true);})();'''); } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: CupoColors.canvas,
      appBar: widget.embedded ? null : AppBar(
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
                  Text(
                    _error.isNotEmpty
                        ? '内嵌网页打开失败：$_error\n可复制下面的地址到浏览器打开：'
                        : '当前平台暂不支持内嵌网页，请复制下面的地址到浏览器打开：',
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
    this.focusProviderId,
    this.sourceManager,
  });

  final BundleHostGraft graft;
  final int port;
  final VoidCallback? onClosed;
  final String? focusProviderId;

  /// v1.4.9: when present (home/settings config-center entry), the
  /// page is the complete native config center — 网盘登录 + 站源管理
  /// + 源信息/配置导入导出 — not only the pan QR cards. Desktop has
  /// no embedded WebView for the bundle's own config SPA, so this
  /// native page covers the same jobs with the shell's persisted
  /// site overrides (no dual state with 站源管理).
  final SourceManager? sourceManager;

  @override
  State<BundleConfigCenterPage> createState() =>
      _BundleConfigCenterPageState();
}

class _BundleConfigCenterPageState extends State<BundleConfigCenterPage> {
  final Map<String, String> _qrImages = {};
  final Map<String, TextEditingController> _pasteControllers = {};
  final _siteSearchController = TextEditingController();
  final _importController = TextEditingController();
  String _busyId = '';
  String _status = '';
  int _section = 0; // 0 网盘登录 1 站源管理 2 弹幕服务 3 源信息与导入导出

  @override
  void initState() {
    super.initState();
    final focus = panProviderById(widget.focusProviderId ?? '');
    if (focus != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _loadQr(focus);
      });
    }
  }

  @override
  void dispose() {
    for (final c in _pasteControllers.values) {
      c.dispose();
    }
    _siteSearchController.dispose();
    _importController.dispose();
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

  Widget _providerCard(PanProvider provider) {
    final busy = _busyId == provider.id;
    final qr = _qrImages[provider.id];
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xE61B1116), Color(0xE60C0D12)]),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: CupoColors.red.withValues(alpha: 0.28)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Container(width: 36, height: 36, decoration: BoxDecoration(color: CupoColors.red.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(11), border: Border.all(color: CupoColors.red.withValues(alpha: 0.35))), child: const Icon(Icons.cloud_outlined, color: CupoColors.red, size: 19)),
              const SizedBox(width: 10),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(provider.name, style: const TextStyle(color: CupoColors.textPrimary, fontSize: 15.5, fontWeight: FontWeight.w800)),
                if (provider.hint.isNotEmpty) Text(provider.hint, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: CupoColors.textMuted, fontSize: 11.5)),
              ])),
              if (busy) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: CupoColors.red)),
            ]),
            const SizedBox(height: 14),
            if (qr != null) ...[
              Center(child: Container(padding: const EdgeInsets.all(10), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18), border: Border.all(color: CupoColors.red, width: 2)), child: _qrImage(qr))),
              const SizedBox(height: 8),
              const Center(child: Text('用对应网盘 App 扫码确认', style: TextStyle(color: CupoColors.textSecondary, fontSize: 12))),
              const SizedBox(height: 12),
            ],
            Wrap(spacing: 10, runSpacing: 8, children: [
              if (provider.qrEndpoint != null)
                FilledButton.icon(style: FilledButton.styleFrom(backgroundColor: CupoColors.red, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999))), onPressed: busy ? null : () => _loadQr(provider), icon: const Icon(Icons.qr_code_2_rounded, size: 17), label: Text(qr == null ? '获取扫码二维码' : '刷新二维码')),
              if (provider.qrEndpoint != null)
                OutlinedButton.icon(style: OutlinedButton.styleFrom(foregroundColor: CupoColors.textPrimary, side: BorderSide(color: CupoColors.red.withValues(alpha: 0.55)), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999))), onPressed: busy ? null : () => _confirmScanned(provider), icon: const Icon(Icons.check_circle_outline_rounded, size: 17), label: const Text('扫码后点我')),
            ]),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(child: TextField(controller: _pasteControllers.putIfAbsent(provider.id, TextEditingController.new), obscureText: true, style: const TextStyle(color: CupoColors.textPrimary, fontSize: 13), decoration: InputDecoration(hintText: '或粘贴 ${provider.field} 入库', hintStyle: const TextStyle(color: CupoColors.textMuted, fontSize: 12.5), filled: true, fillColor: Colors.black.withValues(alpha: 0.35), isDense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11), enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: CupoColors.hairline)), focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: CupoColors.red))))),
              const SizedBox(width: 10),
              OutlinedButton(style: OutlinedButton.styleFrom(foregroundColor: CupoColors.red, side: BorderSide(color: CupoColors.red.withValues(alpha: 0.55)), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999))), onPressed: busy ? null : () => _savePasted(provider), child: const Text('入库')),
            ]),
          ]),
        ),
      ),
    );
  }

  // --- v1.4.9 complete config center sections -------------------------

  Widget _sectionChips() {
    const labels = ['网盘登录', '站源管理', '弹幕服务', '源信息与导入导出'];
    return Wrap(spacing: 10, runSpacing: 8, children: [
      for (var i = 0; i < labels.length; i++)
        ChoiceChip(
          key: ValueKey('config_center_section_$i'),
          label: Text(labels[i]),
          selected: _section == i,
          selectedColor: CupoColors.red,
          backgroundColor: CupoColors.surfaceElevated,
          labelStyle: TextStyle(
              color: _section == i
                  ? Colors.white
                  : CupoColors.textSecondary,
              fontWeight: FontWeight.w700),
          onSelected: (_) => setState(() => _section = i),
        ),
    ]);
  }

  Future<void> _moveSite(SiteConfig site, int delta) async {
    final manager = widget.sourceManager!;
    final sites = List<SiteConfig>.from(manager.sites);
    final index = sites.indexWhere((e) => e.key == site.key);
    final target = index + delta;
    if (index < 0 || target < 0 || target >= sites.length) return;
    final moved = sites.removeAt(index);
    sites.insert(target, moved);
    await manager.reorderSites(sites);
    if (mounted) setState(() {});
  }

  Widget _siteSection() {
    final manager = widget.sourceManager!;
    final query = _siteSearchController.text.trim();
    final sites = manager.sites
        .where((e) => query.isEmpty || e.name.contains(query) || e.key.contains(query))
        .toList();
    final enabledCount = manager.sites.where((e) => e.enabled).length;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('共 ${manager.sites.length} 个站源 · 已启用 $enabledCount 个。开关与排序与设置「站源管理」共用同一份配置，刷新订阅后保留。',
          style: const TextStyle(color: CupoColors.textSecondary, fontSize: 12.5, height: 1.5)),
      const SizedBox(height: 12),
      TextField(
        key: const ValueKey('config_center_site_search'),
        controller: _siteSearchController,
        onChanged: (_) => setState(() {}),
        style: const TextStyle(color: CupoColors.textPrimary, fontSize: 13),
        decoration: InputDecoration(
          hintText: '搜索站源名称',
          hintStyle: const TextStyle(color: CupoColors.textMuted, fontSize: 12.5),
          prefixIcon: const Icon(Icons.search_rounded, color: CupoColors.textMuted, size: 19),
          filled: true,
          fillColor: Colors.black.withValues(alpha: 0.35),
          isDense: true,
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: CupoColors.hairline)),
          focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: CupoColors.red)),
        ),
      ),
      const SizedBox(height: 12),
      if (sites.isEmpty)
        const Text('没有匹配的站源', style: TextStyle(color: CupoColors.textMuted, fontSize: 13)),
      for (final site in sites)
        Container(
          key: ValueKey('config_center_site_${site.key}'),
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: CupoColors.surfaceGlass,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: site.enabled ? CupoColors.red.withValues(alpha: 0.25) : CupoColors.hairline),
          ),
          child: Row(children: [
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(site.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: site.enabled ? CupoColors.textPrimary : CupoColors.textMuted, fontSize: 14, fontWeight: FontWeight.w700)),
              Text(site.isInfoSite ? '资讯站' : (site.isContentSite ? '内容站' : '系统站'),
                  style: const TextStyle(color: CupoColors.textMuted, fontSize: 11.5)),
            ])),
            IconButton(
              tooltip: '上移',
              icon: const Icon(Icons.keyboard_arrow_up_rounded, color: CupoColors.textSecondary),
              onPressed: query.isNotEmpty ? null : () => _moveSite(site, -1),
            ),
            IconButton(
              tooltip: '下移',
              icon: const Icon(Icons.keyboard_arrow_down_rounded, color: CupoColors.textSecondary),
              onPressed: query.isNotEmpty ? null : () => _moveSite(site, 1),
            ),
            Switch(
              value: site.enabled,
              activeThumbColor: Colors.white,
              activeTrackColor: CupoColors.red,
              onChanged: (v) async {
                await manager.setSiteEnabled(site.key, v);
                if (mounted) setState(() {});
              },
            ),
          ]),
        ),
    ]);
  }

  String _exportConfigJson() {
    final manager = widget.sourceManager!;
    return jsonEncode({
      'onlyYingshiConfig': 1,
      'sites': [
        for (final site in manager.sites)
          {'key': site.key, 'name': site.name, 'enabled': site.enabled, 'order': site.order},
      ],
    });
  }

  Future<void> _importConfigJson() async {
    final manager = widget.sourceManager!;
    try {
      final decoded = jsonDecode(_importController.text.trim());
      final list = decoded is Map ? decoded['sites'] : null;
      if (list is! List) throw const FormatException('格式不对');
      final byKey = {for (final e in list.whereType<Map>()) '${e['key']}': e};
      var applied = 0;
      for (final site in manager.sites) {
        final entry = byKey[site.key];
        if (entry == null) continue;
        final enabled = entry['enabled'];
        if (enabled is bool && enabled != site.enabled) {
          await manager.setSiteEnabled(site.key, enabled);
          applied++;
        }
      }
      final ordered = List<SiteConfig>.from(manager.sites)
        ..sort((a, b) {
          final oa = (byKey[a.key]?['order'] as num?)?.toInt() ?? a.order;
          final ob = (byKey[b.key]?['order'] as num?)?.toInt() ?? b.order;
          return oa.compareTo(ob);
        });
      await manager.reorderSites(ordered);
      if (mounted) {
        setState(() => _status = '配置导入完成：应用 $applied 处开关，排序已同步');
      }
    } catch (_) {
      if (mounted) setState(() => _status = '导入失败：请粘贴本页导出的配置 JSON');
    }
  }


  Widget _danmuSection() {
    final manager = widget.sourceManager!;
    final storage = manager.storage;
    final settings = storage.isInitialized ? storage.danmakuSettings : null;
    final bundleDanmu = manager.sites
        .where((e) => e.danmuSearchUrl.trim().isNotEmpty)
        .toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('猫源自带弹幕会随播放自动加载；自定义弹幕 API 在这里启停，添加/编辑在设置「弹幕服务」。',
          style: TextStyle(color: CupoColors.textSecondary, fontSize: 12.5, height: 1.5)),
      const SizedBox(height: 14),
      const Text('猫源自带弹幕', style: TextStyle(color: CupoColors.textPrimary, fontSize: 15, fontWeight: FontWeight.w800)),
      const SizedBox(height: 8),
      if (bundleDanmu.isEmpty)
        const Text('当前猫源未声明自带弹幕服务', style: TextStyle(color: CupoColors.textMuted, fontSize: 13)),
      for (final site in bundleDanmu)
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(color: CupoColors.surfaceGlass, borderRadius: BorderRadius.circular(14), border: Border.all(color: CupoColors.red.withValues(alpha: 0.25))),
          child: Row(children: [
            const Icon(Icons.subtitles_rounded, color: CupoColors.red, size: 19),
            const SizedBox(width: 10),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(site.name, style: const TextStyle(color: CupoColors.textPrimary, fontSize: 14, fontWeight: FontWeight.w700)),
              Text(HttpClient.maskUserInfoForDisplay(site.danmuSearchUrl), maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: CupoColors.textMuted, fontSize: 11.5)),
            ])),
            const Text('自动加载', style: TextStyle(color: CupoColors.red, fontSize: 12, fontWeight: FontWeight.w700)),
          ]),
        ),
      const SizedBox(height: 14),
      const Text('自定义弹幕 API', style: TextStyle(color: CupoColors.textPrimary, fontSize: 15, fontWeight: FontWeight.w800)),
      const SizedBox(height: 8),
      if (settings == null || settings.customApis.isEmpty)
        const Text('还没有添加自定义弹幕 API', style: TextStyle(color: CupoColors.textMuted, fontSize: 13)),
      if (settings != null)
        for (var i = 0; i < settings.customApis.length; i++)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(color: CupoColors.surfaceGlass, borderRadius: BorderRadius.circular(14), border: Border.all(color: CupoColors.hairline)),
            child: Row(children: [
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(settings.customApis[i].displayName, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: CupoColors.textPrimary, fontSize: 14, fontWeight: FontWeight.w700)),
                Text(HttpClient.maskUserInfoForDisplay(settings.customApis[i].url), maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: CupoColors.textMuted, fontSize: 11.5)),
              ])),
              Switch(
                value: settings.customApis[i].enabled,
                activeThumbColor: Colors.white,
                activeTrackColor: CupoColors.red,
                onChanged: (v) async {
                  final apis = List.of(settings.customApis);
                  apis[i] = apis[i].copyWith(enabled: v);
                  await storage.setDanmakuSettings(settings.copyWith(customApis: apis));
                  if (mounted) setState(() {});
                },
              ),
            ]),
          ),
    ]);
  }

  Widget _infoSection() {
    final manager = widget.sourceManager!;
    final enabledCount = manager.sites.where((e) => e.enabled).length;
    Widget row(String label, String value) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: [
            SizedBox(width: 110, child: Text(label, style: const TextStyle(color: CupoColors.textMuted, fontSize: 12.5))),
            Expanded(child: Text(value, style: const TextStyle(color: CupoColors.textPrimary, fontSize: 13))),
          ]),
        );
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: CupoColors.surfaceGlass, borderRadius: BorderRadius.circular(16), border: Border.all(color: CupoColors.hairline)),
        child: Column(children: [
          row('猫源服务端口', '${widget.port}'),
          row('站源总数', '${manager.sites.length}（启用 $enabledCount）'),
          row('当前站源', manager.activeSite?.name ?? '未选择'),
          row('订阅地址', HttpClient.maskUserInfoForDisplay(manager.activeBundleUrl ?? '本地包 / 未导入')),
        ]),
      ),
      const SizedBox(height: 14),
      Wrap(spacing: 10, runSpacing: 8, children: [
        FilledButton.icon(
          style: FilledButton.styleFrom(backgroundColor: CupoColors.red, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999))),
          onPressed: () async {
            setState(() => _status = '正在检查猫源更新…');
            final updated = await manager.checkCatSourceUpdate();
            if (mounted) setState(() => _status = updated ? '猫源已更新到作者最新版' : '已是最新，或暂时无法检查');
          },
          icon: const Icon(Icons.system_update_alt_rounded, size: 17),
          label: const Text('检查猫源更新'),
        ),
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(foregroundColor: CupoColors.textPrimary, side: BorderSide(color: CupoColors.red.withValues(alpha: 0.55)), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999))),
          onPressed: () async {
            setState(() => _status = '正在重新加载首页…');
            await manager.loadHome(forceRefresh: true);
            if (mounted) setState(() => _status = '首页已重新加载');
          },
          icon: const Icon(Icons.refresh_rounded, size: 17),
          label: const Text('重新加载首页'),
        ),
      ]),
      const SizedBox(height: 20),
      const Text('配置导入导出', style: TextStyle(color: CupoColors.textPrimary, fontSize: 15, fontWeight: FontWeight.w800)),
      const SizedBox(height: 6),
      const Text('导出站源开关与排序（不含任何网盘凭据），可粘贴到另一台设备导入。',
          style: TextStyle(color: CupoColors.textSecondary, fontSize: 12.5, height: 1.5)),
      const SizedBox(height: 12),
      Wrap(spacing: 10, children: [
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(foregroundColor: CupoColors.red, side: BorderSide(color: CupoColors.red.withValues(alpha: 0.55)), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999))),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: _exportConfigJson()));
            if (mounted) setState(() => _status = '配置 JSON 已复制到剪贴板');
          },
          icon: const Icon(Icons.copy_rounded, size: 17),
          label: const Text('复制导出配置'),
        ),
      ]),
      const SizedBox(height: 12),
      TextField(
        key: const ValueKey('config_center_import_field'),
        controller: _importController,
        maxLines: 4,
        style: const TextStyle(color: CupoColors.textPrimary, fontSize: 12.5),
        decoration: InputDecoration(
          hintText: '粘贴导出的配置 JSON 后点导入',
          hintStyle: const TextStyle(color: CupoColors.textMuted, fontSize: 12.5),
          filled: true,
          fillColor: Colors.black.withValues(alpha: 0.35),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: CupoColors.hairline)),
          focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: CupoColors.red)),
        ),
      ),
      const SizedBox(height: 10),
      FilledButton(
        style: FilledButton.styleFrom(backgroundColor: CupoColors.red, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999))),
        onPressed: _importConfigJson,
        child: const Text('导入配置'),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final complete = widget.sourceManager != null && widget.focusProviderId == null;
    return Scaffold(
      backgroundColor: CupoColors.canvas,
      appBar: AppBar(backgroundColor: const Color(0xFF07080A), foregroundColor: CupoColors.textPrimary, title: Text(complete ? '源配置中心' : '源配置中心 · 网盘扫码', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
      body: LayoutBuilder(builder: (context, constraints) {
        final wide = constraints.maxWidth >= 900;
        final cardWidth = wide ? (constraints.maxWidth - 32 - 14) / 2 : constraints.maxWidth - 32;
        return ListView(padding: const EdgeInsets.all(16), children: [
          Container(padding: const EdgeInsets.all(16), decoration: BoxDecoration(gradient: const LinearGradient(colors: [Color(0xFF2A0D12), Color(0xFF0C0D12)]), borderRadius: BorderRadius.circular(20), border: Border.all(color: CupoColors.red.withValues(alpha: 0.3))), child: Row(children: [
            const Icon(Icons.tune_rounded, color: CupoColors.red, size: 28),
            const SizedBox(width: 12),
            Expanded(child: Text(complete ? '完整配置：网盘登录、站源管理、弹幕服务、源信息与导入导出四标签都在这里，Mac 内嵌打开不跳浏览器。凭据只保存在本机。' : '内置扫码登录：用对应网盘 App 扫码，确认后点「扫码后点我」入库。凭据只保存在本机。', style: const TextStyle(color: CupoColors.textSecondary, height: 1.55, fontSize: 13))),
          ])),
          if (complete) ...[
            const SizedBox(height: 14),
            _sectionChips(),
          ],
          if (_status.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10), decoration: BoxDecoration(color: CupoColors.red.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(999), border: Border.all(color: CupoColors.red.withValues(alpha: 0.4))), child: Text(_status, style: const TextStyle(color: CupoColors.textPrimary, fontSize: 12.5, fontWeight: FontWeight.w700))),
          ],
          const SizedBox(height: 14),
          if (!complete || _section == 0)
            Wrap(spacing: 14, runSpacing: 14, children: [
              for (final provider in kPanProviders.where((p) => widget.focusProviderId == null || p.id == widget.focusProviderId)) SizedBox(width: widget.focusProviderId == null ? cardWidth : constraints.maxWidth - 32, child: _providerCard(provider)),
            ])
          else if (_section == 1)
            _siteSection()
          else if (_section == 2)
            _danmuSection()
          else
            _infoSection(),
        ]);
      }),
    );
  }
}
