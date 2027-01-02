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

  test('cat source fills drama name and auto searches', () {
    final js = DanmakuSources.catManualSearchScript('心诉');
    expect(js, contains('心诉'));
    expect(js, contains('搜索'));
    expect(js, contains('findInput'));
  });

  test('my source waits for visible manual input before searching', () {
    final js = DanmakuSources.logVarManualMatchScript('心诉');
    expect(js, contains('vis(input)'));
    expect(js, contains('手动匹配'));
    expect(js.indexOf('vis(input)'), lessThan(js.indexOf('manualSearchAnime')));
  });
}
