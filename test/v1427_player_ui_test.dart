import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:only_yingshi/core/player/danmaku.dart';

void main() {
  test('v1427 area percent 10-100', () {
    expect(const DanmakuSettings().effectiveAreaPercent, 50);
    expect(
      const DanmakuSettings(area: DanmakuArea.quarter).effectiveAreaPercent,
      25,
    );
    expect(const DanmakuSettings(areaPercent: 10).effectiveAreaFraction, 0.10);
    expect(const DanmakuSettings(areaPercent: 3).effectiveAreaPercent, 10);
    expect(const DanmakuSettings(areaPercent: 250).effectiveAreaPercent, 100);
    final s = const DanmakuSettings().copyWith(areaPercent: 37);
    expect(DanmakuSettings.fromJson(s.toJson()).effectiveAreaPercent, 37);
    expect(
      DanmakuSettings.fromJson({'area': 'full'}).effectiveAreaPercent,
      100,
    );
  });
  test('v1427 platform only from interface field, episodes selectable', () {
    const ctx = DanmakuRequestContext(title: '某剧');
    final withPlatform = DanmakuSources.parseSearchResults(
      {
        'animes': [
          {
            'animeTitle': '某剧',
            'platform': '接口平台甲',
            'episodes': [
              {'episodeId': '1', 'episodeTitle': '第1集'},
              {'episodeId': '2', 'episodeTitle': '第2集'},
            ],
          },
        ],
      },
      context: ctx,
      baseUrl: 'https://x.example/api/v2/search/anime',
    );
    expect(withPlatform.length, 2);
    expect(withPlatform.map((c) => c.platform).toSet(), {'接口平台甲'});
    expect(withPlatform.map((c) => c.episodeNumber), containsAll([1, 2]));
    final noPlatform = DanmakuSources.parseSearchResults(
      {
        'animes': [
          {
            'animeTitle': '某剧',
            'episodes': [
              {'episodeId': '1', 'episodeTitle': '第1集'},
            ],
          },
        ],
      },
      context: ctx,
      baseUrl: 'https://x.example/api/v2/search/anime',
    );
    expect(noPlatform.single.platform, '');
  });
  test('v1427 speed only speed more only more slider height', () {
    final src = File('lib/ui/pages/player_page.dart').readAsStringSync();
    final a = src.indexOf('Future<void> _showSpeedSheet() async');
    final b = src.indexOf('Future<void> _showMoreSheet() async');
    expect(a, greaterThanOrEqualTo(0));
    expect(b, greaterThan(a));
    expect(src.substring(a, b).contains('更多功能'), isFalse);
    final more = src.substring(b, src.indexOf('_canSwitchQualityOrRoute', b));
    expect(more.contains('播放倍速'), isFalse);
    expect(more.contains('更多功能'), isTrue);
    expect(src.contains('effectiveAreaPercent.toDouble()'), isTrue);
    expect(src.contains('height: 36'), isTrue);
    expect(src.contains('接口未提供平台字段'), isTrue);
  });
}
