import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

List<DanmakuCandidate> parse(String name, List<Map<String, Object?>> animes) =>
    DanmakuSources.parseSearchResults(
      {'success': true, 'animes': animes},
      context: DanmakuRequestContext(title: name, episodeNumber: 1),
      baseUrl: 'https://example.com',
    );
void main() {
  test('新聊斋 qq 每集独立条目合并为一条', () {
    final all = parse('新聊斋', [
      for (var n = 1; n <= 3; n++)
        {
          'animeId': n,
          'animeTitle':
              '新聊斋(2026)【国产剧】 - 【qq】 0$n:美人首(${['一', '二', '三'][n - 1]})',
          'type': '国产剧',
          'episodes': [
            {
              'episodeId': 100 + n,
              'episodeTitle': '0$n:美人首(${['一', '二', '三'][n - 1]})',
            },
          ],
        },
    ]);
    final groups = groupDanmakuCandidates(all);
    expect(groups.length, 1);
    expect(groups.keys.single, '新聊斋');
    expect(groups.values.single.length, 3);
    expect(danmakuEpisodeNumberLabelOf(all.first), '01');
    expect(danmakuEpisodeNameOf(all.first), '美人首(一)');
  });
  test('心诉 qiyi from 360 形状', () {
    final all = parse('心诉', [
      {
        'animeId': 240396,
        'animeTitle': '心诉(2026)【电视剧】from 360',
        'type': '电视剧',
        'episodes': [
          {'episodeId': 10001, 'episodeTitle': '[qiyi] 第1集'},
        ],
      },
    ]);
    expect(DanmakuCandidate.candidatePlatformOf(all.single), '爱奇艺');
    expect(danmakuSeriesTitle(all.single.title), '心诉');
    expect(danmakuEpisodeNumberLabelOf(all.single), '01');
  });
  test('小城良方/云初令 qiyi 集名无集号按序编号', () {
    for (final name in ['小城良方', '云初令']) {
      final all = parse(name, [
        {
          'animeId': 1,
          'animeTitle': '$name(2026)【电视剧】-【qiyi】',
          'type': '电视剧',
          'episodes': [
            for (var n = 1; n <= 3; n++)
              {'episodeId': 20000 + n, 'episodeTitle': name},
          ],
        },
      ]);
      expect(all.length, 3, reason: name);
      expect(
        DanmakuCandidate.candidatePlatformOf(all.first),
        '爱奇艺',
        reason: name,
      );
      expect(danmakuSeriesTitle(all.first.title), name, reason: name);
      expect(all.map(danmakuEpisodeNumberLabelOf).toList(), [
        '01',
        '02',
        '03',
      ], reason: name);
      expect(groupDanmakuCandidates(all).length, 1, reason: name);
    }
  });
}
