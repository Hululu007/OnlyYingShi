import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/models/site_config.dart';

void main() {
  test('v1.4.25 chip selected red and dialogs narrow in theme', () {
    final t = File('lib/ui/theme/cupo_theme.dart').readAsStringSync();
    expect(t.contains('selectedColor: CupoColors.red'), isTrue);
    expect(t.contains('maxWidth: 360'), isTrue);
    final s = File('lib/ui/pages/settings_page.dart').readAsStringSync();
    expect(s.contains('width: 440,'), isFalse);
    expect(s.contains('width: 460,'), isFalse);
  });
  test('v1.4.25 rail settings order, switcher all sites, type routing', () {
    final search = File('lib/ui/pages/search_page.dart').readAsStringSync();
    expect(search.contains('groupOf'), isFalse);
    final sm = File(
      'lib/core/sources/source_manager.dart',
    ).readAsStringSync();
    expect(sm.contains('shouldAggregateOnTap'), isTrue);
    expect(sm.contains('!s.isConfigCenterSite'), isTrue); // v1.4.25: +push/webpage exclusions, multiline
    final shell = File('lib/ui/shell/cupo_shell.dart').readAsStringSync();
    expect('shouldAggregateOnTap'.allMatches(shell).length, 2);
  });
  test('v1.4.25 info site by indexs marker not name', () {
    const info = SiteConfig(
      key: 'xyz',
      name: '随便叫什么',
      apiUrl: 'x',
      indexs: true,
    );
    const content = SiteConfig(key: 'a', name: '豆瓣推荐', apiUrl: 'x');
    expect(info.isInfoSite, isTrue);
    expect(content.isInfoSite, isFalse);
  });
  test('v1.4.25 chevron only when tappable', () {
    final r = File('lib/ui/widgets/settings_rows.dart').readAsStringSync();
    expect(r.contains('showChevron && onTap != null'), isTrue);
  });
}
