import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';

import 'core/cloud/local_stream_proxy.dart';
import 'core/cloud/pan_resolver.dart';
import 'core/metadata/media_meta_service.dart';
import 'core/player/player_shutdown_registry.dart';
import 'core/sources/catvod_js_engine.dart';
import 'core/sources/source_manager.dart';
import 'core/sources/subscription_loader.dart';
import 'host/bundle_host_graft.dart';
import 'core/storage/storage_service.dart';
import 'core/utils/crash_blackbox.dart';
import 'core/utils/device_profile.dart';
import 'core/utils/http_client.dart';
import 'ui/shell/cupo_shell.dart';
import 'ui/theme/cupo_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // v1.2.7: a build exception must never leave the whole window on
  // Flutter's release-mode grey ErrorWidget with no way back
  // (Mac danmaku search). Show a dark, readable fallback instead.
  ErrorWidget.builder = (details) => Material(
    color: CupoColors.canvas,
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.error_outline_rounded,
              color: CupoColors.red,
              size: 40,
            ),
            const SizedBox(height: 12),
            const Text(
              '界面加载异常',
              style: TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 17,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              '已记录错误，请返回上一页或重启软件重试',
              style: TextStyle(color: CupoColors.textSecondary, fontSize: 13),
            ),
          ],
        ),
      ),
    ),
  );
  MediaKit.ensureInitialized();
  await CupoDeviceProfile.init();
  final constrained = CupoDeviceProfile.isConstrainedTvOrLowMem;
  await CrashBlackBox.instance.init();
  CrashBlackBox.instance.installFlutterHooks();
  CrashBlackBox.instance.recordBreadcrumb(
    'BOOT',
    'ready constrained=$constrained',
  );
  if (constrained) {
    final limits = CupoDeviceProfile.recommendedImageCacheLimits(
      isConstrained: constrained,
    );
    PaintingBinding.instance.imageCache
      ..maximumSize = limits.maxCount
      ..maximumSizeBytes = limits.maxBytes;
  }

  // Configure obsidian system chrome on mobile & desktop window on macOS/Windows.
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      systemNavigationBarColor: CupoColors.canvas,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );

  final storage = StorageService();
  await storage.init();
  HttpClient.ignoreSslErrors = storage.boolSetting('player.ignore_ssl');

  final httpClient = HttpClient();
  final mediaMetaService = MediaMetaService(
    storage: storage,
    httpClient: httpClient,
  );
  final proxyProfile = CupoDeviceProfile.recommendedProxyMemoryProfile(
    isDesktop:
        !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux),
    isAndroid: !kIsWeb && Platform.isAndroid,
    isAndroidTv: CupoDeviceProfile.isAndroidTvNative,
    isLowRamDevice: CupoDeviceProfile.isLowRamDevice,
    totalRamMb: CupoDeviceProfile.totalRamMb,
  );
  final streamProxy = LocalStreamProxy(
    dohResolver: httpClient.dohResolver,
    maxMemoryBytes: proxyProfile.maxMemoryBytes,
    chunkSize: null,
    hotCacheMaxBytes: proxyProfile.hotCacheMaxBytes,
    hlsCacheMaxBytes: proxyProfile.hlsCacheMaxBytes,
    maxConcurrency: null,
    maxBufferedChunks: null,
    multiMirrorConcurrency: proxyProfile.multiMirrorConcurrency,
    nonVipConcurrency: proxyProfile.nonVipConcurrency,
    quarkNonVipConcurrency: proxyProfile.quarkNonVipConcurrency,
    quarkNonVipPeakConcurrency: proxyProfile.quarkNonVipPeakConcurrency,
  );
  final panResolver = PanResolver(
    storage: storage,
    httpClient: httpClient,
    streamProxy: streamProxy,
  );

  // Stage-2 graft composition root: ONE configured CatPawBundleHost
  // (desktop bundled/system Node, Android :node launcher, persistent
  // cache/work dirs, action server, credential vault) shared by the
  // subscription loader and the JS engine, so an imported bundle is
  // the same warm instance browsing immediately reuses.
  final graft = await BundleHostGraft.create(
    httpClient: httpClient,
    storage: storage,
  );
  final sourceManager = SourceManager(
    storage: storage,
    httpClient: httpClient,
    panResolver: panResolver,
    mediaMetaService: mediaMetaService,
    catvodJsEngine: CatVodJsEngine(
      httpClient: httpClient,
      catPawHost: graft.host,
    ),
    subscriptionLoader: SubscriptionLoader(
      httpClient: httpClient,
      catPawHost: graft.host,
      urlCredentialResolver: graft.vault.resolve,
    ),
    credentialVault: graft.vault,
    singleBundleOnly: graft.singleBundleOnly,
  );

  await sourceManager.init();

  unawaited(sourceManager.loadHome());
  unawaited(sourceManager.updateService.cleanupStaleApks());
  unawaited(sourceManager.updateService.checkForUpdate(silent: true));
  // Cat-source auto-update: md5 compare against the author manifest
  // on startup and every 6h while running; changed => refresh sync.
  // v1.4.1: an applied update restarts the bundle (new loopback
  // port) and replaces sites; home data loaded before it carries
  // dead-port poster URLs / stale items, so reload home after.
  Future<void> checkUpdateAndReloadHome() async {
    if (await sourceManager.checkCatSourceUpdate()) {
      await sourceManager.loadHome(forceRefresh: true);
    }
  }

  unawaited(checkUpdateAndReloadHome());
  Timer.periodic(
    const Duration(hours: 6),
    (_) => unawaited(checkUpdateAndReloadHome()),
  );

  runApp(CupoXApp(sourceManager: sourceManager, graft: graft));
  if (storage.lanHistorySyncEnabled) {
    unawaited(sourceManager.lanHistorySync.start());
  }

  if (!kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _configureDesktopWindow(retryOnNull: true);
    });
  }
}

void _configureDesktopWindow({bool retryOnNull = false}) {
  try {
    final win = WindowManager.instance.getCurrent();
    if (win == null) {
      if (retryOnNull) {
        Future<void>.delayed(
          const Duration(milliseconds: 150),
          () => _configureDesktopWindow(retryOnNull: false),
        );
      }
      return;
    }
    win.title = 'Only影视';
    // v1.4.5: native Mac title bar restored (traffic lights visible,
    // nothing else in the bar). Do NOT hide the title bar style or
    // extend content into it — that buried the traffic lights.
    win.minimumSize = const Size(960, 620).toNative();
    win.setSize(const Size(1280, 780).toNative(), false);
    win.setTitleBarColors(
      // Title bar is a near-black (#07080A), only a whisper above while the
      // interface canvas stays pure black, so the seam is visible
      // even though both read as black.
      (Platform.isMacOS ? const Color(0xFF07080A) : Colors.black).toNative(),
      Colors.white.toNative(),
    );
    win.center();
    _installDesktopExitHook(win);
  } catch (_) {
    // Gracefully skip if window handle is not yet attached.
  }
}

class CupoXApp extends StatelessWidget {
  const CupoXApp({super.key, required this.sourceManager, this.graft});

  final SourceManager sourceManager;
  final BundleHostGraft? graft;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Only影视',
      debugShowCheckedModeBanner: false,
      theme: CupoTheme.build(),
      // v1.3.5: desktop PageView/ListView must respond to press-and-drag
      // with mouse/trackpad (Flutter default excludes mouse, so Mac home
      // category swipe did nothing).
      scrollBehavior: const _DragScrollBehavior(),
      home: CupoShell(sourceManager: sourceManager, graft: graft),
    );
  }
}

class _DragScrollBehavior extends MaterialScrollBehavior {
  const _DragScrollBehavior();
  @override
  Set<PointerDeviceKind> get dragDevices => const {
    PointerDeviceKind.touch,
    PointerDeviceKind.mouse,
    PointerDeviceKind.trackpad,
    PointerDeviceKind.stylus,
  };
}

bool _exitHookInstalled = false;
bool _exitCleanupDone = false;

/// Window close must wait for live players to stop+dispose before
/// the engine dies; otherwise the mpv core thread delivers property
/// changes into freed callbacks (Mac v1.2.4 terminate SIGSEGV).
/// Cmd+Q/terminate is covered by didRequestAppExit in the player
/// page; this covers the red close button / window close.
void _installDesktopExitHook(Window win) {
  if (_exitHookInstalled) return;
  _exitHookInstalled = true;
  try {
    win.addListener((event) async {
      if (event is! WindowCloseRequestedEvent || _exitCleanupDone) return;
      if (!PlayerShutdownRegistry.instance.hasLivePlayers) return;
      final decision = event.request.defer();
      if (decision == null) {
        event.request.cancel();
      }
      await PlayerShutdownRegistry.instance.shutdownAll();
      _exitCleanupDone = true;
      if (decision != null) {
        decision.accept();
      } else {
        try {
          win.close();
        } catch (_) {}
      }
    });
  } catch (_) {
    // Headless/test environment: no native window events.
  }
}
