import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/live/live_models.dart';
import 'package:only_yingshi/core/models/playback_models.dart';
import 'package:only_yingshi/core/player/danmaku.dart';
import 'package:only_yingshi/ui/pages/library_page.dart';

void main() {
  test('v1.3.5 Mac mouse drag scroll behavior', () {
    final s = File('lib/main.dart').readAsStringSync();
    expect(s.contains('PointerDeviceKind.mouse'), isTrue);
    expect(s.contains('scrollBehavior: const _DragScrollBehavior()'), isTrue);
  });
  test('v1.3.5 live m3u/txt parse groups relative urls', () {
    final m3u = LivePlaylistParser.parse(
      '#EXTM3U\n#EXTINF:-1 tvg-logo="logo.png" group-title="央视",CCTV-1\n/live/cctv1.m3u8\n#EXTINF:-1 group-title="卫视",湖南卫视\nhttps://x.example/hn.m3u8',
      baseUrl: 'http://127.0.0.1:9999/list/live.m3u',
    );
    expect(m3u.length, 2);
    expect(m3u.first.group, '央视');
    expect(m3u.first.url, 'http://127.0.0.1:9999/live/cctv1.m3u8');
    expect(m3u.first.logoUrl, 'http://127.0.0.1:9999/list/logo.png');
    final txt = LivePlaylistParser.parse('央视,#genre#\nCCTV-2,https://x.example/2.m3u8');
    expect(txt.single.group, '央视');
    final sm = File('lib/core/sources/source_manager.dart').readAsStringSync();
    expect(sm.contains('ensureBundlePort'), isTrue);
    expect(sm.contains('resolveLiveUrl'), isTrue);
  });
  test('v1.3.5 update calendar not history', () {
    final fav = FavoriteItem(vodKey: 's::1', siteKey: 's', siteName: '站',
        vodId: '1', title: '周二剧', remarks: '每周二更新', addedAt: 0);
    final byDay = LibraryPage.updateCalendarByDay(
        const [], [fav], DateTime(2026, 12));
    // 2026-12-01 is Tuesday; Tuesdays 1,8,15,22,29
    expect(byDay.keys.toList()..sort(), [1, 8, 15, 22, 29]);
    expect(byDay[29]!.single.estimated, isFalse);
    final s = File('lib/ui/pages/library_page.dart').readAsStringSync();
    expect(s.contains('cellHeight = wide ? 42.0 : 36.0'), isTrue);
    expect(s.contains('追的剧哪天更新'), isTrue);
  });
  test('v1.3.5 danmaku sheet desktop webview guard + auto load', () {
    final w = File('lib/host/bundle_web_page.dart').readAsStringSync();
    expect(w.contains('Platform.isAndroid || Platform.isIOS'), isTrue);
    expect(w.contains('用系统浏览器打开'), isTrue);
    // enabled + autoLoad=false still yields candidates (auto on entry)
    final c = DanmakuSources.resolveCandidates(
      context: DanmakuRequestContext.fromEpisodeIndex(
          title: '剧', episodeName: '第1集', episodeIndex: 0),
      settings: const DanmakuSettings(
          enabled: true, autoLoad: false,
          customApis: [DanmakuApiSource(url: 'https://api.example/d?title={title}')]),
    );
    expect(c, isNotEmpty);
  });
  test('v1.3.5 dialog audit zero bare dialogs', () {
    final settings = File('lib/ui/pages/settings_page.dart').readAsStringSync();
    expect(settings.contains('showCupoGlassDialog<bool>'), isTrue);
    var bare = 0;
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      final s = f.readAsStringSync();
      bare += RegExp(r'(?<!Cupo)AlertDialog\(|SimpleDialog\(|showModalBottomSheet').allMatches(s).length;
    }
    expect(bare, 0);
    expect(File('docs/DIALOG-AUDIT-v1.3.5.md').existsSync(), isTrue);
  });
  test('v1.3.5 danmaku settings deduped grouped glass', () {
    final s = File('lib/ui/pages/settings_page.dart').readAsStringSync();
    expect(s.contains('滚动弹幕'), isFalse);
    expect(s.contains('自动加载弹幕'), isFalse);
    expect("title: '弹幕详细设置'".allMatches(s).length, greaterThanOrEqualTo(1));
    expect(s.contains("subtitle: '显示 · 颜色字体 · 花样 · 屏蔽词'"), isTrue);
  });
  test('v1.3.5 home filter only top-right, no tab duplicate', () {
    final s = File('lib/ui/pages/browse_page.dart').readAsStringSync();
    expect(s.contains("if (!c.typeName.contains('筛选')) c"), isTrue);
    expect(s.contains("ValueKey('browse_filter_toggle')"), isTrue);
  });
  test('v1.3.5 Mac titlebar wordmark page search', () {
    final s = File('lib/ui/shell/cupo_shell.dart').readAsStringSync();
    expect(s.contains("ValueKey('cupo_desktop_titlebar')"), isTrue);
    expect(s.contains("ValueKey('cupo_titlebar_page_name')"), isTrue);
    expect(s.contains("ValueKey('cupo_titlebar_search_btn')"), isTrue);
    expect(s.contains('color: Colors.black'), isTrue);
  });
}
