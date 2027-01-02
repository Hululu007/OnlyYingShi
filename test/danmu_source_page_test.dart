import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

void main() {
  test('LogVar script drives manual match search', () {
    final s = DanmakuSources.logVarManualMatchScript('庆余年');
    expect(s, contains('switchSection'));
    expect(s, contains('接口调试'));
    expect(s, contains('switchDanmuTestTab'));
    expect(s, contains('manual-search-keyword'));
    expect(s, contains('manualSearchAnime'));
    expect(s, contains('庆余年'));
    expect(s, contains('__onlyLogVarManual'));
  });
}
