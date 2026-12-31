import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('v1.4.24 playback panels pop up centered and narrow', () {
    final src = File('lib/ui/pages/player_page.dart').readAsStringSync();
    expect(src.contains('showModalBottomSheet'), isFalse);
    expect(src.contains('maxWidth: 380'), isTrue);
    expect(src.contains('maxHeight: size.height * 0.86'), isTrue);
    expect(src.contains('child: Center('), isTrue);
    expect('_showPlayerPanel<'.allMatches(src).length, greaterThanOrEqualTo(9));
  });
  test('v1.4.24 danmaku API glass manager CRUD entry', () {
    final s = File('lib/ui/pages/settings_page.dart').readAsStringSync();
    expect(s.contains('_showDanmakuApiManager'), isTrue);
    expect(s.contains('showCupoGlassDialog<DanmakuApiSource>'), isTrue);
    expect(s.contains('danmaku_api_add_button'), isTrue);
  });
}
