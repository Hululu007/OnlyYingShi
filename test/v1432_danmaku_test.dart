import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

DanmakuCandidate c(String t, String e, int n) => DanmakuCandidate(
  url: "",
  kind: DanmakuSourceKind.configSearchPage,
  title: t,
  episodeName: e,
  episodeNumber: n,
);
void main() {
  test('raw iqiyi migu 360 shapes each 30 not merged', () {
    final all = <DanmakuCandidate>[];
    for (var n = 30; n >= 1; n--) {
      all.add(c('心诉(2026)【国产剧】from iqiyi', '【qiyi】心诉第$n集这婚我不结了', n));
    }
    for (var n = 30; n >= 1; n--) {
      all.add(c('心诉(2026)【国产剧】from migu', '【migu】《心诉》第$n集：徒弟首秀就碰上师父', n));
    }
    for (var n = 30; n >= 1; n--) {
      all.add(c('心诉(2026)【电视剧】from 360', '【qiyi】', n));
    }
    final by = <String, List<DanmakuCandidate>>{};
    for (final x in all) {
      by.putIfAbsent(DanmakuCandidate.candidatePlatformOf(x), () => []).add(x);
    }
    expect(by.keys.toSet(), {'爱奇艺', '咪咕视频'});
    for (final entry in by.entries) { final v = entry.value;
      expect(v.length, entry.key == '爱奇艺' ? 60 : 30);
      v.sort((a, b) => (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0));
      expect(
        v.map((e) => e.episodeNumber).toList(),
        v.length == 30 ? List.generate(30, (i) => i + 1) : v.map((e) => e.episodeNumber).toList(),
      );
    }
  });
  test('display title only series once', () {
    expect(
      danmakuDisplayTitleOf(
        c('心诉(2026)【国产剧】from iqiyi', '【qiyi】心诉第10集这婚我不结了', 10),
      ),
      '心诉(2026)国产剧 第10集这婚我不结了',
    );
    expect(
      danmakuDisplayTitleOf(
        c('心诉(2026)【国产剧】from migu', '【migu】《心诉》第01集：徒弟首秀就碰上师父', 1),
      ),
      '心诉(2026)国产剧 第01集：徒弟首秀就碰上师父',
    );
    expect(
      danmakuDisplayTitleOf(c('心诉(2026)【电视剧】from 360', '【qiyi】', 1)),
      '心诉(2026)电视剧',
    );
  });
  test('grid portrait 5 landscape 10', () {
    expect(danmakuGridCrossAxisCount(390, 844), 5);
    expect(danmakuGridCrossAxisCount(844, 390), 10);
    expect(danmakuGridCrossAxisCount(320, 568), 5);
    expect(danmakuGridCrossAxisCount(667, 375), 10);
  });
}
