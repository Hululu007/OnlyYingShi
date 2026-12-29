import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/update/update_service.dart';
void main() {
  test('v1.4.6 version sync', () {
    expect(kAppVersion, '1.4.6');
    expect(kAppBuildNumber, 47);
    expect(File('pubspec.yaml').readAsStringSync(), contains('version: 1.4.6+47'));
  });
  test('track wide two-column portrait single no blank caps', () {
    final s = File('lib/ui/pages/library_page.dart').readAsStringSync();
    expect(s, contains('constraints.maxWidth >= 900'));
    expect(s, contains('Expanded(flex: 5'));
    expect(s, contains('Expanded(flex: 7'));
    expect(s, isNot(contains('maxWidth:640')));
    expect(s, contains('min(32.0'));
    expect(s, contains('_MiniStat'));
    // portrait order watch -> calendar -> heatmap in the else branch
    final elsePart = s.substring(s.indexOf('return Column(children: [\n                    _WatchTimeCard'));
    expect(elsePart.indexOf('_WatchTimeCard') < elsePart.indexOf('calendar,'), isTrue);
    expect(elsePart.indexOf('calendar,') < elsePart.indexOf('_WatchHeatmapCard'), isTrue);
  });

  test('pan qr page obsidian red glass wide two-column', () {
    final s = File('lib/host/bundle_web_page.dart').readAsStringSync();
    expect(s, contains('源配置中心 · 网盘扫码'));
    expect(s, contains('BackdropFilter'));
    expect(s, contains('constraints.maxWidth >= 900'));
    expect(s, contains('获取扫码二维码'));
    expect(s, contains('扫码后点我'));
    expect(s, isNot(contains('Card(\n              color: CupoColors.surface')));
  });

  test('danmaku settings search auto-shows current title', () {
    final s = File('lib/ui/pages/player_page.dart').readAsStringSync();
    expect(s, contains('_lastAutoDanmakuSearchTitle'));
    expect(s, contains('cleanTitle(widget.vod.title)'));
    expect(s, contains('_danmakuSearchTitleController.text = currentTitle'));
  });
}
