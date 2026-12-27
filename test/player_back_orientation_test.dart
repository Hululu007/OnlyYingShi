import 'dart:io';

import 'package:only_yingshi/core/models/playback_models.dart';
import 'package:only_yingshi/core/models/vod_item.dart';
import 'package:only_yingshi/core/player/vod_remote_navigator.dart';
import 'package:only_yingshi/core/sources/source_manager.dart';
import 'package:only_yingshi/core/storage/storage_service.dart';
import 'package:only_yingshi/core/utils/device_profile.dart';
import 'package:only_yingshi/ui/pages/player_page.dart';
import 'package:only_yingshi/ui/theme/cupo_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _back = find.byKey(const ValueKey('player_back_btn'));
final _rotate = find.byKey(const ValueKey('player_osd_rotate_btn'));
final _player = find.byType(PlayerPage);
const _portrait = Size(393, 852);
const _vod = VodItem(
  id: 'vod1',
  siteKey: 'site_a',
  siteName: '测试站',
  title: '测试影片',
  playSources: [
    PlaySource(
      name: '线路一',
      episodes: [
        PlayEpisode(name: '第1集', url: 'https://example.invalid/one.m3u8'),
        PlayEpisode(name: '第2集', url: 'https://example.invalid/two.m3u8'),
      ],
    ),
  ],
);

class _FakeManager extends SourceManager {
  _FakeManager({required super.storage});

  @override
  Future<PlayableStream> resolveEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) async => PlayableStream(url: episode.url, useLocalProxy: false);
}

Future<SourceManager> _source({Directory? directory}) async {
  SharedPreferences.setMockInitialValues({});
  final manager = _FakeManager(
    storage: StorageService(
      preferences: await SharedPreferences.getInstance(),
      supportDirectory: directory ?? Directory.systemTemp,
    ),
  );
  addTearDown(manager.dispose);
  return manager;
}

void _setViewport(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _open(WidgetTester tester, {Size size = _portrait}) async {
  final source = await _source();
  _setViewport(tester, size);
  await tester.pumpWidget(
    MaterialApp(
      theme: CupoTheme.build(),
      home: const Scaffold(body: Text('上级页面')),
    ),
  );
  await _pushPlayer(tester, source);
}

Future<void> _pushPlayer(WidgetTester tester, SourceManager source) async {
  Navigator.of(tester.element(find.text('上级页面'))).push(
    MaterialPageRoute<void>(
      builder: (_) => PlayerPage.vod(
        sourceManager: source,
        vod: _vod,
        testDisableNativePlayer: true,
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(_player, findsOneWidget);
}

Future<void> _focusOsd(WidgetTester tester) async {
  // VOD: ArrowDown focuses the OSD play/pause control on TV
  // (ArrowLeft/Right seek instead).
  await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
  await tester.pumpAndSettle();
  expect(FocusManager.instance.primaryFocus?.debugLabel, 'PlayerOsdPlayPause');
}

Future<void> _goBack(WidgetTester tester) async {
  await tester.sendKeyEvent(
    LogicalKeyboardKey.goBack,
    physicalKey: PhysicalKeyboardKey.escape,
  );
  await tester.pumpAndSettle();
}

List<Object?> _recordChrome(WidgetTester tester) {
  final calls = <Object?>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'SystemChrome.setPreferredOrientations' ||
        call.method == 'SystemChrome.setEnabledSystemUIMode') {
      calls.add(call.arguments);
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return calls;
}

void main() {
  tearDown(() {
    CupoDeviceProfile.resetForTesting();
    PlayerPage.resetOrientationStateForTesting();
  });

  testWidgets('左上角返回一次退出，即使 TV 播控栏已有焦点', (tester) async {
    CupoDeviceProfile.debugOverrideIsTv = true;
    await _open(tester, size: const Size(960, 540));
    await _focusOsd(tester);
    expect(tester.getSize(_back).shortestSide, greaterThanOrEqualTo(44));
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(_player, findsNothing);
    expect(find.text('上级页面'), findsOneWidget);
  });

  for (final state in ['显示', '隐藏', '获焦']) {
    testWidgets('手机系统返回退出点播，播控栏状态为$state', (tester) async {
      CupoDeviceProfile.debugOverrideIsMobileTouch = true;
      await _open(tester);
      if (state == '获焦') {
        // Touch taps don't take keyboard focus on mobile; Tab into the OSD.
        for (var i = 0; i < 12; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          if (FocusManager.instance.primaryFocus?.debugLabel !=
              'PlayerRoot') {
            break;
          }
        }
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          isNot('PlayerRoot'),
        );
      }
      if (state == '隐藏') {
        await tester.tapAt(tester.getCenter(_player));
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        expect(_back.hitTestable(), findsNothing);
      }
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_player, findsNothing);
      expect(find.text('上级页面'), findsOneWidget);
    });
  }

  test('goBack 在点播中仅对可见且获焦的播控栏先收起', () {
    for (final focused in [true, false]) {
      for (final visible in [true, false]) {
        final vod = VodRemoteNavigator.routeVodKey(
          LogicalKeyboardKey.goBack,
          isTvMode: true,
          focusedOnOsdChild: focused,
          osdVisible: visible,
          isRepeat: false,
        );
        expect(
          vod,
          focused && visible ? VodRemoteAction.hideOsd : VodRemoteAction.back,
        );
      }
    }
  });

  testWidgets('TV 点播 goBack 先收起播控栏并归还焦点，再退出', (tester) async {
    CupoDeviceProfile.debugOverrideIsTv = true;
    await _open(tester, size: const Size(960, 540));
    await _focusOsd(tester);
    await _goBack(tester);
    expect(_player, findsOneWidget);
    expect(_back.hitTestable(), findsNothing);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'PlayerRoot');
    await _goBack(tester);
    expect(_player, findsNothing);
    expect(find.text('上级页面'), findsOneWidget);
  });

  test('仅手机管理方向，排除 TV、宽屏盒子、平板和桌面', () {
    bool manages(
      Size size, {
      bool tv = false,
      bool ios = false,
      bool android = false,
    }) => CupoDeviceProfile.shouldManagePhoneOrientationForPlatform(
      isTv: tv,
      isIos: ios,
      isAndroid: android,
      viewportSize: size,
    );
    expect(manages(_portrait, android: true), isTrue);
    expect(manages(_portrait, ios: true), isTrue);
    expect(manages(const Size(800, 480), android: true, tv: true), isFalse);
    expect(manages(const Size(839, 480), android: true), isTrue);
    for (final size in [
      const Size(840, 480),
      const Size(960, 540),
      const Size(1280, 720),
      const Size(600, 960),
      const Size(800, 1280),
    ]) {
      expect(manages(size, android: true), isFalse, reason: size.toString());
    }
    expect(manages(const Size(768, 1024), ios: true), isFalse);
    expect(manages(_portrait), isFalse);
  });

  const landscape = [
    'DeviceOrientation.landscapeLeft',
    'DeviceOrientation.landscapeRight',
  ];
  const portraitUp = ['DeviceOrientation.portraitUp'];
  const immersive = 'SystemUiMode.immersiveSticky';
  const edge = 'SystemUiMode.edgeToEdge';

  testWidgets('竖屏进入、手动切换、退出先恢复竖屏再释放方向', (tester) async {
    CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
    final calls = _recordChrome(tester);
    await _open(tester);
    expect(calls, [immersive, landscape]);
    expect(find.byTooltip('切换竖屏'), findsOneWidget);
    await tester.tap(_rotate);
    await tester.pump();
    expect(find.text('已切换竖屏'), findsOneWidget);
    expect(find.byTooltip('切换横屏'), findsOneWidget);
    await tester.tap(_rotate);
    await tester.pump();
    expect(find.text('已切换横屏'), findsOneWidget);
    expect(calls, [immersive, landscape, portraitUp, landscape]);
    calls.clear();
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(_player, findsNothing);
    expect(calls, [edge, portraitUp]);
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, [edge, portraitUp, []]);
  });

  testWidgets('快速重进时旧播放器的延迟释放不会覆盖新方向', (tester) async {
    CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
    final calls = _recordChrome(tester);
    await _open(tester);
    final source = tester.widget<PlayerPage>(_player).sourceManager;
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(calls, [immersive, landscape, edge, portraitUp]);
    calls.clear();
    await _pushPlayer(tester, source);
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, [immersive, landscape]);
    await tester.tap(_back);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, [immersive, landscape, edge, portraitUp, []]);
  });

  testWidgets('窄竖屏显示缓冲速率时仍能点击返回和转屏', (tester) async {
    CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
    await _open(tester, size: const Size(320, 640));
    PlayerPage.debugProxyBuffering(tester.state(_player), 12500000);
    await tester.pump();
    expect(_back.hitTestable(), findsOneWidget);
    expect(_rotate.hitTestable(), findsOneWidget);
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(_player, findsNothing);
    await tester.pump(const Duration(milliseconds: 400));
  });

  for (final toggle in [false, true]) {
    testWidgets('横屏进入不强锁，${toggle ? "手动切换后退出立即释放" : "未切换则不改方向"}', (
      tester,
    ) async {
      CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
      final calls = _recordChrome(tester);
      await _open(tester, size: const Size(812, 375));
      expect(calls, [immersive]);
      if (toggle) {
        await tester.tap(_rotate);
        await tester.pump();
        expect(calls, [immersive, portraitUp]);
      }
      await tester.tap(_back);
      await tester.pumpAndSettle();
      expect(calls, [immersive, if (toggle) portraitUp, edge, if (toggle) []]);
    });
  }

  for (final tv in [true, false]) {
    testWidgets('${tv ? "TV" : "非标宽屏盒子"}不改方向和系统 UI，不显示转屏键', (tester) async {
      CupoDeviceProfile.debugOverrideIsTv = tv;
      if (!tv) CupoDeviceProfile.debugOverrideManagePhoneOrientation = false;
      final calls = _recordChrome(tester);
      await _open(tester, size: const Size(960, 540));
      expect(_rotate, findsNothing);
      await tester.tap(_back);
      await tester.pumpAndSettle();
      expect(_player, findsNothing);
      expect(calls, isEmpty);
    });
  }
}
