import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/models/playback_models.dart';
import 'package:only_yingshi/ui/pages/library_page.dart';
import 'package:only_yingshi/core/models/vod_item.dart';

void main() {
  test('v1.3.4 live import feedback, no top-right duplicate', () {
    final s = File('lib/ui/pages/live_page.dart').readAsStringSync();
    expect(s.contains("ValueKey('live_import_btn')"), isFalse);
    expect(s.contains('猫源自带直播源会自动出现在这里'), isFalse);
    expect(s.contains('正在导入/加载直播源'), isTrue);
    expect(s.contains('链接格式不对，未导入'), isTrue);
    // loading/error must precede empty state so import is never silent
    expect(s.indexOf('_error.isNotEmpty && sources.isEmpty'),
        lessThan(s.indexOf('else if (sources.isEmpty)')));
  });
  test('v1.3.4 tracking real stats calendar segments', () {
    final s = File('lib/ui/pages/library_page.dart').readAsStringSync();
    for (final k in ['观影时光', '追剧日历', '在看 (', '待看 (', '收藏 (', '历史 (']) {
      expect(s.contains(k), isTrue, reason: k);
    }
    final now = DateTime(2026, 12, 29);
    WatchHistoryItem item(int ms, DateTime at) => WatchHistoryItem(
        vodKey: 'k$ms', siteKey: 's', siteName: '站', vodId: '$ms',
        title: '片$ms', positionMs: ms, durationMs: ms * 2,
        updatedAt: at.millisecondsSinceEpoch);
    final h = [item(3600000, now), item(1800000, DateTime(2026, 12, 1))];
    expect(LibraryPage.totalWatchMs(h), 5400000);
    expect(LibraryPage.calendarByDay(h, now)[29]!.length, 1);
    expect(LibraryPage.calendarByDay(h, now)[1]!.length, 1);
  });
  test('v1.3.4 arbitrary filter keys selectable', () {
    var f = const BrowseFilterSelection();
    f = f.withKeyValue('lang', '国语');
    expect(f.valueForKey('lang'), '国语');
    expect(f.isEmpty, isFalse);
    expect(f.activeCount, 1);
    final b = File('lib/ui/pages/browse_page.dart').readAsStringSync();
    expect(b.contains("ValueKey('browse_filter_toggle')"), isTrue);
    expect(b.contains('if (isWide)\n                              Padding('), isFalse);
  });
}
