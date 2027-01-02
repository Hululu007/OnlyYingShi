import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';
import 'package:only_yingshi/ui/pages/player_page.dart';

DanmakuCandidate c(
  String title,
  String ep,
  int n, {
  String platform = '',
  DanmakuSourceKind kind = DanmakuSourceKind.bundleDanmuApi,
}) => DanmakuCandidate(
  url: 'https://x/${kind.name}/$platform/$n',
  kind: kind,
  platform: platform,
  title: title,
  episodeName: ep,
  episodeNumber: DanmakuMatcher.extractEpisodeNumber(ep),
  score: 0,
);

List<DanmakuCandidate> fixture() {
  final all = <DanmakuCandidate>[];
  // 自己部署先到，猫源自带后到：排序后猫源必须第一。
  for (var n = 30; n >= 1; n--) {
    all.add(
      c(
        '心诉(2026)【电视剧】from 360',
        '[iqiyi] 心诉第$n集集名$n',
        n,
        kind: DanmakuSourceKind.customApi,
      ),
    );
  }
  for (var n = 30; n >= 1; n--) {
    all.add(c('心诉(2026)【电视剧】from 360', '[iqiyi] 心诉第$n集集名$n', n));
    all.add(c('[migu]《心诉》第${n.toString().padLeft(2, '0')}集：副标题$n', '第$n集', n));
    all.add(c('心诉(2026)【电视剧】from 360', '[qiyi] 第3集', n));
  }
  return all;
}

void main() {
  test('real raw qiyi payload: one clean work, ep 01, bundle first', () {
    Map<String, Object?> raw() => {
      'success': true,
      'animes': [
        {
          'animeId': 240396,
          'animeTitle': '心诉(2026)【电视剧】from 360',
          'type': '电视剧',
          'episodes': [
            for (var n = 1; n <= 3; n++)
              {'episodeId': 10000 + n, 'episodeTitle': '[qiyi] 第$n集'},
          ],
        },
      ],
    };
    final all = <DanmakuCandidate>[];
    for (final kind in [
      DanmakuSourceKind.configSearch,
      DanmakuSourceKind.customApi,
      DanmakuSourceKind.bundleDanmuApi,
    ]) {
      all.addAll(
        DanmakuSources.parseSearchResults(
          raw(),
          context: const DanmakuRequestContext(title: '心诉', episodeNumber: 1),
          baseUrl: 'https://example.com/${kind.name}',
        ),
      );
    }
    expect(all.length, 3);
    expect(all.first.episodeNumber, 1);
    expect(DanmakuCandidate.candidatePlatformOf(all.first), '爱奇艺');
    final groups = groupDanmakuCandidates(all);
    expect(groups.length, 1, reason: groups.keys.toString());
    final rows = groups.values.single;
    expect(rows.length, 1);
    expect(danmakuSourceLabelOf(rows.first), isNotEmpty);
    expect(danmakuSeriesTitle(rows.first.title), '心诉');
    expect(danmakuEpisodeNumberLabelOf(rows.first), '01');
  });

  test('v1434 multi shapes group per platform/source, cat first', () {
    final groups = groupDanmakuCandidates(fixture());
    expect(groups.length, 2);
    final first = groups.values.first.first;
    expect(first.kind, DanmakuSourceKind.bundleDanmuApi);
    expect(danmakuSourceLabelOf(first), '猫源自带');
    for (final g in groups.values) {
      final rows = danmakuEpisodeRowsOf(g);
      expect(rows.length, 30);
      expect(rows.first.episodeNumber, 1);
      expect(rows.last.episodeNumber, 30);
      expect(danmakuEpisodeNumberLabelOf(rows.first), '01');
      expect(danmakuEpisodeNumberLabelOf(rows.last), '30');
    }
    final sorted = danmakuSortBySourcePriority(fixture());
    expect(sorted.first.kind, DanmakuSourceKind.bundleDanmuApi);
    expect(sorted.last.kind, DanmakuSourceKind.customApi);
  });

  test('v1434 episode name strips raw api prefixes', () {
    expect(
      danmakuEpisodeNameOf(
        c('心诉(2026)【电视剧】from 360', '[iqiyi] 心诉第10集这婚我不结了', 10),
      ),
      '这婚我不结了',
    );
    expect(
      danmakuEpisodeNameOf(c('[migu]《心诉》第01集：徒弟首秀就碰上师父', '第1集', 1)),
      '第1集',
    );
    expect(
      danmakuEpisodeNameOf(c('心诉(2026)【电视剧】from 360', '[qiyi] 第3集', 3)),
      '第3集',
    );
  });

  testWidgets('danmu source tabs: cat first, my source after', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: DanmuSourceWebPage(
          sources: [
            (
              name: '猫源自带',
              url: 'http://127.0.0.1:9978/website/danmu/fe',
              script: null,
            ),
            (
              name: '我的源',
              url: 'https://danmu.example.com/TOKEN/',
              script: null,
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    expect(find.text('猫源自带'), findsOneWidget);
    expect(find.text('我的源'), findsOneWidget);
    final catX = tester.getTopLeft(find.text('猫源自带')).dx;
    final myX = tester.getTopLeft(find.text('我的源')).dx;
    expect(catX, lessThan(myX));
    await tester.tap(find.text('我的源'));
    await tester.pump();
  });
}
