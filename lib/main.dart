/// Only影视 — 只做猫源的五端极简影院播放器。0 内置源，内容来自用户
/// 自己导入的猫源整包（本地 Node 运行）。界面学 CupO-X：黑曜石画布、
/// 毛玻璃左栏/磨砂底栏、剧照舞台羽化、海报墙、频道胶囊、沉浸详情、
/// 聚合搜索。无源时只显示导入引导，不用假数据冒充真实内容。
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'host/cat_client.dart';
import 'host/node_host.dart';
import 'host/source_manager.dart';
import 'models.dart';
import 'player/player_page.dart';

const kVersion = '1.0.6';
const kObsidian = Color(0xFF0A0B0E);
const kAccent = Color(0xFFE50914);

/// Poster anti-hotlink headers: many CDNs 403 without Referer/UA.
Map<String, String> posterHeaders(String url) {
  final u = Uri.tryParse(url);
  return {
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36',
    if (u != null && u.host.isNotEmpty) 'Referer': '${u.scheme}://${u.host}/',
  };
}

/// Phone 3 columns, small tablet 4, wide by max extent.
SliverGridDelegate posterGridDelegate(BuildContext context) {
  final w = MediaQuery.sizeOf(context).width;
  if (w < 600) {
    return const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 16,
        crossAxisSpacing: 12,
        childAspectRatio: 0.58);
  }
  return const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 170,
      mainAxisSpacing: 20,
      crossAxisSpacing: 16,
      childAspectRatio: 0.62);
}

/// Error with technical detail collapsed by default: scrollable,
/// selectable, copyable; never fills the screen on first show.
class ErrorDetail extends StatelessWidget {
  const ErrorDetail({super.key, required this.error});
  final String error;
  @override
  Widget build(BuildContext context) {
    final idx = error.indexOf('技术详情：');
    final hint = idx < 0 ? error : error.substring(0, idx).trim();
    final detail = idx < 0 ? '' : error.substring(idx + 5).trim();
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Text(hint,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white70, height: 1.6)),
      if (detail.isNotEmpty)
        ExpansionTile(
          title: const Text('技术详情', style: TextStyle(fontSize: 13)),
          tilePadding: EdgeInsets.zero,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: SingleChildScrollView(
                  child: SelectableText(detail,
                      style: const TextStyle(
                          fontSize: 12, color: Colors.white54))),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('复制详情'),
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: detail)),
              ),
            ),
          ],
        ),
    ]);
  }
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const OnlyApp());
}

class OnlyApp extends StatelessWidget {
  const OnlyApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Only影视',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          brightness: Brightness.dark,
          scaffoldBackgroundColor: kObsidian,
          colorScheme: const ColorScheme.dark(
              primary: kAccent, surface: Color(0xFF14161C)),
          focusColor: kAccent.withValues(alpha: 0.28),
          hoverColor: Colors.white.withValues(alpha: 0.08),
          useMaterial3: true,
        ),
        home: const ShellPage(),
      );
}

class SourceRuntime {
  SourceRuntime(this.config, this.host, this.client, this.sites);
  final SourceConfig config;
  final NodeHost host;
  final CatClient client;
  final List<CatSite> sites;
}

class ShellPage extends StatefulWidget {
  const ShellPage({super.key});
  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  final _manager = SourceManager();
  int _tab = 0;
  bool _loading = true;
  bool _starting = false;
  String? _error;
  SourceRuntime? _runtime;
  NodeHost? _host; // single host for the app lifetime: creating a fresh
  // host per attempt orphaned the native :node process on failure.

  static const _tabs = [
    (Icons.home_outlined, '首页'),
    (Icons.search, '搜索'),
    (Icons.video_library_outlined, '片库'),
    (Icons.settings_input_component_outlined, '配置'),
    (Icons.settings_outlined, '设置'),
  ];

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      await _manager.load();
    } catch (e) {
      _error = '配置加载失败：$e';
    }
    if (mounted) setState(() => _loading = false);
    final first = _manager.sources.where((s) => s.enabled).firstOrNull;
    if (first != null) unawaited(_startSource(first));
  }

  Future<NodeHost> _makeHost() async {
    final existing = _host;
    if (existing != null) return existing;
    if (Platform.isAndroid || Platform.isIOS) {
      return _host = MethodChannelNodeHost(
          const MethodChannel('com.onlyyingshi.only_yingshi/node'));
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final bundled =
        Platform.isWindows ? '$exeDir\\node\\node.exe' : '$exeDir/node/node';
    final nodeBinary = Platform.environment['ONLY_NODE_BINARY'] ??
        (File(bundled).existsSync() ? bundled : 'node');
    final root = await _manager.root();
    final runner = File('${root.path}/host_runner.js');
    await runner.writeAsString(
        await rootBundle.loadString('assets/host/host_runner.js'),
        flush: true);
    return _host =
        DesktopNodeHost(nodeBinary: nodeBinary, hostRunnerPath: runner.path);
  }

  Future<void> _startSource(SourceConfig config) async {
    if (_starting) return;
    setState(() {
      _starting = true;
      _error = null;
    });
    NodeHost? host;
    try {
      final sameSource = _runtime?.config.id == config.id;
      if (!sameSource) {
        await _runtime?.host.stop();
        _runtime?.client.close();
        if (mounted) setState(() => _runtime = null);
      }
      host = await _makeHost();
      final dataDir = await _manager.dataDir(config.id);
      // Embedded Node on Android has no system CA store path, so a
      // bundle fetching https (guide-shell payload, remote config)
      // fails TLS verification. Ship a CA bundle into the data dir;
      // native/desktop hosts point NODE_EXTRA_CA_CERTS at it.
      try {
        await File('$dataDir/ca-certificates.crt').writeAsString(
            await rootBundle.loadString('assets/host/ca-certificates.crt'),
            flush: true);
      } catch (_) {}
      final port = await host.start(
        bundlePath: await _manager.bundlePath(config.id),
        dataDir: dataDir,
      );
      final client = CatClient(port, logFilePath: '$dataDir/node.log');
      // Stale-port recovery: if the :node process died/restarted on a
      // new port, old pages get refused; restart source once and hand
      // the client the new port instead of erroring forever.
      final hostFinal = host;
      client.onDead = () async {
        await hostFinal.stop();
        final newPort = await hostFinal.start(
            bundlePath: await _manager.bundlePath(config.id),
            dataDir: dataDir);
        client.port = newPort;
        final freshSites = await client.sites();
        if (mounted) {
          setState(() =>
              _runtime = SourceRuntime(config, hostFinal, client, freshSites));
        }
        return newPort;
      };
      final sites = await client.sites();
      if (mounted) {
        setState(() => _runtime = SourceRuntime(config, host!, client, sites));
      }
    } catch (e) {
      // Failure cleanup so retry starts from a clean state.
      try {
        await host?.stop();
      } catch (_) {}
      if (mounted) {
        setState(() {
          _runtime = null;
          _error = _friendlyStartError(e);
        });
      }
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  /// Stop the running source if it is [sourceId] (before delete/disable,
  /// so its data dir is never deleted under a live Node process).
  Future<void> _stopRunningSource(String sourceId) async {
    if (_runtime?.config.id != sourceId) return;
    await _runtime?.host.stop();
    _runtime?.client.close();
    if (mounted) setState(() => _runtime = null);
  }

  String _friendlyStartError(Object e) {
    final detail = '$e';
    final String hint;
    if (detail.contains('NODE_TIMEOUT')) {
      hint = '源启动超时，可能是源较慢或已失效，请重试；反复超时请换一个源。';
    } else if (detail.contains('NODE_PROCESS_DIED')) {
      hint = '源进程已退出，请重试；反复退出可能是源与当前版本不兼容。';
    } else if (detail.contains('NODE_SUPERSEDED') ||
        detail.contains('NODE_STOPPED')) {
      hint = '启动已被新的操作取代，请重新点启动。';
    } else {
      hint = '源启动失败，请重试；若反复失败，检查源地址是否有效，或换一个源试试。';
    }
    return '$hint\n技术详情：$detail';
  }

  @override
  void dispose() {
    _runtime?.host.stop();
    _runtime?.client.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 840;
    final pages = [
      HomePage(
          manager: _manager,
          runtime: _runtime,
          starting: _starting,
          error: _error,
          onImportTap: () => setState(() => _tab = 3),
          onStartSource: _startSource),
      SearchPage(manager: _manager, runtime: _runtime),
      LibraryPage(manager: _manager),
      ConfigPage(
          manager: _manager,
          runtime: _runtime,
          onStartSource: _startSource,
          onStopRunningSource: _stopRunningSource,
          onChanged: () => setState(() {})),
      const SettingsPage(),
    ];
    final body = _loading
        ? const Center(child: CircularProgressIndicator())
        : IndexedStack(index: _tab, children: pages);
    if (wide) {
      return Scaffold(
          body: Row(children: [
        _GlassRail(
            tabs: _tabs, index: _tab, onTap: (i) => setState(() => _tab = i)),
        Expanded(child: body),
      ]));
    }
    return Scaffold(
      body: body,
      bottomNavigationBar: _GlassBottomBar(
          tabs: _tabs, index: _tab, onTap: (i) => setState(() => _tab = i)),
    );
  }
}

class _GlassRail extends StatelessWidget {
  const _GlassRail(
      {required this.tabs, required this.index, required this.onTap});
  final List<(IconData, String)> tabs;
  final int index;
  final ValueChanged<int> onTap;
  @override
  Widget build(BuildContext context) => ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: Container(
            width: 208,
            color: Colors.white.withValues(alpha: 0.04),
            padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 14),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(left: 10, bottom: 28),
                    child: Text('Only影视',
                        style: TextStyle(
                            fontSize: 24, fontWeight: FontWeight.w800)),
                  ),
                  for (var i = 0; i < tabs.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Material(
                        color: i == index
                            ? kAccent.withValues(alpha: 0.16)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(14),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          focusColor: kAccent.withValues(alpha: 0.28),
                          autofocus: i == index,
                          onTap: () => onTap(i),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 13),
                            child: Row(children: [
                              Icon(tabs[i].$1,
                                  size: 21,
                                  color: i == index
                                      ? Colors.white
                                      : Colors.white70),
                              const SizedBox(width: 12),
                              Text(tabs[i].$2,
                                  style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: i == index
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: i == index
                                          ? Colors.white
                                          : Colors.white70)),
                            ]),
                          ),
                        ),
                      ),
                    ),
                  const Spacer(),
                  const Padding(
                    padding: EdgeInsets.only(left: 10),
                    child: Text('0 内置源 · v$kVersion',
                        style:
                            TextStyle(color: Colors.white38, fontSize: 12)),
                  ),
                ]),
          ),
        ),
      );
}

class _GlassBottomBar extends StatelessWidget {
  const _GlassBottomBar(
      {required this.tabs, required this.index, required this.onTap});
  final List<(IconData, String)> tabs;
  final int index;
  final ValueChanged<int> onTap;
  @override
  Widget build(BuildContext context) => ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: Container(
            color: Colors.white.withValues(alpha: 0.05),
            child: SafeArea(
              top: false,
              child: Row(children: [
                for (var i = 0; i < tabs.length; i++)
                  Expanded(
                    child: InkWell(
                      focusColor: kAccent.withValues(alpha: 0.28),
                      onTap: () => onTap(i),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Icon(tabs[i].$1,
                              size: 22,
                              color: i == index ? kAccent : Colors.white70),
                          const SizedBox(height: 2),
                          Text(tabs[i].$2,
                              style: TextStyle(
                                  fontSize: 11,
                                  color: i == index
                                      ? Colors.white
                                      : Colors.white60)),
                        ]),
                      ),
                    ),
                  ),
              ]),
            ),
          ),
        ),
      );
}

/// 剧照舞台：右上剧照向左/下羽化融入黑曜石画布。
class StageBackdrop extends StatelessWidget {
  const StageBackdrop({super.key, this.imageUrl, required this.child});
  final String? imageUrl;
  final Widget child;
  @override
  Widget build(BuildContext context) => Stack(children: [
        if (imageUrl != null && imageUrl!.isNotEmpty)
          Positioned(
            top: 0,
            right: 0,
            width: MediaQuery.sizeOf(context).width * 0.72,
            height: 300,
            child: ShaderMask(
              shaderCallback: (rect) => const LinearGradient(
                begin: Alignment.centerRight,
                end: Alignment.centerLeft,
                colors: [Colors.black, Colors.transparent],
                stops: [0.45, 1],
              ).createShader(rect),
              blendMode: BlendMode.dstIn,
              child: ShaderMask(
                shaderCallback: (rect) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.black, Colors.transparent],
                  stops: [0.55, 1],
                ).createShader(rect),
                blendMode: BlendMode.dstIn,
                child: Opacity(
                  opacity: 0.55,
                  child: Image.network(imageUrl!,
                      fit: BoxFit.cover,
                      headers: posterHeaders(imageUrl!),
                      errorBuilder: (_, _, _) => const SizedBox.shrink()),
                ),
              ),
            ),
          ),
        child,
      ]);
}

class PosterCard extends StatefulWidget {
  const PosterCard({super.key, required this.item, required this.onTap, this.siteName});
  final VodItem item;
  final String? siteName;
  final VoidCallback onTap;
  @override
  State<PosterCard> createState() => _PosterCardState();
}

class _PosterCardState extends State<PosterCard> {
  bool _focused = false;
  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    return Focus(
      onFocusChange: (v) => setState(() => _focused = v),
      child: AnimatedScale(
        scale: _focused ? 1.045 : 1,
        duration: const Duration(milliseconds: 140),
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(12),
          focusColor: Colors.transparent,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                      color: _focused ? kAccent : Colors.transparent,
                      width: 2.5),
                  boxShadow: _focused
                      ? [
                          BoxShadow(
                              color: kAccent.withValues(alpha: 0.35),
                              blurRadius: 18)
                        ]
                      : null,
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    width: double.infinity,
                    color: const Color(0xFF1B1E26),
                    child: item.pic != null && item.pic!.isNotEmpty
                        ? Image.network(item.pic!,
                            fit: BoxFit.cover,
                            headers: posterHeaders(item.pic!),
                            errorBuilder: (_, _, _) => const Center(
                                child: Icon(Icons.movie_outlined,
                                    color: Colors.white24, size: 36)))
                        : const Center(
                            child: Icon(Icons.movie_outlined,
                                color: Colors.white24, size: 36)),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(item.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 14,
                    fontWeight: _focused ? FontWeight.w800 : FontWeight.w600)),
            if (widget.siteName != null)
              Text(widget.siteName!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      const TextStyle(fontSize: 11, color: Colors.white38)),
            if (item.remarks != null && item.remarks!.isNotEmpty)
              Text(item.remarks!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      const TextStyle(fontSize: 12, color: Colors.white54)),
          ]),
        ),
      ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.manager,
    required this.runtime,
    required this.starting,
    required this.error,
    required this.onImportTap,
    required this.onStartSource,
  });
  final SourceManager manager;
  final SourceRuntime? runtime;
  final bool starting;
  final String? error;
  final VoidCallback onImportTap;
  final Future<void> Function(SourceConfig) onStartSource;
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  CatSite? _site;
  List<Map<String, dynamic>> _classes = [];
  List<VodItem> _items = [];
  String? _tid;
  bool _loading = false;
  String? _error;
  int _loadGen = 0;

  @override
  void didUpdateWidget(HomePage old) {
    super.didUpdateWidget(old);
    if (old.runtime != widget.runtime) {
      if (widget.runtime == null) {
        _loadGen++;
        _site = null;
        _classes = [];
        _items = [];
        _tid = null;
        _loading = false;
        _error = null;
      } else {
        _pickSite(widget.runtime!.sites
            .where((s) => widget.runtime!.config.siteEnabled(s.key))
            .firstOrNull);
      }
    }
  }

  List<VodItem> _parseItems(Map<String, dynamic> j) =>
      ((j['list'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => VodItem.fromJson(e.cast<String, dynamic>()))
          .toList();

  Future<void> _pickSite(CatSite? site) async {
    if (site == null || widget.runtime == null) return;
    final gen = ++_loadGen;
    setState(() {
      _site = site;
      _loading = true;
      _error = null;
    });
    try {
      final home = await widget.runtime!.client.home(site);
      if (!mounted || gen != _loadGen) return;
      _classes = ((home['class'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
      _items = _parseItems(home);
      _tid = null;
    } catch (e) {
      if (gen == _loadGen) _error = '站点首页加载失败，请重试。技术详情：$e';
    }
    if (mounted && gen == _loadGen) setState(() => _loading = false);
  }

  Future<void> _pickClass(String tid) async {
    if (_site == null || widget.runtime == null) return;
    final gen = ++_loadGen;
    setState(() {
      _tid = tid;
      _loading = true;
      _error = null;
    });
    try {
      final items =
          _parseItems(await widget.runtime!.client.category(_site!, tid));
      if (!mounted || gen != _loadGen) return;
      _items = items;
    } catch (e) {
      if (gen == _loadGen) _error = '分类加载失败，请重试。技术详情：$e';
    }
    if (mounted && gen == _loadGen) setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    final runtime = widget.runtime;
    if (widget.manager.sources.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.local_movies_outlined,
                size: 64, color: Colors.white24),
            const SizedBox(height: 20),
            const Text('Only影视',
                style: TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
            const SizedBox(height: 10),
            const Text('纯空壳播放器，0 内置源。\n导入你自己的猫源地址后，站点、海报墙与搜索才会出现。',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white60, height: 1.6)),
            const SizedBox(height: 24),
            FilledButton.icon(
                onPressed: widget.onImportTap,
                icon: const Icon(Icons.add_link),
                label: const Text('导入猫源')),
          ]),
        ),
      );
    }
    if (runtime == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (widget.starting) ...[
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              const Text('正在启动猫源本地服务…'),
              const SizedBox(height: 8),
              const Text('首次启动要加载整包，可能需要十几秒，请稍候',
                  style: TextStyle(color: Colors.white54, fontSize: 13)),
            ] else ...[
              const Icon(Icons.cloud_off_outlined,
                  size: 44, color: Colors.white38),
              const SizedBox(height: 14),
              ErrorDetail(error: widget.error ?? '源未启动'),
              const SizedBox(height: 18),
              Row(mainAxisSize: MainAxisSize.min, children: [
                FilledButton.icon(
                    onPressed: () => widget.onStartSource(widget.manager.sources
                        .where((s) => s.enabled)
                        .firstOrNull ??
                        widget.manager.sources.first),
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试启动')),
                const SizedBox(width: 12),
                OutlinedButton(
                    onPressed: widget.onImportTap,
                    child: const Text('去配置')),
              ]),
            ],
          ]),
        ),
      );
    }
    final sites =
        runtime.sites.where((s) => runtime.config.siteEnabled(s.key)).toList();
    return StageBackdrop(
      imageUrl: _items.firstOrNull?.pic,
      child: CustomScrollView(slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 30, 24, 8),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(displaySourceName(runtime.config.name),
                  style: const TextStyle(
                      fontSize: 26, fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              Text('${sites.length} 个站点 · 本地服务运行中',
                  style: const TextStyle(color: Colors.white54)),
              const SizedBox(height: 18),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  for (final s in sites)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                          visualDensity: VisualDensity.compact,
                          labelStyle: const TextStyle(fontSize: 13),
                          label: Text(s.name),
                          selected: _site?.key == s.key,
                          onSelected: (_) => _pickSite(s)),
                    ),
                ]),
              ),
              if (_classes.isNotEmpty) ...[
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(children: [
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                          visualDensity: VisualDensity.compact,
                          labelStyle: const TextStyle(fontSize: 13),
                          label: const Text('推荐'),
                          selected: _tid == null,
                          onSelected: (_) => _pickSite(_site)),
                    ),
                    for (final c in _classes)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                            visualDensity: VisualDensity.compact,
                            labelStyle: const TextStyle(fontSize: 13),
                            label: Text('${c['type_name'] ?? ''}'),
                            selected: _tid == '${c['type_id']}',
                            onSelected: (_) => _pickClass('${c['type_id']}')),
                      ),
                  ]),
                ),
              ],
            ]),
          ),
        ),
        if (_loading)
          const SliverToBoxAdapter(
              child: Padding(
                  padding: EdgeInsets.all(40),
                  child: Center(child: CircularProgressIndicator())))
        else if (_error != null)
          SliverToBoxAdapter(
              child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ErrorDetail(error: _error!),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                            onPressed: () => _tid == null
                                ? _pickSite(_site)
                                : _pickClass(_tid!),
                            icon: const Icon(Icons.refresh),
                            label: const Text('重试')),
                      ])))
        else if (_items.isEmpty)
          const SliverToBoxAdapter(
              child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('该站点暂无内容（接口返回为空）',
                      style: TextStyle(color: Colors.white54))))
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            sliver: SliverGrid.builder(
              gridDelegate: posterGridDelegate(context),
              itemCount: _items.length,
              itemBuilder: (_, i) => PosterCard(
                item: _items[i],
                onTap: () => Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => DetailPage(
                        manager: widget.manager,
                        runtime: runtime,
                        site: _site!,
                        item: _items[i]))),
              ),
            ),
          ),
      ]),
    );
  }
}

class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.manager,
    required this.runtime,
    required this.site,
    required this.item,
  });
  final SourceManager manager;
  final SourceRuntime runtime;
  final CatSite site;
  final VodItem item;
  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  bool _loading = true;
  String? _error;
  Map<String, dynamic>? _detail;
  List<PlayLine> _lines = [];
  int _line = 0;
  List<(CatSite, VodItem)> _altResults = [];
  bool _altLoading = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    // Douban/info sites: detail API triggers a slow full search
    // inside the bundle (40s+ then 500). Skip it, go straight to
    // bounded aggregate search for playable results.
    final isInfoSite = widget.site.name.contains('豆瓣') ||
        widget.site.key.toLowerCase().contains('douban');
    if (isInfoSite) {
      _lines = [];
      unawaited(_loadAlternatives());
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final j = await widget.runtime.client.detail(widget.site, widget.item.id);
      final list = ((j['list'] as List?) ?? const []).whereType<Map>();
      _detail = list.firstOrNull?.cast<String, dynamic>();
      _lines = parsePlayLines(
          _detail?['vod_play_from'], _detail?['vod_play_url']);
      if (_lines.isEmpty) unawaited(_loadAlternatives());
    } catch (e) {
      _error = '详情加载失败，请重试。技术详情：$e';
    }
    if (mounted) setState(() => _loading = false);
  }

  /// Info sites (e.g. Douban) have no episodes: aggregate-search the
  /// same title on other sites so the page is never a dead end.
  Future<void> _loadAlternatives() async {
    if (_altLoading) return;
    setState(() => _altLoading = true);
    final kw = widget.item.name.trim();
    final sites = widget.runtime.sites
        .where((s) =>
            s.key != widget.site.key &&
            widget.runtime.config.siteEnabled(s.key))
        .take(12)
        .toList();
    final found = <(CatSite, VodItem)>[];
    await Future.wait(sites.map((s) async {
      try {
        for (final it in await widget.runtime.client
            .search(s, kw, timeout: const Duration(seconds: 8))) {
          if (it.name.contains(kw) && !isGenericVodName(it.name)) {
            found.add((s, it));
          }
        }
      } catch (_) {}
    }));
    found.sort((a, b) => searchScore(kw, b.$2.name, b.$2.pic)
        .compareTo(searchScore(kw, a.$2.name, a.$2.pic)));
    if (mounted) {
      setState(() {
        _altResults = found.take(30).toList();
        _altLoading = false;
      });
    }
  }

  Future<void> _play(Episode ep) async {
    final flag = _lines[_line].flag;
    try {
      final payload = await widget.runtime.client.play(widget.site, flag, ep.id);
      final parse = payload['parse'];
      final req =
          playRequestFromPayload('${widget.item.name} · ${ep.name}', payload);
      if (!mounted) return;
      if (req == null || (parse != null && parse != 0 && parse != '0')) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(parse != null && parse != 0
                ? '该线路需要外部解析（parse=$parse），暂未支持，请换一条线路'
                : '播放接口未返回直链')));
        return;
      }
      final entry = HistoryEntry(
        sourceId: widget.runtime.config.id,
        siteKey: widget.site.key,
        vodId: widget.item.id,
        name: widget.item.name,
        pic: widget.item.pic,
        flag: flag,
        episodeName: ep.name,
        updatedAt: DateTime.now(),
      );
      await widget.manager.recordHistory(entry);
      if (!mounted) return;
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => PlayerPage(
          request: req,
          onProgress: (pos, dur) {
            entry.positionMs = pos;
            entry.durationMs = dur;
            entry.updatedAt = DateTime.now();
          },
        ),
      ));
      await widget.manager.recordHistory(entry);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('播放失败：$e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final pic = (_detail?['vod_pic'] as String?) ?? widget.item.pic;
    final favKey =
        '${widget.runtime.config.id}|${widget.site.key}|${widget.item.id}';
    return Scaffold(
      body: StageBackdrop(
        imageUrl: pic,
        child: CustomScrollView(slivers: [
          SliverAppBar(
            backgroundColor: Colors.transparent,
            expandedHeight: 90,
            actions: [
              IconButton(
                icon: Icon(widget.manager.favorites.contains(favKey)
                    ? Icons.favorite
                    : Icons.favorite_border),
                onPressed: () async {
                  await widget.manager.toggleFavorite(favKey);
                  if (mounted) setState(() {});
                },
              ),
            ],
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
              child:
                  Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(widget.item.name,
                    style: const TextStyle(
                        fontSize: 30, fontWeight: FontWeight.w800)),
                const SizedBox(height: 8),
                Text(
                  [
                    widget.site.name,
                    if (_detail?['vod_year'] != null) '${_detail!['vod_year']}',
                    if (_detail?['vod_remarks'] != null)
                      '${_detail!['vod_remarks']}',
                  ].join(' · '),
                  style: const TextStyle(color: Colors.white60),
                ),
                const SizedBox(height: 16),
                if (_loading)
                  const Center(child: CircularProgressIndicator())
                else if (_error != null) ...[
                  ErrorDetail(error: _error!),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                      onPressed: _load,
                      icon: const Icon(Icons.refresh),
                      label: const Text('重试')),
                ]
                else ...[
                  if ((_detail?['vod_content'] as String?)?.isNotEmpty == true)
                    Text(
                        '${_detail!['vod_content']}'
                            .replaceAll(RegExp(r'<[^>]*>'), '')
                            .trim(),
                        style: const TextStyle(
                            color: Colors.white70, height: 1.7)),
                  const SizedBox(height: 22),
                  if (_lines.isEmpty) ...[
                    const Text('该站点为资讯站，无选集。正在为你聚合搜索可播放资源…',
                        style: TextStyle(color: Colors.white54)),
                    const SizedBox(height: 14),
                    if (_altLoading)
                      const Center(child: CircularProgressIndicator())
                    else if (_altResults.isEmpty)
                      const Text('其他站点暂未搜到同名资源，可去搜索页换关键词试试',
                          style: TextStyle(color: Colors.white54))
                    else
                      for (final (site, item) in _altResults)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.play_circle_outline,
                              color: kAccent),
                          title: Text(item.name),
                          subtitle: Text(
                              [site.name, if (item.remarks != null) item.remarks!]
                                  .join(' · ')),
                          onTap: () =>
                              Navigator.of(context).push(MaterialPageRoute(
                                  builder: (_) => DetailPage(
                                      manager: widget.manager,
                                      runtime: widget.runtime,
                                      site: site,
                                      item: item))),
                        ),
                  ]
                  else ...[
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(children: [
                        for (var i = 0; i < _lines.length; i++)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(
                                label: Text(_lines[i].flag),
                                selected: _line == i,
                                onSelected: (_) => setState(() => _line = i)),
                          ),
                      ]),
                    ),
                    const SizedBox(height: 16),
                    Wrap(spacing: 10, runSpacing: 10, children: [
                      for (final ep in _lines[_line].episodes)
                        OutlinedButton(
                            onPressed: () => _play(ep), child: Text(ep.name)),
                    ]),
                  ],
                ],
              ]),
            ),
          ),
        ]),
      ),
    );
  }
}

class SearchPage extends StatefulWidget {
  const SearchPage({super.key, required this.manager, required this.runtime});
  final SourceManager manager;
  final SourceRuntime? runtime;
  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final _ctrl = TextEditingController();
  bool _loading = false;
  String? _error;
  bool _searched = false;
  int _searchGen = 0;
  List<(CatSite, VodItem)> _results = [];

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final kw = _ctrl.text.trim();
    final runtime = widget.runtime;
    if (kw.isEmpty || runtime == null) return;
    final gen = ++_searchGen;
    setState(() {
      _searched = true;
      _loading = true;
      _error = null;
      _results = [];
    });
    final sites =
        runtime.sites.where((s) => runtime.config.siteEnabled(s.key)).toList();
    final errors = <String>[];
    await Future.wait(sites.map((s) async {
      try {
        final items = await runtime.client.search(s, kw);
        // Drop meaningless results: generic category names with no
        // poster (audio-site albums etc.), keep real titles.
        final kept = items.where((e) =>
            e.name.isNotEmpty &&
            !(isGenericVodName(e.name) &&
                (e.pic == null || e.pic!.isEmpty)));
        if (mounted && gen == _searchGen) {
          setState(() {
            _results = [..._results, ...kept.map((e) => (s, e))]
              ..sort((a, b) => searchScore(kw, b.$2.name, b.$2.pic)
                  .compareTo(searchScore(kw, a.$2.name, a.$2.pic)));
          });
        }
      } catch (e) {
        errors.add('${s.name}: $e');
      }
    }));
    if (mounted && gen == _searchGen) {
      setState(() {
        _loading = false;
        if (_results.isEmpty && errors.isNotEmpty) {
          _error = '全部站点搜索失败：${errors.first}';
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.runtime == null) {
      return const Center(
          child: Text('先在配置页导入并启动猫源，再聚合搜索',
              style: TextStyle(color: Colors.white54)));
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 30, 24, 0),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('聚合搜索',
            style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
        const SizedBox(height: 16),
        TextField(
          controller: _ctrl,
          textInputAction: TextInputAction.search,
          onSubmitted: (_) => _search(),
          decoration: InputDecoration(
            hintText: '输入片名，跨全部已启用站点搜索',
            prefixIcon: const Icon(Icons.search),
            filled: true,
            fillColor: Colors.white.withValues(alpha: 0.06),
            border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none),
            suffixIcon:
                IconButton(icon: const Icon(Icons.arrow_forward), onPressed: _search),
          ),
        ),
        const SizedBox(height: 14),
        if (_loading)
          const LinearProgressIndicator(
              color: kAccent, backgroundColor: Colors.white10),
        if (_error != null)
          Padding(
              padding: const EdgeInsets.only(top: 10),
              child: ErrorDetail(error: _error!)),
        Expanded(
          child: _results.isEmpty && !_loading
              ? Center(
                  child: Text(_searched ? '暂无结果，换个关键词试试' : '输入片名后回车，跨全部站点聚合搜索',
                      style: const TextStyle(color: Colors.white38)))
              : GridView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  gridDelegate: posterGridDelegate(context),
                  itemCount: _results.length,
                  itemBuilder: (_, i) {
                    final (site, item) = _results[i];
                    return PosterCard(
                      item: item,
                      siteName: site.name,
                      onTap: () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => DetailPage(
                              manager: widget.manager,
                              runtime: widget.runtime!,
                              site: site,
                              item: item))),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}

class LibraryPage extends StatelessWidget {
  const LibraryPage({super.key, required this.manager});
  final SourceManager manager;
  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.fromLTRB(24, 30, 24, 32),
        children: [
          const Text('片库',
              style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
          const SizedBox(height: 20),
          const Text('观看历史',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
          if (manager.history.isEmpty)
            const Text('暂无历史，播放后这里显示续播进度',
                style: TextStyle(color: Colors.white54))
          else
            for (final h in manager.history)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.history),
                title: Text(h.name),
                subtitle: Text([
                  if (h.episodeName != null) h.episodeName!,
                  if (h.durationMs > 0)
                    '已看 ${(h.progress * 100).toStringAsFixed(0)}%',
                ].join(' · ')),
              ),
          const SizedBox(height: 26),
          const Text('收藏',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
          if (manager.favorites.isEmpty)
            const Text('暂无收藏，详情页点爱心收藏',
                style: TextStyle(color: Colors.white54))
          else
            for (final f in manager.favorites)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.favorite, color: kAccent),
                title: Text(f.split('|').last),
                subtitle: Text(f),
              ),
        ],
      );
}

class ConfigPage extends StatefulWidget {
  const ConfigPage({
    super.key,
    required this.manager,
    required this.runtime,
    required this.onStartSource,
    required this.onStopRunningSource,
    required this.onChanged,
  });
  final SourceManager manager;
  final SourceRuntime? runtime;
  final Future<void> Function(SourceConfig) onStartSource;
  final Future<void> Function(String) onStopRunningSource;
  final VoidCallback onChanged;
  @override
  State<ConfigPage> createState() => _ConfigPageState();
}

class _ConfigPageState extends State<ConfigPage> {
  final _urlCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _urlCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _import() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) return;
    setState(() => _busy = true);
    try {
      final result =
          await widget.manager.importSource(url, name: _nameCtrl.text.trim());
      _urlCtrl.clear();
      _nameCtrl.clear();
      widget.onChanged();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
              '${result.downloaded ? '导入成功' : '已是最新，无需重复下载'}'
              '${result.warning != null ? '\n${result.warning}' : ''}')));
      await widget.onStartSource(result.config);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final runtime = widget.runtime;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 30, 24, 32),
      children: [
        const Text('配置中心',
            style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
        const SizedBox(height: 8),
        const Text(
          '粘贴你自己的猫源地址（通常以 .md5 结尾）导入。软件 0 内置源，'
          '地址中的凭据只存系统安全存储，界面与日志永不显示原文。'
          '只导入你信任的源：整包以本地服务运行，拥有应用内文件与网络权限。',
          style: TextStyle(color: Colors.white60, height: 1.6),
        ),
        const SizedBox(height: 20),
        TextField(
          controller: _nameCtrl,
          decoration: const InputDecoration(
              labelText: '源名称（可选）', border: OutlineInputBorder()),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _urlCtrl,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
              labelText: '猫源地址（.md5 入口或 index.js）',
              border: OutlineInputBorder()),
        ),
        const SizedBox(height: 14),
        FilledButton.icon(
          onPressed: _busy ? null : _import,
          icon: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.download_outlined),
          label: Text(_busy ? '导入中…' : '导入并启动'),
        ),
        const SizedBox(height: 30),
        const Text('已导入的源',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        const SizedBox(height: 10),
        if (widget.manager.sources.isEmpty)
          const Text('暂无，导入后显示在这里',
              style: TextStyle(color: Colors.white54))
        else
          for (final s in widget.manager.sources)
            Card(
              child: ListTile(
                title: Text(s.name),
                subtitle: Text(
                    '${s.displayUrl}\n${runtime?.config.id == s.id ? '运行中 · ${runtime!.sites.length} 个站点' : '未启动'}',
                    style: const TextStyle(fontSize: 12)),
                isThreeLine: true,
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  IconButton(
                      icon: const Icon(Icons.play_arrow),
                      tooltip: '启动',
                      onPressed: () => widget.onStartSource(s)),
                  Switch(
                    value: s.enabled,
                    onChanged: (v) async {
                      if (!v) await widget.onStopRunningSource(s.id);
                      await widget.manager.setSourceEnabled(s.id, v);
                      widget.onChanged();
                      if (mounted) setState(() {});
                    },
                  ),
                  IconButton(
                      icon: const Icon(Icons.delete_outline),
                      tooltip: '删除',
                      onPressed: () async {
                        await widget.onStopRunningSource(s.id);
                        await widget.manager.removeSource(s.id);
                        widget.onChanged();
                        if (mounted) setState(() {});
                      }),
                ]),
              ),
            ),
        if (runtime != null) ...[
          const SizedBox(height: 26),
          const Text('站点开关（当前运行源）',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          for (final site in runtime.sites)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(site.name),
              subtitle: Text(site.key, style: const TextStyle(fontSize: 12)),
              value: runtime.config.siteEnabled(site.key),
              onChanged: (v) async {
                await widget.manager
                    .setSiteEnabled(runtime.config.id, site.key, v);
                widget.onChanged();
                if (mounted) setState(() {});
              },
            ),
        ],
      ],
    );
  }
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  String _hwdec = 'auto-safe';
  bool _glass = true;
  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.fromLTRB(24, 30, 24, 32),
        children: [
          const Text('设置',
              style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
          const SizedBox(height: 20),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('TV 硬解模式'),
            subtitle: const Text(
                '部分盒子 auto-safe 绿屏时切换 mediacodec 或关闭硬解'),
            trailing: DropdownButton<String>(
              value: _hwdec,
              items: const [
                DropdownMenuItem(value: 'auto-safe', child: Text('auto-safe')),
                DropdownMenuItem(
                    value: 'mediacodec', child: Text('mediacodec')),
                DropdownMenuItem(value: 'no', child: Text('关闭硬解')),
              ],
              onChanged: (v) => setState(() => _hwdec = v ?? _hwdec),
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('毛玻璃效果'),
            subtitle: const Text('TV 低端盒子可关闭降级为半透明纯色'),
            value: _glass,
            onChanged: (v) => setState(() => _glass = v),
          ),
          const Divider(height: 36),
          const ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('Only影视 v$kVersion'),
            subtitle: Text('只做猫源 · 五端（安卓手机/TV、Windows、Mac、iOS）\n'
                '0 内置源，用户自导入；弹幕/网盘/直播不在首版范围。\n'
                'iOS 内嵌 Node 与 TV 真机表现未验证，见仓库 README。'),
          ),
        ],
      );
}

extension<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}

void unawaited(Future<void> f) {}
