import pathlib, re, sys
R=pathlib.Path('.')
def read(p): return (R/p).read_text()
def write(p,s): (R/p).write_text(s); print('wrote',p)
def sub(s,pat,rep,name,count=1,flags=0):
    s2,n=re.subn(pat,rep,s,count=count,flags=flags)
    print(name,n)
    if n==0: raise SystemExit('ANCHOR MISS '+name)
    return s2
def rep(s,old,new,name,count=1):
    n=s.count(old); print(name,n)
    if n==0: raise SystemExit('ANCHOR MISS '+name)
    return s.replace(old,new,count)

# ---------- danmaku.dart: platform parse from iqiyi/migu ----------
p='lib/core/player/danmaku.dart'; s=read(p)
plat=r'''  static String normalizePlatformName(String raw) {
    final v = raw.trim().toLowerCase();
    if (v.isEmpty) return '其他';
    if (v.contains('iqiyi') || v.contains('qiyi') || v.contains('爱奇艺')) return '爱奇艺';
    if (v.contains('migu') || v.contains('咪咕')) return '咪咕视频';
    if (v.contains('tencent') || v.contains('qq') || v.contains('腾讯')) return '腾讯视频';
    if (v.contains('youku') || v.contains('优酷')) return '优酷';
    if (v.contains('bilibili') || v.contains('bili') || v.contains('哔哩')) return '哔哩哔哩';
    if (v.contains('mango') || v.contains('mgtv') || v.contains('芒果')) return '芒果TV';
    if (v.contains('sohu') || v.contains('搜狐')) return '搜狐视频';
    if (v.contains('pptv')) return 'PP视频';
    if (v.contains('le.com') || v == 'le' || v.contains('乐视')) return '乐视视频';
    if (v.contains('renren') || v.contains('人人')) return '人人视频';
    if (v.contains('acfun') || v.contains('a站')) return 'AcFun';
    if (v.contains('netflix')) return 'Netflix';
    if (v.contains('disney')) return 'Disney+';
    return raw.trim();
  }

  static String cleanCandidateTitle(String title) {
    var t = title.trim();
    t = t.replaceAll(RegExp(r'\s*(from|来源|平台)\s*[:：]?\s*[A-Za-z0-9_.+-]+\s*$', caseSensitive: false), '').trim();
    t = t.replaceAll(RegExp(r'[\(\[【]\s*(iqiyi|migu|tencent|youku|bilibili|mango|mgtv|sohu|pptv)\s*[\)\]】]\s*$', caseSensitive: false), '').trim();
    return t.isEmpty ? title.trim() : t;
  }

  static String candidatePlatformOf(DanmakuCandidate c) {
    final p = c.platform.trim();
    if (p.isNotEmpty) return normalizePlatformName(p);
    final m = RegExp(r'(?:from|来源|平台)\s*[:：]?\s*([A-Za-z0-9_.+-]+)', caseSensitive: false).firstMatch(c.title);
    if (m != null) return normalizePlatformName(m.group(1)!);
    final lower = c.title.toLowerCase();
    for (final k in ['iqiyi','migu','tencent','youku','bilibili','mango','mgtv','sohu','pptv','acfun','netflix']) {
      if (lower.contains(k)) return normalizePlatformName(k);
    }
    return '其他';
  }
'''
s=rep(s,'static String platformOf(Map',plat+'static String platformOf(Map','platformOf') #\(DanmakuCandidate c\) \{.*?\n  \}\n",lambda m:plat,'platformOf',flags=re.S)
s=s.replace('title: title,','title: cleanCandidateTitle(title),')
write(p,s)

# ---------- player_page.dart ----------
p='lib/ui/pages/player_page.dart'; s=read(p)
s=rep(s,'  bool _isDesktopFullscreen = false;','  bool _isDesktopFullscreen = false;\n  bool _desktopPipActive = false;','pipField')
# danmu sheet: remove inline manual-search locals
for line in ["    var searching = false;\n","    String? searchError;\n","    var candidates = <DanmakuCandidate>[];\n","    var platformFilter = '';\n"]:
    s=rep(s,line,'','rmLocal')
# danmu sheet: manual block -> button into independent page
btn=r'''                  const SizedBox(height: 16),
                  const Divider(color: Colors.white12, height: 1),
                  ListTile(
                    key: const ValueKey('danmaku_manual_search_entry'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.search_rounded, color: Colors.white70),
                    title: const Text('手动搜弹幕', style: TextStyle(color: Colors.white, fontSize: 15)),
                    subtitle: const Text('独立页按平台分组选集', style: TextStyle(color: Colors.white54, fontSize: 12)),
                    trailing: const Icon(Icons.chevron_right_rounded, color: Colors.white54),
                    onTap: () {
                      Navigator.of(ctx).pop();                      _openDanmuSearchPage();
                    },
                  ),
'''
_m=re.search(r"const SizedBox\(height: 16\),\s*const Text\(\s*'手动搜弹幕',",s)
_e=re.search(r"_isModalSheetOpen = false;",s[_m.end():]) if _m else None
print('danmuSheetManual',bool(_m),bool(_e))
if not _m or not _e: raise SystemExit('ANCHOR MISS danmuSheetManual')
s=s[:_m.start()]+btn+'] ,\n),\n},\n),\n],\n),\n},'+s[_m.end()+_e.end():]
# open-page method before settings sheet
openpage=r'''  Future<void> _openDanmuSearchPage() async {
    final kw = _danmakuSearchTitleController.text.trim();
    final picked = await Navigator.of(context).push<DanmakuCandidate>(
      MaterialPageRoute(
        builder: (_) => _DanmuSearchPage(
          initialKeyword: kw.isEmpty ? widget.title : kw,
          currentEpisode: _episodeIndex + 1,
          onSearch: _searchDanmakuCandidates,
        ),
      ),
    );
    if (picked == null || !mounted) return;
    final count = await _loadDanmakuCandidate(picked);
    if (!mounted) return;
    _showHint(count > 0 ? '弹幕已加载 $count 条' : '弹幕加载失败');
  }

'''
s=rep(s,'  Future<void> _showDanmakuSettingsSheet() async {',openpage+'  Future<void> _showDanmakuSettingsSheet() async {','openDanmuPage')
# more sheet + skip controls: row list, skip pinned top
more=r'''  Widget _moreRow({
    required IconData icon,
    required String label,
    required String value,
    required VoidCallback onTap,
    Key? rowKey,
  }) {
    return ListTile(
      key: rowKey,
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: Icon(icon, color: Colors.white70, size: 22),
      title: Text(label, style: const TextStyle(color: Colors.white, fontSize: 15)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(value, style: const TextStyle(color: Colors.white54, fontSize: 13)),
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right_rounded, color: Colors.white38, size: 20),
        ],
      ),
      onTap: onTap,
    );
  }

  Widget _skipControls(BuildContext ctx) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('跳过片头片尾', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        _moreRow(
          icon: Icons.skip_next_rounded,
          label: '片头跳过',
          value: _introSkipSec <= 0 ? '未设置' : _formatSkipSec(_introSkipSec),
          onTap: () {
            final sec = _position.inSeconds;
            if (sec <= 0) { _showHint('播放后可设置片头'); return; }
            storage.setSkipIntro(vodKey, sec); _introSkipSec = sec;
            Navigator.of(ctx).pop();
            _showHint('片头跳过 ${_formatSkipSec(sec)}');
          },
        ),
        _moreRow(
          icon: Icons.skip_previous_rounded,
          label: '片尾跳过',
          value: _outroSkipSec <= 0 ? '未设置' : '剩 ${_formatSkipSec(_outroSkipSec)}',
          onTap: () {
            final remain = _duration.inSeconds - _position.inSeconds;
            if (remain <= 0) { _showHint('播放后可设置片尾'); return; }
            storage.setSkipOutro(vodKey, remain); _outroSkipSec = remain;
            Navigator.of(ctx).pop();
            _showHint('片尾剩 ${_formatSkipSec(remain)} 跳过');
          },
        ),
        if (_introSkipSec > 0 || _outroSkipSec > 0)
          _moreRow(
            icon: Icons.clear_rounded,
            label: '清除片头片尾',
            value: '',
            onTap: () {
              storage.clearSkip(vodKey); _introSkipSec = 0; _outroSkipSec = 0;
              Navigator.of(ctx).pop();
              _showHint('已清除片头片尾');
            },
          ),
      ],
    );
  }

  Future<void> _showMoreSheet() async {
    try {
    await _showPlayerPanel<void>(



      builder: (ctx) =>
        
          
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _skipControls(ctx),
                      const SizedBox(height: 12),
                      const Divider(color: Colors.white12, height: 1),
                      const SizedBox(height: 12),
                      const Text('更多功能', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 4),
                      _moreRow(
                        rowKey: const ValueKey('more_dovi_chip'),
                        icon: Icons.hdr_on_rounded,
                        label: '杜比视界',
                        value: _doviPillLabel,
                        onTap: () { Navigator.of(ctx).pop(); _toggleDovi(); },
                      ),
                      _moreRow(
                        rowKey: const ValueKey('more_kernel_chip'),
                        icon: Icons.play_circle_outline_rounded,
                        label: '播放内核',
                        value: _kernel == 'exoplayer' ? 'ExoPlayer' : _kernel == 'ae' ? 'AetherEngine' : 'MPV',
                        onTap: () { Navigator.of(ctx).pop(); _toggleKernel(); },
                      ),
                      _moreRow(
                        rowKey: const ValueKey('more_hwdec_chip'),
                        icon: Icons.memory_rounded,
                        label: '解码方式',
                        value: _settings.hardwareDecode ? '硬解' : '软解',
                        onTap: () { Navigator.of(ctx).pop(); _toggleHwdec(); },
                      ),
                      _moreRow(
                        rowKey: const ValueKey('more_aspect_chip'),
                        icon: Icons.aspect_ratio_rounded,
                        label: '画面比例',
                        value: _aspectLabel,
                        onTap: () { Navigator.of(ctx).pop(); _cycleAspectRatio(); },
                      ),
                      _moreRow(
                        rowKey: const ValueKey('more_pip_chip'),
                        icon: Icons.picture_in_picture_alt_rounded,
                        label: '画中画',
                        value: _desktopPipActive ? '小窗中 · 点击恢复' : '进入',
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _enterPictureInPicture();
                        },
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    ).whenComplete(() { if (mounted && _playing) _startHideTimer(); });
  }
'''
s=sub(s,r"Widget _skipControls\(BuildContext \w+\) \{.*?\nFuture<void> _showSpeedSheet",lambda m:more+"\nFuture<void> _showSpeedSheet",'skipControls',flags=re.S)
s=sub(s,r"Future<void> _showMoreSheet\(\) async \{.*?\nbool get _canSwitchQualityOrRoute",lambda m:"bool get _canSwitchQualityOrRoute",'moreSheet',flags=re.S)
# PiP dispatch with url/headers/position, desktop toggle state
pip=r'''  Future<void> _enterPictureInPicture() async {
    try {
      final result = await const MethodChannel('com.cupo.x/device')
          .invokeMethod<dynamic>('enterPictureInPicture', {
        'url': _activeStreamUrl,
        'headers': _activeStreamHeaders,
        'positionMs': _position.inMilliseconds,
      });
      if (!mounted) return;
      if (Platform.isMacOS || Platform.isWindows) {
        setState(() => _desktopPipActive = result == true);
        _showHint(_desktopPipActive ? '已进入画中画小窗' : '已恢复窗口');
      } else if (result == true) {
        _showHint('已进入画中画');
      } else {
        _showHint('当前设备不支持画中画');
      }
    } on MissingPluginException {
      if (mounted) _showHint('当前平台未接通画中画');
    } on PlatformException catch (e) {
      if (mounted) _showHint('画中画失败：${e.message ?? e.code}');
    }
  }
'''
s=sub(s,r"  Future<void> _enterPictureInPicture\(\) async \{.*?\n  \}\n",lambda m:pip,'pipDart',flags=re.S)
# independent danmu search page widget at EOF
page=r'''
class _DanmuSearchPage extends StatefulWidget {
  const _DanmuSearchPage({required this.initialKeyword, required this.currentEpisode, required this.onSearch});
  final String initialKeyword;
  final int currentEpisode;
  final Future<List<DanmakuCandidate>> Function(String keyword) onSearch;
  @override
  State<_DanmuSearchPage> createState() => _DanmuSearchPageState();
}

class _DanmuSearchPageState extends State<_DanmuSearchPage> {
  late final TextEditingController _ctrl = TextEditingController(text: widget.initialKeyword);
  bool _loading = false;
  bool _searched = false;
  String? _error;
  List<DanmakuCandidate> _candidates = const [];
  String? _platform;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _search());
  }

  @override
  void dispose() { _ctrl.dispose(); super.dispose(); }

  Future<void> _search() async {
    final kw = _ctrl.text.trim();
    if (kw.isEmpty || _loading) return;
    setState(() { _loading = true; _error = null; });
    try {
      final list = await widget.onSearch(kw);
      if (!mounted) return;
      final platforms = <String>[];
      for (final c in list) {
        final p = DanmakuCandidate.candidatePlatformOf(c);
        if (!platforms.contains(p)) platforms.add(p);
      }
      setState(() {
        _candidates = list;
        _searched = true;
        _loading = false;
        if (_platform == null || !platforms.contains(_platform)) {
          _platform = platforms.isEmpty ? null : platforms.first;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() { _loading = false; _searched = true; _error = '$e'; });
    }
  }

  @override
  Widget build(BuildContext context) {
    final platforms = <String>[];
    for (final c in _candidates) {
      final p = DanmakuCandidate.candidatePlatformOf(c);
      if (!platforms.contains(p)) platforms.add(p);
    }
    final shown = _candidates.where((c) => DanmakuCandidate.candidatePlatformOf(c) == _platform).toList();
    final byTitle = <String, List<DanmakuCandidate>>{};
    for (final c in shown) {
      byTitle.putIfAbsent(c.title, () => []).add(c);
    }
    for (final list in byTitle.values) {
      list.sort((a, b) => (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0));
    }
    return Scaffold(
      backgroundColor: const Color(0xFF111111),
      appBar: AppBar(backgroundColor: const Color(0xFF111111), foregroundColor: Colors.white, title: const Text('弹幕搜索')),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _ctrl,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(hintText: '输入剧名搜索弹幕', hintStyle: TextStyle(color: Colors.white38), prefixIcon: Icon(Icons.search_rounded, color: Colors.white54), filled: true, fillColor: Color(0xFF1E1E1E), border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12)), borderSide: BorderSide.none)),
                      onSubmitted: (_) => _search(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(onPressed: _loading ? null : _search, child: const Text('搜索')),
                ],
              ),
            ),
            if (platforms.isNotEmpty)
              SizedBox(
                height: 44,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: platforms.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (_, i) {
                    final p = platforms[i];
                    final count = _candidates.where((c) => DanmakuCandidate.candidatePlatformOf(c) == p).length;
                    return ChoiceChip(
                      label: Text('$p · $count'),
                      selected: _platform == p,
                      onSelected: (_) => setState(() => _platform = p),
                    );
                  },
                ),
              ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                      ? Center(child: Text('搜索失败：$_error', style: const TextStyle(color: Colors.white70)))
                      : !_searched || shown.isEmpty
                          ? const Center(child: Text('未找到弹幕，换个剧名试试', style: TextStyle(color: Colors.white54)))
                          : ListView(
                              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                              children: [
                                for (final entry in byTitle.entries) ...[
                                  Padding(
                                    padding: const EdgeInsets.symmetric(vertical: 10),
                                    child: Text(entry.key, style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w600)),
                                  ),
                                  GridView.builder(
                                    shrinkWrap: true,
                                    physics: const NeverScrollableScrollPhysics(),
                                    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 92, mainAxisSpacing: 8, crossAxisSpacing: 8, childAspectRatio: 1.7),
                                    itemCount: entry.value.length,
                                    itemBuilder: (_, i) {
                                      final c = entry.value[i];
                                      final current = c.episodeNumber == widget.currentEpisode;
                                      final label = c.episodeNumber != null ? '第${c.episodeNumber}集' : (c.episodeName.isEmpty ? '全集' : c.episodeName);
                                      return OutlinedButton(
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor: current ? Colors.black : Colors.white,
                                          backgroundColor: current ? Theme.of(context).colorScheme.primary : const Color(0xFF1E1E1E),
                                          side: BorderSide(color: current ? Theme.of(context).colorScheme.primary : Colors.white24),
                                          padding: EdgeInsets.zero,
                                        ),
                                        onPressed: () => Navigator.of(context).pop(c),
                                        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
                                      );
                                    },
                                  ),
                                ],
                              ],
                            ),
            ),
          ],
        ),
      ),
    );
  }
}
'''
if '_DanmuSearchPage' not in s.split('class _DanmuSearchPage')[0][-200:]:
    s=s.rstrip()+"\n"+page
write(p,s)

# ---------- version ----------
p='pubspec.yaml'; s=read(p); s=sub(s,r'version: 1\.4\.27\+\d+','version: 1.4.28+69','pubspecVer'); write(p,s)
p='README.md'; s=read(p); s=s.replace('v1.4.27','v1.4.28',2); write(p,s)

# ---------- android manifest pip ----------
p='android/app/src/main/AndroidManifest.xml'; s=read(p)
if 'supportsPictureInPicture' not in s:
    s=sub(s,r'(<activity[^>]*android:name="[^"]*MainActivity")',r'\1 android:supportsPictureInPicture="true" android:resizeableActivity="true"','androidPip')
    write(p,s)
else: print('androidPip already')

# ---------- macos pip ----------
p='macos/Runner/MainFlutterWindow.swift'; s=read(p)
if 'enterPictureInPicture' not in s:
    s=rep(s,'import Cocoa','import Cocoa\nimport FlutterMacOS','macImport')
    mac=r'''
    let pipChannel = FlutterMethodChannel(name: "com.cupo.x/device", binaryMessenger: flutterViewController.engine.binaryMessenger)
    pipChannel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "enterPictureInPicture", let window = self else { result(FlutterMethodNotImplemented); return }
      if window.level == .floating {
        window.level = .normal
        if let frame = window.pipSavedFrame { window.setFrame(frame, display: true, animate: true) }
        result(false)
      } else {
        window.pipSavedFrame = window.frame
        window.level = .floating
        var frame = window.frame
        frame.size = NSSize(width: 480, height: 270)
        if let screen = window.screen {
          frame.origin.x = screen.visibleFrame.maxX - frame.width - 24
          frame.origin.y = screen.visibleFrame.minY + 24
        }
        window.setFrame(frame, display: true, animate: true)
        result(true)
      }
    }
'''
    s=sub(s,r'(super\.awakeFromNib\(\)\n)',lambda m:m.group(1)+mac,'macPip')
    s=sub(s,r'(class MainFlutterWindow: NSWindow \{\n)',lambda m:m.group(1)+'  var pipSavedFrame: NSRect?\n','macPipVar')
    write(p,s)
else: print('macPip already')

# ---------- windows pip ----------
p='windows/runner/flutter_window.cpp'; s=read(p)
if 'enterPictureInPicture' not in s:
    if 'method_channel.h' not in s:
        s=rep(s,'#include "flutter_window.h"','#include "flutter_window.h"\n#include <flutter/method_channel.h>\n#include <flutter/standard_method_codec.h>','winInclude')
    win=r'''
  auto pip_channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "com.cupo.x/device",
      &flutter::StandardMethodCodec::GetInstance());
  pip_channel->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() != "enterPictureInPicture") { result->NotImplemented(); return; }
        HWND hwnd = GetHandle();
        static bool pip_active = false;
        static RECT saved{};
        if (pip_active) {
          SetWindowPos(hwnd, HWND_NOTOPMOST, saved.left, saved.top,
                       saved.right - saved.left, saved.bottom - saved.top, SWP_SHOWWINDOW);
          pip_active = false;
          result->Success(flutter::EncodableValue(false));
        } else {
          GetWindowRect(hwnd, &saved);
          RECT work{};
          SystemParametersInfo(SPI_GETWORKAREA, 0, &work, 0);
          SetWindowPos(hwnd, HWND_TOPMOST, work.right - 480 - 24, work.bottom - 270 - 24,
                       480, 270, SWP_SHOWWINDOW);
          pip_active = true;
          result->Success(flutter::EncodableValue(true));
        }
      });
  pip_channel_ = std::move(pip_channel);
'''
    s=sub(s,r'(RegisterPlugins\(flutter_controller_->engine\(\)\);\n)',lambda m:m.group(1)+win,'winPip')
    write(p,s)
    p='windows/runner/flutter_window.h'; s=read(p)
    if 'pip_channel_' not in s:
        if 'method_channel.h' not in s:
            s=sub(s,r'(#include <flutter/flutter_view_controller\.h>\n)',lambda m:m.group(1)+'#include <flutter/method_channel.h>\n#include <flutter/standard_method_codec.h>\n','winHInclude')
        s=sub(s,r'(std::unique_ptr<flutter::FlutterViewController> flutter_controller_;\n)',lambda m:m.group(1)+'  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> pip_channel_;\n','winHVar')
        write(p,s)
else: print('winPip already')

# ---------- ios pip ----------
p='ios/Runner/AppDelegate.swift'; s=read(p)
if 'enterPictureInPicture' not in s:
    if 'import AVKit' not in s:
        s=sub(s,r'(import Flutter\n)',lambda m:m.group(1)+'import AVKit\nimport AVFoundation\n','iosImport')
    ios=r'''
    if let pipRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "OnlyPipPlugin") {
      let pipChannel = FlutterMethodChannel(name: "com.cupo.x/device", binaryMessenger: pipRegistrar.messenger())
      pipChannel.setMethodCallHandler { [weak self] call, result in
        guard call.method == "enterPictureInPicture" else { result(FlutterMethodNotImplemented); return }
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let args = call.arguments as? [String: Any],
              let urlString = args["url"] as? String, let url = URL(string: urlString) else {
          result(false); return
        }
        var options: [String: Any] = [:]
        if let headers = args["headers"] as? [String: String], !headers.isEmpty {
          options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        let layer = AVPlayerLayer(player: player)
        layer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        if let view = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController?.view {
          layer.frame.origin = CGPoint(x: view.bounds.width - 336, y: view.bounds.height - 196)
          view.layer.addSublayer(layer)
        }
        if let ms = args["positionMs"] as? NSNumber, ms.doubleValue > 0 {
          player.seek(to: CMTime(seconds: ms.doubleValue / 1000.0, preferredTimescale: 600))
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let pip = AVPictureInPictureController(playerLayer: layer)
        self?.pipController = pip
        self?.pipPlayer = player
        self?.pipLayer = layer
        player.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
          if pip?.isPictureInPicturePossible == true { pip?.startPictureInPicture() }
        }
        result(true)
      }
    }
'''
    s=sub(s,r'(GeneratedPluginRegistrant\.register\(with: self\)\n)',lambda m:m.group(1)+ios,'iosPip')
    s=sub(s,r'(class AppDelegate: FlutterAppDelegate \{\n)',lambda m:m.group(1)+'  var pipController: AVPictureInPictureController?\n  var pipPlayer: AVPlayer?\n  var pipLayer: AVPlayerLayer?\n','iosPipVar')
    write(p,s)
else: print('iosPip already')
p='ios/Runner/Info.plist'; s=read(p)
if 'UIBackgroundModes' not in s:
    s=rep(s,'</dict>\n</plist>','\t<key>UIBackgroundModes</key>\n\t<array>\n\t\t<string>audio</string>\n\t</array>\n</dict>\n</plist>','iosBg')
    write(p,s)

# ---------- tests ----------
write('test/danmaku_platform_test.dart',r'''import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

void main() {
  test('platform from iqiyi/migu parsed to names', () {
    expect(DanmakuCandidate.normalizePlatformName('iqiyi'), '爱奇艺');
    expect(DanmakuCandidate.normalizePlatformName('migu'), '咪咕视频');
    expect(DanmakuCandidate.cleanCandidateTitle('长安的荔枝 from iqiyi'), '长安的荔枝');
    const c = DanmakuCandidate(id: '1', title: '长安的荔枝 from migu', episodeName: '第1集', episodeNumber: 1);
    expect(DanmakuCandidate.candidatePlatformOf(c), '咪咕视频');
  });
}
''')
print('PATCH OK')
