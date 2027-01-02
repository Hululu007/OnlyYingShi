import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

DanmakuCandidate c(
  String title, {
  String platform = 'iqiyi',
  String ep = '',
  int? n,
}) => DanmakuCandidate(
  url: 'u$title',
  kind: DanmakuSourceKind.configSearchPage,
  title: title,
  platform: platform,
  episodeName: ep,
  episodeNumber: n,
);

void main() {
  test('v1.4.32 real title truly merges 1-30 ascending', () {
    final input = [
      for (var i = 30; i >= 1; i--)
        c('心诉(2026)国产剧 from iqiyi 第$i集', ep: '第$i集', n: i),
    ];
    input.add(c('心诉(2026)国产剧 from iqiyi 第10集', ep: '第10集', n: 10));
    final groups = groupDanmakuCandidates(input);
    expect(groups.keys, ['心诉']);
    expect(groups.values.single.map(danmakuEpisodeNumberOf), [
      for (var i = 1; i <= 30; i++) i,
    ]);
    expect(danmakuSeriesTitle('心诉(2026)国产剧 from iqiyi 第10集'), '心诉');
  });
  test('three categories and platform separation', () {
    final groups = groupDanmakuCandidates([
      c('奔跑吧 2026-01-02下', ep: '2026-01-02下'),
      c('奔跑吧 2026-01-02上', ep: '2026-01-02上'),
      c('奔跑吧 2026-01-02中', ep: '2026-01-02中'),
      c('某电影(2026)电影 from iqiyi', ep: '正片'),
      c('心诉(2026)国产剧 from migu 第10集', platform: 'migu', ep: '第10集', n: 10),
      c('心诉(2026)国产剧 from iqiyi 第10集', ep: '第10集', n: 10),
    ]);
    expect(groups[groups.keys.firstWhere((k) => k.startsWith('奔跑吧'))]!.map(danmakuEpisodeLabelOf), [
      '2026-01-02上',
      '2026-01-02中',
      '2026-01-02下',
    ]);
    expect(groups[groups.keys.firstWhere((k) => k.startsWith('某电影'))]!.length, 1);
    expect(groups.keys.where((k) => k.startsWith('心诉')).length, 2);
  });
  test('phone portrait landscape and speed narrow equal width spacing', () {
    expect(danmakuGridCrossAxisCount(390, 844), 5);
    expect(danmakuGridCrossAxisCount(844, 390), 10);
    final src = File('lib/ui/pages/player_page.dart').readAsStringSync();
    expect(src.contains('groupDanmakuCandidates(_candidates)'), isTrue);
    expect(src.contains('danmu-current-dot'), isTrue);
    expect(src.contains('_openKey = g.key'), isTrue);
    expect(
      src.indexOf('danmakuSeriesTitle(first.title)'),
      lessThan(src.lastIndexOf('ListView.separated')),
    );
    expect(src.contains('width: 52'), isTrue);
    expect(src.contains('width: 168'), isFalse);
    expect(src.contains('ListView.separated'), isTrue);
    expect(src.contains('danmakuEpisodeRowsOf'), isTrue);
    expect(
      File('pubspec.yaml').readAsStringSync().contains('version: 1.4.34+75'),
      isTrue,
    );
  });
}
