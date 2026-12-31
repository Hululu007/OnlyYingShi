import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

void main() {
  test('platform from iqiyi/migu parsed to names', () {
    expect(DanmakuCandidate.normalizePlatformName('iqiyi'), '爱奇艺');
    expect(DanmakuCandidate.normalizePlatformName('migu'), '咪咕视频');
    expect(DanmakuCandidate.cleanCandidateTitle('长安的荔枝 from iqiyi'), '长安的荔枝');
    const c = DanmakuCandidate(url: '', kind: DanmakuSourceKind.configSearchPage, title: '长安的荔枝 from migu', episodeName: '第1集', episodeNumber: 1);
    expect(DanmakuCandidate.candidatePlatformOf(c), '咪咕视频');
  });
}
