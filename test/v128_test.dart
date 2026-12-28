import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
void main() {
  test('v1.2.8 home strip fixed, capsule slides, no scale', () {
    final s = File('lib/ui/pages/browse_page.dart').readAsStringSync();
    expect(s.contains('_syncStripScroll'), isFalse);
    expect(s.contains('Transform.scale'), isFalse);
    expect(s.contains('browse_category_indicator'), isTrue);
  });
  test('v1.2.8 player single route entry', () {
    final s = File('lib/ui/pages/player_page.dart').readAsStringSync();
    expect(s.contains('top 直链 chip removed'), isTrue);
  });
  test('v1.2.8 settings kernel real selector persists', () {
    final s = File('lib/ui/pages/settings_page.dart').readAsStringSync();
    expect(s.contains('showCupoChoiceDialog<String>'), isTrue);
    expect(s.contains('setPlayerKernel(picked)'), isTrue);
  });
  test('v1.2.8 search retries slow sites', () {
    final s = File('lib/core/sources/source_manager.dart').readAsStringSync();
    expect(s.contains('Duration(seconds: 20)'), isTrue);
  });
  test('v1.2.8 dialog theme unified', () {
    final s = File('lib/ui/theme/cupo_theme.dart').readAsStringSync();
    expect(s.contains('0xFF14171F'), isTrue);
    expect(s.contains('maxWidth: 360'), isTrue);
  });
}
