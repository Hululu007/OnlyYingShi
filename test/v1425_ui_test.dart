import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
void main() {
  test('v1425 UI', () {
    final poster = File('lib/ui/widgets/poster_card.dart').readAsStringSync();
    expect(poster.contains('直连'), isFalse);
    expect(poster.contains('豆瓣 '), isTrue);
    final lib = File('lib/ui/pages/library_page.dart').readAsStringSync();
    expect(lib.indexOf('_WatchFootprintCard('), lessThan(lib.indexOf('_WatchHeatmapCard(')));
    expect(lib.contains('追剧足迹'), isTrue);
    expect(lib.contains('追剧时光热力'), isTrue);
    final player = File('lib/ui/pages/player_page.dart').readAsStringSync();
    expect(player.contains('Icons.skip_previous'), isTrue);
    expect(player.contains('Icons.skip_next'), isTrue);
    expect(player.contains('更多功能'), isTrue);
    expect(File('lib/ui/pages/browse_page.dart').readAsStringSync().contains('_backfillDoubanRatings'), isTrue);
    expect(File('pubspec.yaml').readAsStringSync().contains('1.4.25+66'), isTrue);
  });
}
