import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

DanmakuCandidate c(
  String title,
  String ep,
  int n, {
  String platform = '',
  String url = '',
}) => DanmakuCandidate(
  url: url.isEmpty ? 'https://x/$n' : url,
  kind: DanmakuSourceKind.configSearchPage,
  title: title,
  platform: platform,
  episodeName: ep,
  episodeNumber: n,
  score: 0,
);
void main() {
  test('v1433 multi shapes each platform 30 ascending', () {
    final all = <DanmakuCandidate>[];
    for (var n = 30; n >= 1; n--) {
      all.add(c('心诉(2026)【国产剧】', '【iqiyi】第$n集 心诉', n));
      all.add(
        c('[migu]《心诉》第${n.toString().padLeft(2, '0')}集：副标题$n', '第$n集', n),
      );
      all.add(c('心诉', '[360] 心诉 第$n集', n));
    }
    final g = groupDanmakuCandidates(all);
    expect(g.length, 3);
    for (final list in g.values) {
      expect(list.length, 30);
      expect(
        list.map((e) => e.episodeNumber).toList(),
        List.generate(30, (i) => i + 1),
      );
    }
    expect(
      all.map(DanmakuCandidate.candidatePlatformOf).toSet(),
      containsAll(<String>{'爱奇艺', '咪咕视频', '360影视'}),
    );
  });
  test('v1433 unknown platforms split by duplicate episode', () {
    final all = <DanmakuCandidate>[];
    for (var n = 1; n <= 30; n++) {
      all.add(c('心诉', '第$n集', n));
      all.add(c('心诉', '第$n集', n));
    }
    final g = groupDanmakuCandidates(all);
    expect(g.length, 2);
    expect(g.values.map((e) => e.length), everyElement(30));
  });
  test('v1433 title shapes platform in url and from suffix', () {
    expect(
      DanmakuCandidate.candidatePlatformOf(c('心诉 fromyouku', '第1集', 1)),
      '优酷',
    );
    expect(
      DanmakuCandidate.candidatePlatformOf(
        c('心诉', '第1集', 1, url: 'https://api.example/migu/1'),
      ),
      '咪咕视频',
    );
  });
}
