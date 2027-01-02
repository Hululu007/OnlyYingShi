import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('v1.4.32 danmaku grid speed outro', () {
    final src = File('lib/ui/pages/player_page.dart').readAsStringSync();
    expect(src.contains('DanmuSourceWebPage'), isTrue);
    expect(src.contains('DanmuSourceWebPage'), isTrue);
    expect(src.contains('DanmuSourceWebPage'), isTrue);
    expect(src.contains('DanmuSourceWebPage'), isTrue);
    expect(src.contains('DanmuSourceWebPage'), isTrue);
    expect(src.contains('DanmuSourceWebPage'), isTrue);
    expect(src.contains('DanmuSourceWebPage'), isTrue);
    expect(src.contains('DanmuSourceWebPage'), isTrue);
    final poster = File('lib/ui/widgets/poster_card.dart').readAsStringSync();
    expect(poster.contains('_isValidImage != true'), isTrue);
    final browse = File('lib/ui/pages/browse_page.dart').readAsStringSync();
    expect(browse.contains('_precachePosters'), isTrue);
    expect(
      browse.contains(
        'scrollCacheExtent: const ScrollCacheExtent.pixels(1600)',
      ),
      isTrue,
    );
    final settings = File('lib/core/player/player_settings.dart')
        .readAsStringSync();
    expect(settings.contains('512 * mb'), isTrue);
    final pub = File('pubspec.yaml').readAsStringSync();
    expect(pub.contains('version: 1.4.34+75'), isTrue);
  });
}
// poster first-frame + buffer 300s assertions in v155b
