import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:only_yingshi/core/sources/source_manager.dart';
import 'package:only_yingshi/core/storage/storage_service.dart';
import 'package:only_yingshi/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Press-and-slide scrubbing on the mobile floating bottom bar
/// (HupuHub-style): press and slide immediately (no hold), highlight pill
/// follows the finger, release to switch; sliding off the bar or a
/// gesture cancel rebounds without switching; plain taps keep working.
/// Regression: v1.1.4 used a 300ms long-press recognizer, which real
/// press-and-slide motion rejected before the deadline; the old test hid
/// that by holding still 350ms first.
void main() {
  Future<void> pumpMobileShell(
    WidgetTester tester, {
    Map<String, Object> prefs = const {},
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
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

  testWidgets('press-and-slide immediately (no hold): pill follows finger '
      'across capsule and search circle, release switches to search', (
    tester,
  ) async {
    await pumpMobileShell(tester);
    expectOnHome(tester);
    expect(
      indicatorRect(tester).center.dx,
      closeTo(itemCenter(tester, 0).dx, 2),
    );

    final gesture = await tester.startGesture(itemCenter(tester, 0));
    // Real-device motion: slide right away in small steps, no hold.
    final start = itemCenter(tester, 0);
    final target = itemCenter(tester, 3);
    for (var i = 1; i <= 6; i++) {
      await gesture.moveTo(Offset.lerp(start, target, i / 6)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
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
    expect(indicatorRect(tester).width, greaterThan(44));
    expect(indicatorRect(tester).height, greaterThan(44));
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

  testWidgets('hold still first, then slide also scrubs', (tester) async {
    await pumpMobileShell(tester);
    final gesture = await tester.startGesture(itemCenter(tester, 0));
    await tester.pump(const Duration(milliseconds: 450));
    await gesture.moveTo(itemCenter(tester, 3));
    await settle(tester, 150);
    expect(
      indicatorRect(tester).center.dx,
      closeTo(itemCenter(tester, 3).dx, 2),
    );
    await gesture.up();
    await settle(tester, 350);
    expectOffHome(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'nav auto-hide switch: off keeps bar, on hides on scroll and returns',
    (tester) async {
      await pumpMobileShell(tester);
      Offset slideOffset() => tester
          .widget<AnimatedSlide>(
            find.byKey(const ValueKey('mobile_bottom_bar_slide')),
          )
          .offset;
      expect(slideOffset(), Offset.zero);

      await tester.tap(find.byKey(const ValueKey('mobile_bottom_item_4')));
      await settle(tester, 350);
      // Phone second-level menu: 界面与导航 group entry first.
      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_group_entry_5')),
      );
      await tester.tap(find.byKey(const ValueKey('settings_group_entry_5')));
      await settle(tester, 350);
      final switchFinder = find.byKey(
        const ValueKey('settings_nav_auto_hide_switch'),
      );
      await tester.ensureVisible(switchFinder);
      await settle(tester, 200);
      await tester.tap(switchFinder);
      await settle(tester, 200);
      expect(
        tester
            .widget<Switch>(
              find.descendant(
                of: switchFinder,
                matching: find.byType(Switch),
              ),
            )
            .value,
        isTrue,
      );

      // Open the long 播放器 group and scroll: bar hides, returns on stop.
      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_group_back')),
      );
      await settle(tester, 200);
      await tester.tap(find.byKey(const ValueKey('settings_group_back')));
      await settle(tester, 350);
      await tester.tap(find.byKey(const ValueKey('settings_group_entry_0')));
      await settle(tester, 350);
      final scrollGesture =
          await tester.startGesture(const Offset(195, 650));
      for (var i = 0; i < 8; i++) {
        await scrollGesture.moveBy(const Offset(0, -30));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(slideOffset().dy, greaterThan(0));
      await scrollGesture.up();
      await tester.pump(const Duration(milliseconds: 1100));
      await settle(tester, 350);
      expect(slideOffset(), Offset.zero);
      expect(tester.takeException(), isNull);
    },
  );
}
