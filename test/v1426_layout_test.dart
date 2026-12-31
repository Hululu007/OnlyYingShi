import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('v1.4.26 playback layout + more wiring + titles + buffer caps', () {
    final player = File('lib/ui/pages/player_page.dart').readAsStringSync();
    final lib = File('lib/ui/pages/library_page.dart').readAsStringSync();
    final dev = File('lib/core/utils/device_profile.dart').readAsStringSync();
    final start = player.lastIndexOf('上一集');
    final seg = player.substring(start - 200, start + 9000);
    expect(seg.indexOf('上一集') < seg.indexOf('暂停'), isTrue);
    expect(seg.indexOf('暂停') < seg.indexOf('下一集'), isTrue);
    expect(seg, contains('enabled: _episodeIndex > 0'));
    expect(seg, contains('enabled: _hasNextEpisode'));
    expect(seg, contains("label: '弹幕'"));
    expect(seg, isNot(contains('_doviPillLabel')));
    final moreStart = player.indexOf('更多功能') - 300;
    expect(moreStart, greaterThanOrEqualTo(0));
    final moreSeg = player.substring(moreStart, moreStart + 4500);
    expect(moreSeg.indexOf('_skipControls') < moreSeg.indexOf('更多功能'), isTrue);
    expect(moreSeg.indexOf('更多功能') < moreSeg.indexOf('播放倍速'), isTrue);
    for (final h in [
      '_cycleDoviMode()',
      '_showKernelSheet()',
      '_showHwdecSheet()',
      '_cycleAspectRatio()',
      '_enterPictureInPicture()',
      'more_dovi_chip',
      'more_kernel_chip',
      'more_hwdec_chip',
      'more_aspect_chip',
      'more_pip_chip',
    ]) {
      expect(moreSeg, contains(h), reason: h);
    }
    expect(
      'Duration(milliseconds: 400)'.allMatches(moreSeg).length,
      greaterThanOrEqualTo(2),
    );
    expect(moreSeg, isNot(contains("Text('弹幕')")));
    expect(moreSeg, isNot(contains('投屏')));
    expect('player_cast_btn'.allMatches(player).length, 1);
    expect(lib, contains('追剧足迹'));
    expect(lib, contains('追剧时光'));
    expect(lib, isNot(contains('追剧时光热力')));
    expect(dev, contains('maxMemoryBytes'));
    expect(dev, contains('1024'));
    expect(File('pubspec.yaml').readAsStringSync(), contains('1.4.26+67'));
  });
}
