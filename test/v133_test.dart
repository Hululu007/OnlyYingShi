import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('v1.4.24 no bare AlertDialog anywhere in lib', () {
    var bare = 0;
    var glass = 0;
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final s = f.readAsStringSync();
      bare += RegExp(r'(?<!Cupo)AlertDialog\(').allMatches(s).length;
      glass += 'CupoAlertDialog('.allMatches(s).length;
      expect(s.contains('showModalBottomSheet'), isFalse, reason: f.path);
    }
    expect(bare, 0);
    // v1.4.24 danmaku dedup removed one dialog entry: 25 glass dialogs (v1.4.24 add-subscription moved to showCupoGlassDialog),
    // still zero bare AlertDialog (asserted above).
    // v1.4.24 tracking calendar removed: its day dialog went with it (24).
    expect(glass, greaterThanOrEqualTo(24));
    final theme = File('lib/ui/theme/cupo_theme.dart').readAsStringSync();
    expect(theme.contains('maxWidth: 360'), isTrue);
    expect(theme.contains('0xFF14171F'), isTrue);
  });

  test('v1.4.24 player settings renamed, danmaku row removed, subgroups', () {
    final s = File('lib/ui/pages/settings_page.dart').readAsStringSync();
    expect(s.contains('播放器与弹幕'), isFalse);
    expect(s.contains("title: '播放器设置'"), isTrue);
    expect(s.contains('settings_danmaku_row'), isFalse);
    for (final k in ['kernel', 'picture', 'audio', 'gesture', 'buffer']) {
      expect(s.contains("player_subgroup_$k"), isTrue);
      expect(s.contains("_playerSubgroup == '$k'"), isTrue);
    }
    expect(s.contains('player_subgroup_back'), isTrue);
    // 弹幕服务 group remains the only danmaku entry.
    expect(s.contains("title: '弹幕服务'"), isTrue);
  });

  test('v1.4.24 settings live source manager add/delete m3u', () {
    final s = File('lib/ui/pages/settings_page.dart').readAsStringSync();
    expect(s.contains('直播源管理'), isTrue);
    expect(s.contains('settings_live_import_url_field'), isTrue);
    expect(s.contains('settings_live_import_confirm_btn'), isTrue);
    expect(s.contains('fetchLiveChannels'), isTrue);
    expect(s.contains('addLiveSource'), isTrue);
    expect(s.contains('removeLiveSource'), isTrue);
  });
}
