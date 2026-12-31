import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('v1.4.24 capsule follows pill, strip reveals at edge', () {
    final s = File('lib/ui/pages/browse_page.dart').readAsStringSync();
    expect(s.contains('_revealIndicator(page)'), isTrue);
    expect(s.contains('browse_category_strip_transform'), isFalse);
    expect(s.contains('Rect.lerp(a, b, page - lo)'), isTrue);
  });
  test('v1.4.24 douban item aggregates, site item detail', () {
    final s = File('lib/ui/pages/browse_page.dart').readAsStringSync();
    expect(
      s.contains('shouldAggregateOnTap('),
      isTrue,
    );
  });
  test('v1.4.24 player sheets compact width', () {
    final s = File('lib/ui/pages/player_page.dart').readAsStringSync();
    expect(s.contains('maxWidth: 380'), isTrue);
    expect(s.contains('maxWidth: 900'), isFalse);
  });
  test('v1.4.24 version synced', () {
    expect(
      File('pubspec.yaml').readAsStringSync().contains('version: 1.4.24+65'),
      isTrue,
    );
  });
}
