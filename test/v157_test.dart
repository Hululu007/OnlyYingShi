import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

DanmakuCandidate c(
  String title, {
  String ep = '',
  int? n,
  String platform = '',
}) => DanmakuCandidate(
  url: 'https://e.com/$title$ep$platform',
  kind: DanmakuSourceKind.direct,
  title: title,
  episodeName: ep,
  episodeNumber: n,
  platform: platform,
);
void main() {
  test('v1.4.32 iqiyi migu 360 real-title variants merge ascending', () {
    final g = groupDanmakuCandidates([
      c('心诉 from iqiyi 第10集'),
      c('心诉 第2集 from 爱奇艺'),
      c('心诉[爱奇艺]', ep: '第1集', platform: 'iqiyi'),
      c('心诉-爱奇艺视频', ep: '第3集'),
      c('奔跑吧 from migu 20260731期'),
      c('奔跑吧 20260724期 from 咪咕视频'),
      c('奔跑吧[咪咕]', ep: '20260717期', platform: 'miguvideo'),
      c('长安的荔枝 from 360 第12集'),
      c('长安的荔枝 第5集 from 360影视'),
      c('长安的荔枝[360]', ep: '第1集', platform: '360kan'),
      c('无名剧 from someNewSite 第2集', platform: 'SomeNewSite视频'),
      c('无名剧 第1集', platform: 'somenewsite'),
    ]);
    expect(g.keys, containsAll(['心诉', '奔跑吧', '长安的荔枝', '无名剧']));
    expect(g['心诉']!.map(danmakuEpisodeLabelOf), ['1', '2', '3', '10']);
    expect(g['长安的荔枝']!.map(danmakuEpisodeLabelOf), ['1', '5', '12']);
    expect(g['无名剧']!.map(danmakuEpisodeLabelOf), ['1', '2']);
    final dates = g['奔跑吧']!.map(danmakuEpisodeLabelOf).toList();
    expect(dates.first, contains('07-17'));
    expect(dates.last, contains('07-31'));
  });
  test('movie variety structured episode labels never loading', () {
    expect(danmakuEpisodeLabelOf(c('某电影 from iqiyi')), '正片');
    expect(danmakuEpisodeLabelOf(c('', ep: '', n: 7)), '7');
    expect(danmakuEpisodeLabelOf(c('综艺 20260731期上')), contains('07-31'));
    final player = File('lib/ui/pages/player_page.dart').readAsStringSync();
    final cell = player.substring(
      player.indexOf('String _cellLabel'),
      player.indexOf('String _cellLabel') + 160,
    );
    expect(cell, isNot(contains('加载')));
    expect(cell, contains('danmakuEpisodeLabelOf'));
    final grid = player.indexOf(
      'GridView.builder',
      player.indexOf('groupDanmakuCandidates'),
    );
    expect(player.lastIndexOf('entry.key', grid), greaterThan(0));
  });
  test('phone portrait landscape grid columns by width', () {
    expect(danmakuGridCrossAxisCount(390, 844), 5);
    expect(danmakuGridCrossAxisCount(844, 390), 10);
    expect(danmakuGridCrossAxisCount(320, 700), 5);
    expect(danmakuGridCrossAxisCount(1280, 800), 10);
  });
  test('version 1.4.32', () {
    expect(
      File('pubspec.yaml').readAsStringSync(),
      contains('version: 1.4.33+74'),
    );
  });

  testWidgets('phone portrait landscape grid screenshot layout', (
    tester,
  ) async {
    final groups = groupDanmakuCandidates([
      c('心诉 from iqiyi 第10集'),
      c('心诉[爱奇艺]', ep: '第1集', platform: 'iqiyi'),
      c('某电影 from 360'),
      c('奔跑吧 from migu 20260731期'),
    ]);
    for (final size in [const Size(390, 844), const Size(844, 390)]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                for (final e in groups.entries) ...[
                  Text(e.key),
                  GridView.count(
                    crossAxisCount: danmakuGridCrossAxisCount(
                      size.width,
                      size.height,
                    ),
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    children: [
                      for (final x in e.value) Text(danmakuEpisodeLabelOf(x)),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      );
      expect(find.text('心诉'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('10'), findsOneWidget);
      expect(find.text('正片'), findsOneWidget);
      expect(find.text('加载'), findsNothing);
      final titleY = tester.getTopLeft(find.text('心诉')).dy;
      final cellY = tester.getTopLeft(find.text('1')).dy;
      expect(titleY, lessThan(cellY));
    }
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}
