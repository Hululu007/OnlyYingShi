import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:only_yingshi/core/models/playback_models.dart';
import 'package:only_yingshi/core/models/vod_item.dart';
import 'package:only_yingshi/core/player/mpv_error_classifier.dart';
import 'package:only_yingshi/core/player/player_device_controls.dart';
import 'package:only_yingshi/core/player/player_settings.dart';
import 'package:only_yingshi/core/sources/source_manager.dart';
import 'package:only_yingshi/core/storage/storage_service.dart';
import 'package:only_yingshi/core/utils/device_profile.dart';
import 'package:only_yingshi/ui/pages/player_page.dart';
import 'package:only_yingshi/ui/theme/cupo_theme.dart';
import 'package:only_yingshi/ui/widgets/media_badge_chip.dart';
import 'package:only_yingshi/ui/widgets/player_touch_gesture_layer.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _vod = VodItem(
  id: 'sample',
  title: '设置接线测试片',
  siteKey: 'local',
  siteName: 'local',
  playSources: [
    PlaySource(
      name: 'A',
      episodes: [
        PlayEpisode(name: '第一集', url: 'one'),
        PlayEpisode(name: '第二集', url: 'two'),
      ],
    ),
  ],
);

class _OfflineSource extends SourceManager {
  _OfflineSource({required super.storage});
  final calls = <String>[];

  @override
  Future<PlayableStream> resolveEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) async {
    calls.add(episode.url);
    return PlayableStream(url: 'file:///${episode.url}.mp4');
  }
}

Future<StorageService> _storage({
  Map<String, Object> values = const {},
  Directory? supportDirectory,
}) async {
  SharedPreferences.setMockInitialValues(values);
  return StorageService(
    preferences: await SharedPreferences.getInstance(),
    supportDirectory: supportDirectory ?? Directory.systemTemp,
  );
}

Map<String, Object> _setting(String key, Object value) => {
  'cupox.setting.$key': value,
};

Future<_OfflineSource> _showPlayer(
  WidgetTester tester,
  StorageService storage, {
  int initialPositionMs = 0,
}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final source = _OfflineSource(storage: storage);
  addTearDown(source.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: CupoTheme.build(),
      home: PlayerPage.vod(
        sourceManager: source,
        vod: _vod,
        initialPositionMs: initialPositionMs,
        testDisableNativePlayer: true,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  return source;
}

void main() {
  group('PlayerSettings pure mapping', () {
    test('aspect fill, subtitle size/opacity/style and bottom position', () {
      expect(PlayerSettings.aspectFillToSpecId('fill'), 'cover');
      expect(PlayerSettings.aspectFillToSpecId('stretch'), 'fill');
      expect(PlayerSettings.aspectFillToSpecId('original'), 'fit');
      expect(PlayerSettings.specIdToAspectFill('cover'), 'fill');
      expect(PlayerSettings.subtitleSizeScale('xlarge'), 1.4);
      expect(PlayerSettings.subtitleScaleToSizeKey(0.85), 'small');
      expect(PlayerSettings.subtitleOpacity('70'), 0.7);
      expect(PlayerSettings.subtitleOpacity('bogus'), 1.0);
      expect(
        PlayerSettings.mpvSubtitleColor('yellow', opacity: 0.7),
        '#B3FFE14D',
      );
      expect(PlayerSettings.subtitleBorderSize('none'), 0);
      expect(PlayerSettings.subtitleBorderSize('thick'), 4);
      expect(PlayerSettings.subtitleShadows('none'), isEmpty);
      expect(PlayerSettings.mpvSubtitleBackColor('solid'), '#E6000000');
      expect(PlayerSettings.subtitleBackgroundColor('none'), isNull);
      expect(PlayerSettings.subtitleBottomMargin('high'), 72);
      expect(PlayerSettings.subtitleMarginToBottomKey(24), 'low');
    });

    test('seek seconds, long-press speed and trigger percent validate', () {
      expect(PlayerSettings.seekSeconds('15'), 15);
      expect(PlayerSettings.seekSeconds('99'), 10);
      expect(PlayerSettings.longPressSpeed('3'), 3.0);
      expect(PlayerSettings.longPressSpeed('9'), 2.0);
      expect(PlayerSettings.formatSpeed(3), '3.0x');
      expect(PlayerSettings.formatSpeed(1.5), '1.5x');
      expect(PlayerSettings.preloadTriggerPercent('90'), 90);
      expect(PlayerSettings.preloadTriggerPercent('50'), 80);
      expect(PlayerSettings.bufferLimitSecs('auto'), isNull);
      expect(PlayerSettings.bufferLimitSecs('300'), 300);
      expect(PlayerSettings.backBufferSecs('60'), 60);
    });

    test('effective buffers scale from profile and cap at 2x', () {
      const mb = 1024 * 1024;
      const profile = (
        cacheSecs: 60,
        demuxerMaxBytes: 128 * mb,
        demuxerBackBytes: 32 * mb,
        playerBufferBytes: 64 * mb,
      );
      final auto = PlayerSettings.effectiveBuffers(profile: profile);
      expect(auto.cacheSecs, 60);
      expect(auto.demuxerMaxBytes, 128 * mb);
      final big = PlayerSettings.effectiveBuffers(
        profile: profile,
        bufferLimitSecs: 300,
        backBufferSecs: 120,
      );
      expect(big.cacheSecs, 300);
      expect(big.demuxerMaxBytes, 256 * mb); // capped, not 640MB
      expect(big.demuxerBackBytes, 64 * mb);
      final small = PlayerSettings.effectiveBuffers(
        profile: profile,
        bufferLimitSecs: 30,
        backBufferSecs: 10,
      );
      expect(small.cacheSecs, 30);
      expect(small.demuxerMaxBytes, 64 * mb);
      expect(small.demuxerBackBytes, 10 * mb);
    });

    test('network classification gates wifi-only preload', () {
      expect(
        PlayerSettings.classifyNetwork(['wlan0', 'rmnet0']),
        PlayerNetworkKind.wifiOrWired,
      );
      expect(
        PlayerSettings.classifyNetwork(['rmnet_data0']),
        PlayerNetworkKind.cellular,
      );
      expect(PlayerSettings.classifyNetwork(['lo']), PlayerNetworkKind.unknown);
      expect(
        PlayerSettings.preloadAllowedOnNetwork(
          wifiOnly: true,
          kind: PlayerNetworkKind.cellular,
        ),
        isFalse,
      );
      expect(
        PlayerSettings.preloadAllowedOnNetwork(
          wifiOnly: true,
          kind: PlayerNetworkKind.unknown,
        ),
        isTrue,
      );
      expect(
        PlayerSettings.preloadAllowedOnNetwork(
          wifiOnly: false,
          kind: PlayerNetworkKind.cellular,
        ),
        isTrue,
      );
    });

    test('hwdec modes and language lists map to mpv values', () {
      String hw(
        String mode, {
        bool decode = true,
        bool android = false,
        bool apple = false,
        bool windows = false,
      }) => PlayerSettings.hwdecValue(
        mode,
        hardwareDecode: decode,
        isAndroid: android,
        isApple: apple,
        isWindows: windows,
      );
      expect(hw('auto', android: true), 'mediacodec,mediacodec-copy');
      expect(hw('auto', decode: false), 'no');
      expect(hw('software'), 'no');
      expect(hw('copy', android: true), 'mediacodec-copy');
      expect(hw('direct', apple: true), 'videotoolbox');
      expect(hw('direct', windows: true), 'd3d11va');
      expect(PlayerSettings.mpvLanguageList('ja'), 'ja,jpn');
      expect(PlayerSettings.mpvLanguageList('off'), isNull);
      expect(PlayerSettings.networkTimeoutSecs('60'), 60);
      expect(PlayerSettings.framedrop('bogus'), 'vo');
      expect(PlayerSettings.volumeMax('150'), 150);
    });
  });

  group('mpv property wiring', () {
    Map<String, String> props({
      bool cache = true,
      String? diskDir,
      int timeout = 20,
      String? framedrop,
      int volumeMax = 130,
      String? hwdec,
      String? alang,
      String? slang,
      String? subColor,
      double? border,
      String? back,
    }) => MpvNativeConfig.buildProperties(
      cacheSecs: 120,
      demuxerMaxBytes: 100,
      demuxerBackBytes: 50,
      streamBufferBytes: 10,
      hardwareDecode: true,
      aspectOverride: '-1',
      keepAspect: 'yes',
      panscan: '0',
      cacheEnabled: cache,
      diskCacheDir: diskDir,
      networkTimeoutSecs: timeout,
      framedrop: framedrop,
      volumeMax: volumeMax,
      hwdecOverride: hwdec,
      audioLanguageList: alang,
      subtitleLanguageList: slang,
      subtitleColor: subColor,
      subtitleBorderSize: border,
      subtitleBackColor: back,
    );

    test('kernel advanced + subtitle style really reach properties', () {
      final p = props(
        cache: false,
        diskDir: '/tmp/mpv-cache',
        timeout: 60,
        framedrop: 'decoder',
        volumeMax: 150,
        hwdec: 'mediacodec-copy',
        alang: 'ja,jpn',
        slang: 'en,eng',
        subColor: '#B3FFE14D',
        border: 4,
        back: '#E6000000',
      );
      expect(p['cache'], 'no');
      expect(p['cache-on-disk'], 'yes');
      expect(p['cache-dir'], '/tmp/mpv-cache');
      expect(p['cache-secs'], '120');
      expect(p['network-timeout'], '60');
      expect(p['framedrop'], 'decoder');
      expect(p['volume-max'], '150');
      expect(p['hwdec'], 'mediacodec-copy');
      expect(p['alang'], 'ja,jpn');
      expect(p['slang'], 'en,eng');
      expect(p['sub-color'], '#B3FFE14D');
      expect(p['sub-border-size'], '4.0');
      expect(p['sub-back-color'], '#E6000000');
    });

    test('defaults keep the legacy property set (no extra keys)', () {
      final p = props();
      expect(p.containsKey('alang'), isFalse);
      expect(p.containsKey('cache-dir'), isFalse);
      expect(p.containsKey('sub-color'), isFalse);
      expect(p['cache'], 'yes');
      expect(p['volume-max'], '130');
    });

    test('preload trigger percent and seek base seconds', () {
      bool start(int pos, {int? trigger}) =>
          NextEpisodePrefetchState.shouldStartPrefetch(
            positionMs: pos,
            durationMs: 1000000,
            hasNextEpisode: true,
            alreadyStartedForCurrent: false,
            triggerPercent: trigger,
          );
      expect(start(699999, trigger: 70), isFalse);
      expect(start(700000, trigger: 70), isTrue);
      expect(start(800000, trigger: 90), isFalse);
      expect(start(975000, trigger: 90), isTrue); // final 30s fallback
      final stepper = SeekRepeatAccelerator();
      expect(stepper.nextStepSeconds(isRepeat: false, baseSeconds: 15), 15);
      expect(
        List.generate(
          10,
          (_) => stepper.nextStepSeconds(isRepeat: true, baseSeconds: 15),
        ).last,
        30,
      );
      final small = SeekRepeatAccelerator();
      expect(small.nextStepSeconds(isRepeat: false, baseSeconds: 5), 5);
    });
  });

  group('storage typed getters + cache management', () {
    test(
      'defaults preserve current behavior, explicit values read back',
      () async {
        final storage = await _storage();
        expect(storage.playerSeekSeconds, 10);
        expect(storage.playerLongPressSpeed, 2.0);
        expect(storage.playerPreferLandscape, isTrue);
        expect(storage.playerBackgroundPause, isTrue);
        expect(storage.playerResumePrompt, isFalse);
        expect(storage.playerRememberProgress, isTrue);
        expect(storage.playerAutoNextEpisode, isTrue);
        expect(storage.playerPreloadNext, isTrue);
        expect(storage.playerBufferLimitSecs, isNull);
        expect(storage.playerAspectSpecIdOverride, isNull);
        expect(storage.playerSubtitleScaleOverride, isNull);

        await storage.setStringSetting(PlayerSettingKeys.seekSeconds, '30');
        await storage.setStringSetting(PlayerSettingKeys.aspectFill, 'fill');
        await storage.setStringSetting(PlayerSettingKeys.subtitleSize, 'large');
        await storage.setBoolSetting(PlayerSettingKeys.rememberProgress, false);
        expect(storage.playerSeekSeconds, 30);
        expect(storage.playerAspectSpecIdOverride, 'cover');
        expect(storage.playerSubtitleScaleOverride, 1.2);
        expect(storage.playerRememberProgress, isFalse);
      },
    );

    test('clearPlaybackCache deletes real cache files only', () async {
      final support = await Directory.systemTemp.createTemp('only_support_');
      final temp = await Directory.systemTemp.createTemp('only_temp_');
      addTearDown(() => support.delete(recursive: true));
      addTearDown(() => temp.delete(recursive: true));
      Future<void> write(String path, int bytes) async {
        final file = File(path);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(List.filled(bytes, 1));
      }

      await write('${support.path}/media_meta_cache.json', 100);
      await write('${support.path}/home_snapshot.json', 50);
      await write('${support.path}/mpv-cache/chunk.bin', 200);
      await write('${temp.path}/libCachedImageData/poster.jpg', 300);
      await write('${support.path}/keep_me.txt', 10);

      final storage = await _storage(supportDirectory: support);
      expect(await storage.playbackCacheUsageBytes(tempDirectory: temp), 650);
      final freed = await storage.clearPlaybackCache(tempDirectory: temp);
      expect(freed, 650);
      expect(await storage.playbackCacheUsageBytes(tempDirectory: temp), 0);
      expect(File('${support.path}/keep_me.txt').existsSync(), isTrue);
    });
  });

  group('player consumption (widget)', () {
    testWidgets('resume prompt asks and continues from last position', (
      tester,
    ) async {
      final storage = await _storage(
        values: _setting(PlayerSettingKeys.resumePrompt, true),
      );
      await _showPlayer(tester, storage, initialPositionMs: 60000);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(state, duration: const Duration(minutes: 10));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('续播提示'), findsOneWidget);
      expect(find.textContaining('上次看到 01:00'), findsOneWidget);
      await tester.tap(find.text('从上次位置继续'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('续播提示'), findsNothing);
      expect(find.text('已续播至 01:00'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('resume prompt restart choice plays from the beginning', (
      tester,
    ) async {
      final storage = await _storage(
        values: _setting(PlayerSettingKeys.resumePrompt, true),
      );
      await _showPlayer(tester, storage, initialPositionMs: 60000);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(state, duration: const Duration(minutes: 10));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('从头播放'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('从头播放'), findsOneWidget); // HUD hint
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('background pause pauses and does not auto-resume', (
      tester,
    ) async {
      final storage = await _storage();
      await _showPlayer(tester, storage);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(state, playing: true);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.text('切后台已暂停，点播放继续'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('background pause off leaves playback alone', (tester) async {
      final storage = await _storage(
        values: _setting(PlayerSettingKeys.backgroundPause, false),
      );
      await _showPlayer(tester, storage);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(state, playing: true);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.text('切后台已暂停，点播放继续'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('auto-next off: completion shows no countdown', (tester) async {
      final storage = await _storage(
        values: _setting(PlayerSettingKeys.autoNextEpisode, false),
      );
      await _showPlayer(tester, storage);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 5),
        position: const Duration(minutes: 5),
        completed: true,
      );
      await tester.pump();
      expect(find.textContaining('后播放下一集'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('remember-progress off: no resume, no history written', (
      tester,
    ) async {
      final storage = await _storage(
        values: _setting(PlayerSettingKeys.rememberProgress, false),
      );
      await _showPlayer(tester, storage, initialPositionMs: 60000);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 10),
        position: const Duration(minutes: 2),
        playing: true,
      );
      await tester.pump();
      expect(find.textContaining('已续播'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(storage.getWatchHistory(), isEmpty);
    });

    testWidgets('show-info/badges/title off hide top-bar chrome', (
      tester,
    ) async {
      final storage = await _storage(
        values: {
          ..._setting(PlayerSettingKeys.showInfo, false),
          ..._setting(PlayerSettingKeys.showMediaBadges, false),
          ..._setting(PlayerSettingKeys.showTitleLogo, false),
        },
      );
      await _showPlayer(tester, storage);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 10),
        buffered: const Duration(minutes: 5),
        position: const Duration(minutes: 1),
      );
      PlayerPage.debugProxyBuffering(state, 2 * 1024 * 1024);
      await tester.pump();
      expect(find.text('设置接线测试片'), findsNothing);
      expect(find.textContaining('MB/s'), findsNothing);
      expect(find.textContaining('已缓冲'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('seek seconds setting drives direction-key seek HUD', (
      tester,
    ) async {
      final storage = await _storage(
        values: _setting(PlayerSettingKeys.seekSeconds, '15'),
      );
      await _showPlayer(tester, storage);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 10),
        position: const Duration(minutes: 1),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(find.text('+15s'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('preload off never resolves the next episode early', (
      tester,
    ) async {
      final storage = await _storage(
        values: _setting(PlayerSettingKeys.preloadNext, false),
      );
      final source = await _showPlayer(tester, storage);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 10),
        position: const Duration(minutes: 9),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(source.calls, ['one']);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('preload on resolves next episode at trigger percent', (
      tester,
    ) async {
      final storage = await _storage(
        values: {
          ..._setting(PlayerSettingKeys.preloadNext, true),
          ..._setting(PlayerSettingKeys.preloadTrigger, '70'),
          ..._setting(PlayerSettingKeys.preloadWifiOnly, false),
        },
      );
      final source = await _showPlayer(tester, storage);
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      // 65% < 70% trigger: no preload yet.
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 10),
        position: const Duration(seconds: 390),
      );
      await tester.pump();
      expect(source.calls, ['one']);
      // 75% >= 70%: preload resolves episode two.
      PlayerPage.debugPlayback(state, position: const Duration(seconds: 450));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(source.calls, ['one', 'two']);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('gesture layer consumption', () {
    Future<void> showLayer(
      WidgetTester tester, {
      required bool systemVolume,
      required List<double> appVolumes,
      required List<String> channelCalls,
      double longPressSpeed = 2.0,
    }) async {
      CupoDeviceProfile.debugOverrideIsMobileTouch = true;
      addTearDown(() => CupoDeviceProfile.debugOverrideIsMobileTouch = null);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(PlayerDeviceControls.defaultChannel, (
        call,
      ) async {
        channelCalls.add(call.method);
        return call.method.startsWith('get') ? 0.5 : null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          PlayerDeviceControls.defaultChannel,
          null,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlayerTouchGestureLayer(
              onTap: () {},
              onDoubleTapDown: (_) {},
              allowLongPressSpeed: true,
              longPressSpeed: longPressSpeed,
              useSystemVolume: systemVolume,
              readAppVolume: () => 0.5,
              onAppVolumeChanged: appVolumes.add,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('long-press capsule shows the configured speed', (
      tester,
    ) async {
      await showLayer(
        tester,
        systemVolume: true,
        appVolumes: [],
        channelCalls: [],
        longPressSpeed: 3.0,
      );
      final gesture = await tester.startGesture(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('3.0x 倍速播放中'), findsOneWidget);
      await gesture.up();
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('system-volume off drives app volume, not the OS channel', (
      tester,
    ) async {
      final appVolumes = <double>[];
      final channelCalls = <String>[];
      await showLayer(
        tester,
        systemVolume: false,
        appVolumes: appVolumes,
        channelCalls: channelCalls,
      );
      // Right-half vertical swipe up.
      await tester.dragFrom(const Offset(600, 400), const Offset(0, -200));
      await tester.pump();
      expect(appVolumes, isNotEmpty);
      expect(appVolumes.last, greaterThan(0.5));
      expect(channelCalls, isNot(contains('setVolume')));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('system-volume on drives the OS channel', (tester) async {
      final appVolumes = <double>[];
      final channelCalls = <String>[];
      await showLayer(
        tester,
        systemVolume: true,
        appVolumes: appVolumes,
        channelCalls: channelCalls,
      );
      await tester.dragFrom(const Offset(600, 400), const Offset(0, -200));
      await tester.pump();
      expect(channelCalls, contains('setVolume'));
      expect(appVolumes, isEmpty);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('media badges (v1.2.0)', () {
    test('cropped frames still class by long side', () {
      expect(
        PlayerPage.mediaBadgesFor(width: 1920, height: 800),
        contains('1080P'),
      );
      expect(
        PlayerPage.mediaBadgesFor(width: 1280, height: 536),
        contains('720P'),
      );
      expect(
        PlayerPage.mediaBadgesFor(width: 3840, height: 1600),
        contains('4K'),
      );
    });

    test('HDR/Dolby/fps/bitrate/audio from real facts only', () {
      final badges = PlayerPage.mediaBadgesFor(
        width: 3840,
        height: 2160,
        gamma: 'pq',
        fps: 23.976,
        bitrateBps: 25000000,
        audioCodec: 'eac3',
        audioChannels: 6,
      );
      expect(badges, containsAll(['4K', 'HDR', '24fps', '25.0Mbps', '杜比5.1']));
      expect(PlayerPage.mediaBadgesFor(width: 0, height: 0), isEmpty);
    });

    test('full badge row: codec/container/bitrate/fps/dolby (v1.2.4)', () {
      final badges = PlayerPage.mediaBadgesFor(
        width: 1920,
        height: 1080,
        qualityLabel: 'WEB-DL',
        fps: 25,
        bitrateBps: 8000000,
        audioCodec: 'eac3',
        audioChannels: 6,
        videoCodec: 'hevc',
        container: 'matroska,webm',
      );
      expect(
        badges,
        containsAll([
          '1080P',
          'H265',
          'WEB-DL',
          'MKV',
          '25fps',
          '8.0Mbps',
          '杜比5.1',
        ]),
      );
    });

    test('badge chip icon style per kind (v1.2.1)', () {
      expect(MediaBadgeChip.styleFor('4K').$1, Icons.monitor_rounded);
      expect(MediaBadgeChip.styleFor('1080P').$1, Icons.monitor_rounded);
      expect(MediaBadgeChip.styleFor('HDR').$1, Icons.wb_sunny_rounded);
      expect(MediaBadgeChip.styleFor('杜比视界').$1, Icons.brightness_7_rounded);
      expect(MediaBadgeChip.styleFor('25fps').$1, Icons.speed_rounded);
      expect(
        MediaBadgeChip.styleFor('25.0Mbps').$1,
        Icons.network_check_rounded,
      );
      expect(MediaBadgeChip.styleFor('全景声').$1, Icons.surround_sound_rounded);
      expect(MediaBadgeChip.styleFor('DTS').$1, Icons.speaker_rounded);
      // Distinct accents per family.
      expect(
        MediaBadgeChip.styleFor('4K').$2,
        isNot(MediaBadgeChip.styleFor('HDR').$2),
      );
    });
  });
}
