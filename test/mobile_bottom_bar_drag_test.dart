import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:only_yingshi/core/sources/source_manager.dart';
import 'package:only_yingshi/core/storage/storage_service.dart';
import 'package:only_yingshi/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Press-and-slide scrubbing on the mobile floating bottom bar
/// (HupuHub-style): long-press, slide with the highlight pill following the
/// finger, release to switch; sliding off the bar or a gesture cancel
/// rebounds without switching; plain taps keep working.
void main() {
  Future<void> pumpMobileShell(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync(
      'only_mobile_bar_drag_',
    );
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final storage = StorageService(supportDirectory: tempDir);
    await storage.init();
    final manager = SourceManager(storage: storage);
    await manager.init();

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(CupoXApp(sourceManager: manager));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  Offset itemCenter(WidgetTester tester, int tabIndex) =>
      tester.getCenter(find.byKey(ValueKey('mobile_bottom_item_$tabIndex')));

  Offset searchCenter(WidgetTester tester) =>
      tester.getCenter(find.byKey(const ValueKey('mobile_search_circle_btn')));

  Rect indicatorRect(WidgetTester tester) =>
      tester.getRect(find.byKey(const ValueKey('mobile_bottom_bar_indicator')));

  /// Implicit animations start on the frame after the state change, so
  /// draw that frame first, then advance past the animation duration.
  Future<void> settle(WidgetTester tester, int milliseconds) async {
    await tester.pump();
    await tester.pump(Duration(milliseconds: milliseconds));
  }

  /// The home-only top bar (site switcher) proves 首页 is still selected.
  void expectOnHome(WidgetTester tester) {
    expect(find.byIcon(Icons.swap_horiz_rounded), findsOneWidget);
  }

  void expectOffHome(WidgetTester tester) {
    expect(find.byIcon(Icons.swap_horiz_rounded), findsNothing);
  }

  testWidgets('long-press slide: pill follows finger across capsule and search '
      'circle, release switches to search', (tester) async {
    await pumpMobileShell(tester);
    expectOnHome(tester);
    expect(
      indicatorRect(tester).center.dx,
      closeTo(itemCenter(tester, 0).dx, 2),
    );

    final gesture = await tester.startGesture(itemCenter(tester, 0));
    // Hold past the 300ms long-press threshold, then slide to 追剧.
    await tester.pump(const Duration(milliseconds: 350));
    await gesture.moveTo(itemCenter(tester, 3));
    await settle(tester, 150);

    // Pill tracks the finger mid-scrub but nothing has switched yet.
    expect(
      indicatorRect(tester).center.dx,
      closeTo(itemCenter(tester, 3).dx, 2),
    );
    expectOnHome(tester);

    // Continue onto the separate search circle: pill morphs round.
    await gesture.moveTo(searchCenter(tester));
    await settle(tester, 200);
    expect(
      indicatorRect(tester).center.dx,
      closeTo(searchCenter(tester).dx, 2),
    );
    expect(indicatorRect(tester).width, greaterThan(55));
    expect(indicatorRect(tester).height, greaterThan(55));
    expectOnHome(tester);

    await gesture.up();
    await settle(tester, 350);
    expectOffHome(tester);
    expect(
      indicatorRect(tester).center.dx,
      closeTo(searchCenter(tester).dx, 2),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'sliding far off the bar and releasing cancels and rebounds home',
    (tester) async {
      await pumpMobileShell(tester);

      final gesture = await tester.startGesture(itemCenter(tester, 0));
      await tester.pump(const Duration(milliseconds: 350));
      await gesture.moveTo(itemCenter(tester, 4));
      await settle(tester, 150);
      expect(
        indicatorRect(tester).center.dx,
        closeTo(itemCenter(tester, 4).dx, 2),
      );

      // Drag well above the bar: release now counts as a cancel.
      await gesture.moveTo(
        Offset(itemCenter(tester, 4).dx, itemCenter(tester, 4).dy - 160),
      );
      await settle(tester, 150);
      await gesture.up();
      await settle(tester, 350);

      expectOnHome(tester);
      expect(
        indicatorRect(tester).center.dx,
        closeTo(itemCenter(tester, 0).dx, 2),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('gesture cancel mid-scrub rebounds without switching', (
    tester,
  ) async {
    await pumpMobileShell(tester);

    final gesture = await tester.startGesture(itemCenter(tester, 0));
    await tester.pump(const Duration(milliseconds: 350));
    await gesture.moveTo(itemCenter(tester, 1));
    await settle(tester, 150);
    await gesture.cancel();
    await settle(tester, 350);

    expectOnHome(tester);
    expect(
      indicatorRect(tester).center.dx,
      closeTo(itemCenter(tester, 0).dx, 2),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'plain taps still switch instantly; long-press release on an item '
    'selects it',
    (tester) async {
      await pumpMobileShell(tester);

      await tester.tap(find.byKey(const ValueKey('mobile_bottom_item_1')));
      await settle(tester, 350);
      expectOffHome(tester);
      expect(
        indicatorRect(tester).center.dx,
        closeTo(itemCenter(tester, 1).dx, 2),
      );

      await tester.tap(find.byKey(const ValueKey('mobile_bottom_item_0')));
      await settle(tester, 350);
      expectOnHome(tester);

      await tester.tap(find.byKey(const ValueKey('mobile_search_circle_btn')));
      await settle(tester, 350);
      expectOffHome(tester);
      expect(
        indicatorRect(tester).center.dx,
        closeTo(searchCenter(tester).dx, 2),
      );

      // Long-press 设置 without sliding, release: selects 设置.
      await tester.longPress(
        find.byKey(const ValueKey('mobile_bottom_item_4')),
      );
      await settle(tester, 350);
      expectOffHome(tester);
      expect(
        indicatorRect(tester).center.dx,
        closeTo(itemCenter(tester, 4).dx, 2),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
