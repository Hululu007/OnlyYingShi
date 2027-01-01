import 'dart:async';
import 'dart:io' show File, FileSystemException, NetworkInterface, Platform;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart'
    show debugPrint, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:video_player/video_player.dart' as exo;
import 'package:window_manager/window_manager.dart';

import '../../core/cast/dlna_cast_service.dart';
import '../../core/cloud/local_stream_proxy.dart';
import '../../core/cloud/pan_resolver.dart';
import '../../core/models/playback_models.dart' hide SubtitleTrack;
import '../../core/models/playback_models.dart'
    as playback_models
    show SubtitleTrack;
import '../../core/models/vod_item.dart';
import '../../core/player/ae_kernel.dart';
import '../../core/player/danmaku.dart';
import '../../core/player/dovi_p5_shader.dart';
import '../../core/player/mpv_error_classifier.dart';
import '../../core/player/player_device_controls.dart';
import '../../core/player/player_settings.dart';
import '../../core/player/player_shutdown_registry.dart';
import '../../core/player/subtitle_support.dart';
import '../../core/player/player_aspect_mode.dart';
import '../../core/player/stream_throttle_guard.dart';
import '../../core/player/vod_remote_navigator.dart';
import '../../core/sources/source_manager.dart';
import '../../core/storage/storage_service.dart';
import '../../core/utils/crash_blackbox.dart';
import '../../host/pan_providers.dart' as host_pan;
import '../../host/playback_registry.dart';
import '../../core/utils/device_profile.dart';
import '../../core/utils/doh_resolver.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/danmaku_overlay.dart';
import '../widgets/dlna_cast_widgets.dart';
import '../widgets/episode_picker_widgets.dart';
import '../widgets/media_badge_chip.dart';
import '../widgets/player_touch_gesture_layer.dart';
import '../widgets/tv_focusable.dart';
import '../widgets/cupo_dialogs.dart';

/// Native `media_kit` (`libmpv`) 4K hardware-accelerated cinema player for
/// CatVod VOD playback (Quark/UC 4K direct resolution, history resume,
/// episode drawer, audio/subtitle tracks).
class PlayerPage extends StatefulWidget {
  const PlayerPage.vod({
    super.key,
    required this.sourceManager,
    required this.vod,
    this.initialRouteIndex = 0,
    this.initialEpisodeIndex = 0,
    this.initialPositionMs = 0,
    this.onOpenCloudSettings,
    this.onOpenBundleConfigCenter,
    @visibleForTesting this.testDisableNativePlayer = false,
    @visibleForTesting this.testDisableAutoRouteFailover = false,
  });

  final SourceManager sourceManager;
  final VodItem vod;
  final int initialRouteIndex;
  final int initialEpisodeIndex;
  final int initialPositionMs;
  final VoidCallback? onOpenCloudSettings;

  /// Opens the bundle config center when play fails because a pan
  /// cookie was never configured inside the bundle.
  final VoidCallback? onOpenBundleConfigCenter;
  final bool testDisableNativePlayer;
  final bool testDisableAutoRouteFailover;

  static int _orientationEpoch = 0;
  static Timer? _orientationReleaseTimer;

  @visibleForTesting
  static void resetOrientationStateForTesting() {
    _orientationReleaseTimer?.cancel();
    _orientationReleaseTimer = null;
    _orientationEpoch++;
  }

  @visibleForTesting
  static void debugPlayback(
    State<PlayerPage> state, {
    Duration? position,
    Duration? duration,
    Duration? buffered,
    bool? completed,
    bool? playing,
    Player? player,
  }) {
    final session = state as _PlayerPageState;
    if (player != null) session._player = player;
    if (duration != null) {
      session._onDuration(duration);
    }
    if (buffered != null) session._onBuffer(buffered);
    if (position != null) session._onPosition(position);
    if (completed != null) session._onCompletionChanged(completed);
    if (playing != null) session._playing.value = playing;
  }

  @visibleForTesting
  static void debugProxyBuffering(State<PlayerPage> state, double speedBps) {
    final session = state as _PlayerPageState;
    session._isBuffering = true;
    session._isProxyAccelerated = true;
    session._proxySpeedBps = speedBps;
    session._publishBufferStatus();
  }

  /// Real media badges from decoder/track facts only. Resolution is
  /// judged by long side as well as height so cropped movie frames
  /// (1920x800, 1280x536) still class as 1080P/720P instead of
  /// producing no badge at all (v1.2.0 root-cause fix).
  @visibleForTesting
  static List<String> mediaBadgesFor({
    required int width,
    required int height,
    String gamma = '',
    String primaries = '',
    String qualityLabel = '',
    bool dolbyVision = false,
    double fps = 0,
    int bitrateBps = 0,
    String audioCodec = '',
    int audioChannels = 0,
    String videoCodec = '',
    String container = '',
  }) {
    final badges = <String>[];
    final longSide = width > height ? width : height;
    if (height >= 2000 || longSide >= 3400) {
      badges.add('4K');
    } else if (height >= 1300 || longSide >= 2300) {
      badges.add('2K');
    } else if (height >= 950 || longSide >= 1700) {
      badges.add('1080P');
    } else if (height >= 650 || longSide >= 1100) {
      badges.add('720P');
    } else if (height >= 420 || longSide >= 700) {
      badges.add('480P');
    }
    final label = qualityLabel.toLowerCase();
    if (dolbyVision ||
        label.contains('杜比视界') ||
        label.contains('dolby vision') ||
        label.contains('dovi')) {
      badges.add('杜比视界');
    } else if (gamma.toLowerCase().contains('pq') ||
        gamma.toLowerCase().contains('hlg') ||
        primaries.toLowerCase().contains('2020') ||
        label.contains('hdr')) {
      badges.add('HDR');
    }
    final vc = videoCodec.toLowerCase();
    if (vc.contains('hevc') || vc.contains('265')) {
      badges.add('H265');
    } else if (vc.contains('264') || vc.contains('avc')) {
      badges.add('H264');
    } else if (vc.contains('av1')) {
      badges.add('AV1');
    } else if (vc.contains('vp9')) {
      badges.add('VP9');
    }
    if (label.contains('web-dl') || label.contains('webdl')) {
      badges.add('WEB-DL');
    } else if (label.contains('webrip')) {
      badges.add('WEBRip');
    } else if (label.contains('bluray') || label.contains('blu-ray')) {
      badges.add('BluRay');
    } else if (label.contains('hdtv')) {
      badges.add('HDTV');
    }
    // Container from mpv file-format (real fact), label as fallback.
    final cf = container.toLowerCase();
    if (cf.contains('matroska') ||
        cf.contains('mkv') ||
        label.contains('mkv')) {
      badges.add('MKV');
    } else if (cf.contains('mp4') ||
        cf.contains('mov') ||
        cf.contains('m4v') ||
        label.contains('mp4')) {
      badges.add('MP4');
    } else if (cf.contains('mpegts') || cf == 'ts') {
      badges.add('TS');
    } else if (cf.contains('webm')) {
      badges.add('WEBM');
    } else if (cf.contains('avi')) {
      badges.add('AVI');
    } else if (cf.contains('flv')) {
      badges.add('FLV');
    }
    if (fps >= 10) badges.add('${fps.round()}fps');
    if (bitrateBps > 0) {
      badges.add('${(bitrateBps / 1000000).toStringAsFixed(1)}Mbps');
    }
    final codec = audioCodec.toLowerCase();
    if (codec.contains('atmos') || label.contains('全景声')) {
      badges.add('全景声');
    } else if (codec.contains('eac3') || codec.contains('ac3')) {
      badges.add(audioChannels >= 6 ? '杜比5.1' : '杜比音效');
    } else if (codec.contains('dts')) {
      badges.add('DTS');
    } else if (codec.contains('truehd')) {
      badges.add('TrueHD');
    } else if (codec.contains('flac')) {
      badges.add('FLAC');
    } else if (codec.contains('aac')) {
      badges.add('AAC');
    }
    if (audioChannels >= 8) {
      badges.add('7.1声道');
    } else if (audioChannels >= 6 && !badges.any((b) => b.contains('5.1'))) {
      badges.add('5.1声道');
    }
    return badges;
  }

  /// Enter/exit transition: fade + slight scale/slide up on enter,
  /// reversed on exit (PageRouteBuilder reverseDuration).
  static PageRoute<void> route(Widget page) {
    return PageRouteBuilder<void>(
      transitionDuration: const Duration(milliseconds: 320),
      reverseTransitionDuration: const Duration(milliseconds: 260),
      pageBuilder: (_, _, _) => page,
      transitionsBuilder: (_, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.045),
              end: Offset.zero,
            ).animate(curved),
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.97, end: 1).animate(curved),
              child: child,
            ),
          ),
        );
      },
    );
  }

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  static const List<double> _speedOptions = [0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

  bool _isDisposing = false;
  Player? _player;
  late final _mpvBuffers = CupoDeviceProfile.recommendedMpvBufferProfile(
    isConstrained: CupoDeviceProfile.isConstrainedTvOrLowMem,
    isLiveMode: false,
  );
  VideoController? _videoController;
  // Android Media3 ExoPlayer kernel (v1.2.7, user approved):
  // 'mpv' default, 'exoplayer' selectable on Android only.
  String _kernel = 'mpv';
  exo.VideoPlayerController? _exoController;
  bool get _isExoActive =>
      _kernel == 'exoplayer' && Platform.isAndroid && _exoController != null;
  final GlobalKey<VideoState> _videoKey = GlobalKey<VideoState>();
  // skipTraversal: the full-screen root node must not compete in D-Pad
  // directional traversal. On wide TV surfaces its center is closer to the
  // left OSD pills than the right-hand pill group, so arrow-right from
  // next_ep escaped focus to PlayerRoot instead of reaching quality.
  // Explicit requestFocus() still works for the hidden-OSD state.
  final FocusNode _keyboardFocusNode = FocusNode(
    debugLabel: 'PlayerRoot',
    skipTraversal: true,
  );
  final _osdPrimaryFocusNode = FocusNode(debugLabel: 'PlayerOsdPlayPause');
  final FocusNode _osdAspectFocusNode = FocusNode(
    debugLabel: 'PlayerOsdAspect',
  );
  final FocusScopeNode _errorScopeNode = FocusScopeNode(
    debugLabel: 'PlayerErrorScope',
  );
  final FocusNode _errorPrimaryFocusNode = FocusNode(
    debugLabel: 'PlayerErrorPrimary',
  );

  final List<StreamSubscription<dynamic>> _subs = [];
  Future<void>? _playerReleaseFuture;
  void Function()? _unregisterShutdown;
  Future<void>? _mpvTuningFuture;
  Timer? _osdTimer;
  Timer? _progressSaveTimer;
  Timer? _hudHintTimer;
  Timer? _statsTimer;

  // VOD state
  late int _routeIndex;
  late int _episodeIndex;
  int _pendingSeekMs = 0;
  int _introSkipSec = 0;
  int _outroSkipSec = 0;
  bool _appliedIntroSkipForEpisode = false;
  bool _triggeredOutroForEpisode = false;
  bool _wasCompleted = false;
  int _nextEpisodeCountdownSec = 0;
  Timer? _nextEpisodeCountdownTimer;
  Timer? _sleepTimer;
  int _sleepTimerMinutes = 0;
  final _chapters = ValueNotifier<List<MediaChapter>>(const []);
  String? _hwdecBadge;
  List<String> _mediaBadges = const [];
  int _badgeVideoWidth = 0;
  int _badgeVideoHeight = 0;
  double _badgeFps = 0;
  int _badgeBitrateBps = 0;
  String _badgeAudioCodec = '';
  String _badgeVideoCodec = '';
  String _badgeContainer = '';
  int _badgeAudioChannels = 0;
  var _chapterQuery = (token: -1, retry: false);
  var _hwdecQuery = (token: -1, retry: false);
  final _nextEpisodePrefetch = NextEpisodePrefetchState<PlayableStream>();
  bool _prefetchedNextForCurrentEpisode = false;
  final _seekAccelerator = SeekRepeatAccelerator();
  int? _heldSeekMs;
  final _deviceControls = const PlayerDeviceControls();
  final _dlna = DlnaCastService();
  DlnaDevice? _castDevice;
  CastDeliveryMode _castMode = CastDeliveryMode.direct;
  Timer? _castPoll;
  bool _castBusy = false;
  bool _castPlaying = false;
  bool _pollingCast = false;
  bool _localMediaChanged = false;
  String _castMessage = '';
  bool get _useAudioFocus =>
      !widget.testDisableNativePlayer && !kIsWeb && Platform.isAndroid;
  bool _isScreenLocked = false;
  bool _showLockOverlayButton = false;
  Timer? _lockOverlayTimer;
  double? _speedBeforeLongPress;
  List<StreamVariant> _variants = const [];
  List<DanmakuItem> _danmakuItems = const [];
  final TextEditingController _danmakuSearchTitleController =
      TextEditingController();
  String _lastAutoDanmakuSearchTitle = '';
  int _danmakuLoadSeq = 0;
  Timer? _danmakuRetryTimer;
  Completer<void>? _danmakuRetryWait;
  PlayableStream? _activePlayableStream;
  List<playback_models.SubtitleTrack> _externalSubtitles = const [];
  final List<String> _externalSubtitleProxyTokens = [];
  final Map<String, String> _externalSubtitleProxyUrls = {};
  final Set<String> _attachedExternalSubUrlsForOpen = {};
  final Set<String> _externalSubtitleTitlesForOpen = {};
  bool _supportsPgsDecoder = true;
  SubtitleRenderMode _subtitleRenderMode = SubtitleRenderMode.flutterOverlay;
  String? _activeSubtitleTrackId;
  bool _userDisabledSubtitles = false;
  String? _userPreferredSubtitleKey;
  int _openMediaToken = 0;
  int _autoSelectedSubOpenToken = -1;
  int _autoSelectedAudioOpenToken = -1;
  bool _hasExternalTracksEvaluatedForOpen = false;
  int _selectedVariantIndex = 0;
  String? _activeProxyToken;
  bool _isProxyAccelerated = false;
  bool _hasReceivedValidPlayback = false;
  bool _retriedDirectWithoutProxy = false;
  int _autoFallbackStep = 0;
  final DirectLinkRefreshGuard _directLinkRefreshGuard =
      DirectLinkRefreshGuard();
  final VodRouteFailoverState _vodRouteFailover = VodRouteFailoverState();
  bool _isRefreshingDirectLink = false;
  double _subtitleScale = 1.0;
  double _subtitleBottomMargin = 36.0;
  String _audioChannelMode = 'auto-safe';
  String _preferredAudioLang = '';
  String _preferredSubtitleLang = '';
  double _subtitleDelaySec = 0.0;
  double _audioDelaySec = 0.0;

  // 播放器设置 snapshot (loaded in initState from StorageService typed
  // getters; every field below is consumed by a real playback path).
  int _seekSeconds = 10;
  double _longPressSpeed = 2.0;
  bool _preferLandscape = true;
  bool _backgroundPause = true;
  bool _resumePrompt = false;
  bool _rememberProgress = true;
  bool _autoNextEpisode = true;
  bool _autoSkipIntroOutro = true;
  bool _systemVolume = true;
  bool _preloadNext = true;
  int _preloadTriggerPercent = 80;
  bool _preloadWifiOnly = true;
  bool _showInfo = true;
  bool _showMediaBadges = true;
  bool _showTitleLogo = true;
  double _subtitleOpacity = 1.0;
  String _subtitleColorKey = 'white';
  String _subtitleBorderKey = 'thin';
  String _subtitleBackgroundKey = 'none';
  int _volumeMax = 130;
  bool _pausedByBackground = false;
  bool _resumePromptShown = false;
  bool _resumePromptOpen = false;
  PlayerNetworkKind _networkKind = PlayerNetworkKind.unknown;

  bool _isModalSheetOpen = false;
  bool _wasErrorVisible = false;

  // Playback telemetry
  final _playing = ValueNotifier(false);
  bool get _isPlaying => _playing.value;
  final _timeline = ValueNotifier((
    position: Duration.zero,
    duration: Duration.zero,
    buffered: Duration.zero,
    preview: null as double?,
  ));
  final _bufferStatus = ValueNotifier((false, ''));
  final _telemetry = ValueNotifier((false, ''));
  (String, int, int, int, int)? _lastSaved;

  bool _isBuffering = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _bufferedPosition = Duration.zero;
  double _bufferingPercent = 0.0;
  double _proxySpeedBps = 0.0;
  int _proxyActiveWorkers = 0;
  int _proxyEffectiveWorkers = 0;
  int _proxyMaxWorkers = 0;
  int _proxyBufferedBytes = 0;
  final AccountThrottleAutoSwitchGuard _throttleGuard =
      AccountThrottleAutoSwitchGuard();
  bool _hasAutoSwitchedThrottledStream = false;
  double _volume = 100.0;
  double _lastNonZeroVolume = 100.0;
  double _speed = 1.0;
  String _aspectMode = 'fit';
  bool _isDesktopFullscreen = false;
  bool _desktopPipActive = false;
  bool _enteredDesktopFullscreen = false;
  bool _isDraggingSlider = false;
  double _dragSliderMs = 0;

  // Resolve & UI state
  int _loadSeq = 0;
  bool _isResolving = true;
  String _resolvingHint = '正在解析播放地址...';
  String _qualityLabel = '';
  String _errorMessage = '';
  final MpvStreamErrorSelfHealState _streamErrorSelfHeal =
      MpvStreamErrorSelfHealState();
  bool _needsCloudAuth = false;

  /// Play failed because the bundle has no pan cookie configured
  /// ("还没有配置夸克 Cookie，请先去配置中心登录…"): offer a jump to
  /// the source config center instead of a raw bundle error.
  bool _needsBundleConfig = false;
  bool _bundleConfigDialogShown = false;
  bool _osdVisible = true;
  bool get _showOsd => _osdVisible && !_isScreenLocked;
  set _showOsd(bool visible) {
    _osdVisible = visible;
    if (visible) {
      _publishProgress();
      _publishBufferStatus();
    }
  }

  bool _osdChildFocused = false;
  String _centerHudHint = '';

  // Dolby Vision dual-engine (Apple native AVPlayerLayer EDR + cross-platform GPU shader)
  static const MethodChannel _nativeEdrChannel = MethodChannel(
    'com.cupox.player/native_edr_channel',
  );
  static const String _nativeEdrViewType = 'com.cupox.player/native_edr_view';

  // v1.4.5: Dolby GPU color correction defaults OFF — auto-enabling
  // turned non-P5 pictures green. Only a manual tap turns it on,
  // and switching kernel (incl. AE) never re-enables it.
  DoviEnginePreference _doviPref = DoviEnginePreference.off;
  ActiveDoviEngine _activeDoviEngine = ActiveDoviEngine.none;
  bool _isNativeEdrActive = false;
  bool _nativeEdrFailed = false;
  String? _doviContainer;
  int? _doviContainerProfile;
  String? _activeStreamUrl;
  Map<String, String> _activeStreamHeaders = const {};
  String? _activeUpstreamStreamUrl;
  Map<String, String> _activeUpstreamStreamHeaders = const {};
  String? _mpvColorMatrix;
  String? _mpvColorLevels;
  String? _mpvPrimaries;
  String? _mpvGamma;
  String? _mpvPixelFormat;
  String? _mpvHwPixelFormat;
  String? _appliedDoviShaderKey;
  File? _tempDoviShaderFile;
  Timer? _nativeEdrTimeoutTimer;
  Future<void> _doviSyncQueue = Future<void>.value();

  bool get _isApple => !kIsWeb && (Platform.isIOS || Platform.isMacOS);

  /// AetherEngine conditional gate: iOS 17.4+ / macOS 14.4+ only;
  /// older systems have no AE and fall back to libmpv.
  bool get _aeSupported =>
      _isApple &&
      AeKernel.isSupported(
        isIOS: Platform.isIOS,
        isMacOS: Platform.isMacOS,
        osVersion: Platform.operatingSystemVersion,
      );

  bool get _isDesktop =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  bool _orientationInitialized = false;
  bool _managesPhoneOrientation = false;
  bool _enteredFromPortrait = false;
  bool _isLandscapeLocked = false;
  bool _didSetPreferredOrientations = false;
  bool _didEnterImmersive = false;

  void _initEpisode() {
    _routeIndex = widget.initialRouteIndex;
    _vodRouteFailover.reset(_routeIndex);
    _episodeIndex = widget.initialEpisodeIndex;
    _pendingSeekMs = widget.sourceManager.storage.playerRememberProgress
        ? widget.initialPositionMs
        : 0;
    final settings = widget.sourceManager.storage.getVodSkipSettings(
      widget.vod.vodKey,
    );
    _introSkipSec = settings.introSec;
    _outroSkipSec = settings.outroSec;
  }

  @override
  void didUpdateWidget(PlayerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.vod.vodKey == widget.vod.vodKey) return;
    _loadPlayerSettings();
    if (Platform.isAndroid &&
        widget.sourceManager.storage.playerKernel == 'exoplayer') {
      _kernel = 'exoplayer';
    }
    _nextEpisodePrefetch.clear();
    _initEpisode();
    _position = _duration = Duration.zero;
    _loadCurrentMedia();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    CrashBlackBox.instance.recordBreadcrumb('PLAYER', 'enter mode=vod');
    widget.sourceManager.storage.danmakuSettingsRevision.addListener(
      _onDanmakuSettingsChanged,
    );
    final storage = widget.sourceManager.storage;
    _loadPlayerSettings();
    if (storage.playerKernel == 'ae') {
      _kernel = AeKernel.resolveKernel(
        'ae',
        isIOS: !kIsWeb && Platform.isIOS,
        isMacOS: !kIsWeb && Platform.isMacOS,
        osVersion: kIsWeb ? '' : Platform.operatingSystemVersion,
      );
    }
    _initEpisode();
    _speed = storage.defaultSpeed;
    // 画面填充 (explicit) wins over 默认画面比例; both rows stay in sync.
    _aspectMode = storage.playerAspectSpecIdOverride ?? storage.aspectRatioMode;
    if (storage.isInitialized) {
      _subtitleScale =
          storage.playerSubtitleScaleOverride ?? storage.subtitleScale;
      _subtitleBottomMargin =
          storage.playerSubtitleBottomMarginOverride ??
          storage.subtitleBottomMargin;
      _audioChannelMode = storage.audioChannelMode;
      _preferredAudioLang = storage.preferredAudioLang;
      _preferredSubtitleLang = storage.preferredSubtitleLang;
      // 默认字幕语言 = 关闭: start every episode with subtitles off.
      _userDisabledSubtitles = _preferredSubtitleLang == 'off';
    }
    if (CupoDeviceProfile.isConstrainedTvOrLowMem) {
      PaintingBinding.instance.imageCache.clear();
      unawaited(CupoDeviceProfile.trimIdleContexts());
    }
    if (!widget.testDisableNativePlayer) {
      final player = Player(
        configuration: PlayerConfiguration(
          bufferSize: _effectiveBuffers.playerBufferBytes,
        ),
      );
      _player = player;
      final hwdec = _hwdecValue(storage);
      _videoController = VideoController(
        player,
        configuration: VideoControllerConfiguration(
          enableHardwareAcceleration: hwdec != 'no',
          hwdec: hwdec,
        ),
      );
      _mpvTuningFuture = _configureNativeMpv(
        hardwareDecode: storage.hardwareDecode,
      );

      if (_useAudioFocus) {
        _deviceControls.setAudioFocusLostHandler(({required isTransient}) {
          if (!_isPlaying) return;
          unawaited(player.pause());
          _showHudHint('音频焦点被占用，已暂停');
        });
      }
      _bindPlayerStreams();
      _unregisterShutdown = PlayerShutdownRegistry.instance.register(
        _shutdownPlayerForExit,
      );
      if (_isApple) {
        _nativeEdrChannel.setMethodCallHandler(_handleNativeEdrMethodCall);
      }
    }
    _syncDesktopFullscreenState();

    _progressSaveTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _persistWatchProgress(periodic: true),
    );

    if (_preloadWifiOnly) unawaited(_probeNetworkKind());
    _loadCurrentMedia();
    _scheduleOsdAutoHide();
  }

  /// 仅 Wi-Fi 预加载 network probe, done once at player entry so the
  /// prefetch trigger itself stays synchronous. Unknown (probe pending or
  /// interface list unavailable) is treated as unmetered.
  Future<void> _probeNetworkKind() async {
    try {
      final interfaces = await NetworkInterface.list(includeLoopback: false);
      _networkKind = PlayerSettings.classifyNetwork(
        interfaces.map((interface) => interface.name),
      );
    } catch (_) {
      _networkKind = PlayerNetworkKind.unknown;
    }
  }

  void _loadPlayerSettings() {
    _seekSeconds = storage.playerSeekSeconds;
    _longPressSpeed = storage.playerLongPressSpeed;
    _preferLandscape = storage.playerPreferLandscape;
    _backgroundPause = storage.playerBackgroundPause;
    _resumePrompt = storage.playerResumePrompt;
    _rememberProgress = storage.playerRememberProgress;
    _autoNextEpisode = storage.playerAutoNextEpisode;
    _autoSkipIntroOutro = storage.playerAutoSkipIntroOutro;
    _systemVolume = storage.playerSystemVolume;
    _preloadNext = storage.playerPreloadNext;
    _preloadTriggerPercent = storage.playerPreloadTriggerPercent;
    _preloadWifiOnly = storage.playerPreloadWifiOnly;
    _showInfo = storage.playerShowInfo;
    _showMediaBadges = storage.playerShowMediaBadges;
    _showTitleLogo = storage.playerShowTitleLogo;
    _subtitleOpacity = storage.playerSubtitleOpacity;
    _subtitleColorKey = storage.playerSubtitleColor;
    _subtitleBorderKey = storage.playerSubtitleBorder;
    _subtitleBackgroundKey = storage.playerSubtitleBackground;
    _volumeMax = storage.playerMpvVolumeMax;
  }

  /// 缓冲上限 / 向后缓冲 applied over the device profile.
  ({
    int cacheSecs,
    int demuxerMaxBytes,
    int demuxerBackBytes,
    int playerBufferBytes,
  })
  get _effectiveBuffers {
    return PlayerSettings.effectiveBuffers(
      profile: (
        cacheSecs: _mpvBuffers.cacheSecs,
        demuxerMaxBytes: _mpvBuffers.demuxerMaxBytes,
        demuxerBackBytes: _mpvBuffers.demuxerBackBytes,
        playerBufferBytes: _mpvBuffers.playerBufferBytes,
      ),
      bufferLimitSecs: storage.playerBufferLimitSecs,
      backBufferSecs: storage.playerBackBufferSecs,
    );
  }

  String? _diskCacheDirPath(StorageService storage) {
    if (!storage.playerMpvDiskCache || storage.supportDirectoryPath == null) {
      return null;
    }
    final dir = storage.mpvCacheDirectory;
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
    } catch (_) {
      return null;
    }
    return dir.path;
  }

  String _hwdecValue(StorageService storage) => PlayerSettings.hwdecValue(
    storage.playerHwdecMode,
    hardwareDecode: storage.hardwareDecode,
    isAndroid: !kIsWeb && Platform.isAndroid,
    isApple: _isApple,
    isWindows: !kIsWeb && Platform.isWindows,
  );

  /// 切后台自动暂停: pause on background/lock, never auto-resume.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      // Engine is going away: stop mpv before its callbacks are freed.
      unawaited(_shutdownPlayerForExit());
      return;
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (_backgroundPause && _isPlaying && _castDevice == null) {
        _pausedByBackground = true;
        unawaited(_pausePlayback());
        unawaited(_persistWatchProgress());
      }
    } else if (state == AppLifecycleState.resumed && _pausedByBackground) {
      _pausedByBackground = false;
      if (mounted && !_isDisposing) {
        _showHudHint('切后台已暂停，点播放继续');
        _wakeOsd();
      }
    }
  }

  /// App exit (Cmd+Q / terminate): wait for mpv stop+dispose before
  /// the engine is torn down, otherwise the mpv core thread delivers
  /// property changes into freed media_kit_video callbacks (Mac
  /// v1.2.4 SIGSEGV in mp_client_send_property_changes).
  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await PlayerShutdownRegistry.instance.shutdownAll();
    return AppExitResponse.exit;
  }

  Future<void> _pausePlayback() async {
    _playing.value = false;
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('pause');
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    await _player?.pause();
  }

  Future<void> _resumePlayback() async {
    _playing.value = true;
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('play');
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    await _player?.play();
  }

  Future<void> _configureNativeMpv({required bool hardwareDecode}) async {
    if (_isDisposing || !mounted) return;
    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    final spec = _aspectSpec;
    final buffers = _effectiveBuffers;
    final properties = MpvNativeConfig.buildProperties(
      cacheSecs: buffers.cacheSecs,
      demuxerMaxBytes: buffers.demuxerMaxBytes,
      demuxerBackBytes: buffers.demuxerBackBytes,
      streamBufferBytes: _mpvBuffers.streamBufferBytes,
      hardwareDecode: hardwareDecode,
      isAndroid: !kIsWeb && Platform.isAndroid,
      aspectOverride: spec.mpvAspectOverride,
      keepAspect: spec.mpvKeepAspect,
      panscan: spec.mpvPanscan,
      audioChannels: _audioChannelMode,
      subtitleScale: _subtitleScale,
      subtitlePos: SubtitleSupport.subtitleBottomMarginToMpvSubPos(
        _subtitleBottomMargin,
      ),
      cacheEnabled: storage.playerMpvCache,
      diskCacheDir: _diskCacheDirPath(storage),
      networkTimeoutSecs: storage.playerMpvNetworkTimeoutSecs,
      framedrop: storage.playerMpvFramedrop,
      volumeMax: _volumeMax,
      hwdecOverride: _hwdecValue(storage),
      audioLanguageList: PlayerSettings.mpvLanguageList(_preferredAudioLang),
      subtitleLanguageList: PlayerSettings.mpvLanguageList(
        _preferredSubtitleLang,
      ),
      subtitleColor: PlayerSettings.mpvSubtitleColor(
        _subtitleColorKey,
        opacity: _subtitleOpacity,
      ),
      subtitleBorderSize: PlayerSettings.subtitleBorderSize(_subtitleBorderKey),
      subtitleBackColor: PlayerSettings.mpvSubtitleBackColor(
        _subtitleBackgroundKey,
      ),
    );
    await MpvNativeConfig.applyProperties(
      properties,
      platform.setProperty,
      shouldContinue: () => !_isDisposing && mounted,
      onError: (key, error) =>
          debugPrint('[PlayerPage] mpv $key failed: ${error.runtimeType}'),
    );
    try {
      final raw = await platform.getProperty('decoder-list');
      final supported = SubtitleSupport.hasPgsDecoderInList(raw.toString());
      if (_isDisposing || !mounted) return;
      if (supported != _supportsPgsDecoder) {
        _supportsPgsDecoder = supported;
        final existingSubs = _player?.state.tracks.subtitle;
        if (existingSubs != null && existingSubs.isNotEmpty) {
          _handleSubtitleTracksUpdated(existingSubs, forceReevaluate: true);
        }
      }
    } catch (error) {
      debugPrint('[PlayerPage] decoder-list unavailable: ${error.runtimeType}');
    }
  }

  Future<void> _setMpvProperty(
    NativePlayer platform,
    String key,
    String value,
  ) async {
    if (_isDisposing || !mounted) return;
    try {
      await platform.setProperty(key, value);
    } catch (e) {
      debugPrint('[PlayerPage] mpv $key failed: ${e.runtimeType}');
    }
  }

  void _startProxyTelemetry() {
    if (_activeProxyToken?.isNotEmpty != true) return;
    _statsTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _pollProxyTelemetry(),
    );
  }

  void _pollProxyTelemetry() {
    if (!mounted) return;
    final token = _activeProxyToken;
    if (token == null || token.isEmpty) return;
    final stats = widget.sourceManager.panResolver.getProxyStats(token);
    var metadataChanged = false;
    if (stats.doviProfile != null &&
        stats.doviProfile != _doviContainerProfile) {
      _doviContainerProfile = stats.doviProfile;
      metadataChanged = true;
    }
    if (stats.container != null && stats.container != _doviContainer) {
      _doviContainer = stats.container;
      metadataChanged = true;
    }
    if (metadataChanged) {
      _scheduleDoviSync();
    }
    final nextSpeed = stats.bytesPerSecond;
    final nextActive = stats.activeWorkers;
    final nextEffective = stats.effectiveConcurrency;
    final nextMax = stats.maxConcurrency;
    final workersChanged =
        nextActive != _proxyActiveWorkers ||
        nextEffective != _proxyEffectiveWorkers ||
        nextMax != _proxyMaxWorkers ||
        stats.bufferedBytes != _proxyBufferedBytes;
    final shouldRefreshUi = _isBuffering || _showOsd;
    _proxyActiveWorkers = nextActive;
    _proxyEffectiveWorkers = nextEffective;
    _proxyMaxWorkers = nextMax;
    _proxyBufferedBytes = stats.bufferedBytes;
    if ((shouldRefreshUi &&
            ((nextSpeed - _proxySpeedBps).abs() >= 1024 || workersChanged)) ||
        (nextSpeed == 0 && _proxySpeedBps != 0)) {
      _proxySpeedBps = nextSpeed;
      _publishBufferStatus();
    }

    // Account-level UID global bucket hard-throttle guard:
    // Uses a 12s sliding cumulative window (triggering at >= 6s cumulative
    // throttling, including `speed == 0` full stalls) so intermittent
    // buffer -> play 1s -> buffer loops still smoothly auto-switch to the
    // highest available cloud-transcoded rate-limit-free variant.
    _checkAccountThrottleAutoSwitch(
      speedBps: nextSpeed,
      activeWorkers: nextActive,
    );
  }

  void _checkAccountThrottleAutoSwitch({
    required double speedBps,
    required int activeWorkers,
  }) {
    if (_isResolving ||
        !_isProxyAccelerated ||
        _hasAutoSwitchedThrottledStream ||
        _variants.length <= 1) {
      _throttleGuard.reset();
      return;
    }
    if (!AccountThrottleAutoSwitchGuard.shouldSamplePlayback(
      isPlaying: _isPlaying,
      isDraggingSlider: _isDraggingSlider,
      hasError: _errorMessage.isNotEmpty,
      isResolving: _isResolving,
    )) {
      return;
    }
    final currentVariant =
        (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
        ? _variants[_selectedVariantIndex]
        : null;
    if (currentVariant == null ||
        AccountThrottleAutoSwitchGuard.isTranscodedVariant(currentVariant)) {
      _throttleGuard.reset();
      return;
    }
    final Duration? bufferedAhead = _duration.inMilliseconds > 0
        ? (_bufferedPosition > _position
              ? _bufferedPosition - _position
              : Duration.zero)
        : null;
    final triggered = _throttleGuard.recordSample(
      isBuffering: _isBuffering,
      speedBps: speedBps,
      activeWorkers: activeWorkers,
      bufferedAhead: bufferedAhead,
    );
    if (!triggered) return;

    final fallbackIdx =
        AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
          _variants,
          currentIndex: _selectedVariantIndex,
        );
    if (fallbackIdx == null) {
      _throttleGuard.reset();
      return;
    }
    _hasAutoSwitchedThrottledStream = true;
    _throttleGuard.reset();
    final target = _variants[fallbackIdx];
    _showHudHint('检测到账号原画限速，已自动切换至免限速 ${target.label}');
    unawaited(
      _openVariantAt(fallbackIdx, preservePosition: true, isAutoFallback: true),
    );
  }

  Future<void> _releaseActiveProxy({bool notify = true}) async {
    _statsTimer?.cancel();
    _statsTimer = null;
    final token = _activeProxyToken;
    _activeProxyToken = null;
    _isProxyAccelerated = false;
    _proxySpeedBps = 0;
    _proxyActiveWorkers = 0;
    _proxyEffectiveWorkers = 0;
    _proxyMaxWorkers = 0;
    _proxyBufferedBytes = 0;
    _throttleGuard.reset();
    if (notify) _publishBufferStatus();
    _doviContainer = null;
    _doviContainerProfile = null;
    if (token != null && token.isNotEmpty) {
      await widget.sourceManager.panResolver.releaseProxyStream(token);
    }
  }

  Future<void> _releaseExternalSubtitleProxies() async {
    final tokens = List<String>.of(_externalSubtitleProxyTokens);
    _externalSubtitleProxyTokens.clear();
    _externalSubtitleProxyUrls.clear();
    _attachedExternalSubUrlsForOpen.clear();
    _externalSubtitleTitlesForOpen.clear();
    for (final token in tokens) {
      await widget.sourceManager.panResolver.unregisterSubtitleProxy(token);
    }
  }

  SubtitleViewConfiguration _buildSubtitleViewConfiguration() {
    return SubtitleViewConfiguration(
      visible: _subtitleRenderMode == SubtitleRenderMode.flutterOverlay,
      style: TextStyle(
        color: PlayerSettings.subtitleColor(
          _subtitleColorKey,
          opacity: _subtitleOpacity,
        ),
        fontSize: 24 * _subtitleScale,
        fontWeight: FontWeight.w600,
        backgroundColor: PlayerSettings.subtitleBackgroundColor(
          _subtitleBackgroundKey,
        ),
        shadows: PlayerSettings.subtitleShadows(_subtitleBorderKey),
      ),
      padding: EdgeInsets.only(bottom: _subtitleBottomMargin),
    );
  }

  bool _isExternalSubtitleTrack(SubtitleTrack track) {
    if (track.uri) return true;
    final title = (track.title ?? '').trim().toLowerCase();
    return title.isNotEmpty && _externalSubtitleTitlesForOpen.contains(title);
  }

  SubtitleTrackDescriptor _describeSubtitleTrack(SubtitleTrack track) {
    final isExternal = _isExternalSubtitleTrack(track);
    var sourceUrl = track.uri ? track.id : '';
    if (sourceUrl.isEmpty && isExternal) {
      final titleLower = (track.title ?? '').trim().toLowerCase();
      for (final ext in _externalSubtitles) {
        if (ext.title.trim().toLowerCase() == titleLower) {
          sourceUrl = ext.url;
          break;
        }
      }
    }
    return SubtitleTrackDescriptor(
      id: track.id,
      title: track.title ?? '',
      language: track.language ?? '',
      codec: track.codec ?? '',
      decoder: track.decoder ?? '',
      isDefault: track.isDefault ?? false,
      isImage: track.image ?? false,
      isExternal: isExternal,
      sourceUrl: sourceUrl,
    );
  }

  String _subtitlePreferenceKey(SubtitleTrack track) {
    final title = (track.title ?? '').trim().toLowerCase();
    final lang = (track.language ?? '').trim().toLowerCase();
    final codec = (track.codec ?? '').trim().toLowerCase();
    return '$title|$lang|$codec|${_isExternalSubtitleTrack(track)}';
  }

  Future<void> _applySubtitleRenderMode(
    SubtitleRenderDecision decision, {
    bool showUnsupportedPgsHint = false,
  }) async {
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      await _setMpvProperty(
        platform,
        'sub-visibility',
        decision.mpvSubVisibility,
      );
      await _setMpvProperty(platform, 'sub-ass', decision.mpvSubAss);
    }
    if (_isDisposing || !mounted) return;
    _subtitleRenderMode = decision.mode;
    _videoKey.currentState?.update(
      subtitleViewConfiguration: _buildSubtitleViewConfiguration(),
    );
    setState(() {});
    if (showUnsupportedPgsHint && decision.isUnsupportedPgs) {
      _showHudHint('当前平台内核暂不支持 PGS 蓝光位图字幕，请切换文本或外挂字幕');
    }
  }

  Future<void> _syncSubtitleRenderModeForTrack(
    SubtitleTrack track, {
    bool showUnsupportedPgsHint = false,
  }) async {
    final isOff = track.id == 'no' || track.id == 'auto';
    if (isOff) {
      await _applySubtitleRenderMode(
        SubtitleSupport.decideRenderMode(isOff: true, isBitmap: false),
      );
      return;
    }
    final descriptor = _describeSubtitleTrack(track);
    final isPgs = SubtitleSupport.isPgsSubtitle(
      codec: descriptor.codec,
      title: descriptor.title,
      sourceUrl: descriptor.sourceUrl,
    );
    final isBitmap = SubtitleSupport.isBitmapSubtitle(
      codec: descriptor.codec,
      decoder: descriptor.decoder,
      isImage: descriptor.isImage,
      title: descriptor.title,
      sourceUrl: descriptor.sourceUrl,
    );
    final decision = SubtitleSupport.decideRenderMode(
      isOff: false,
      isBitmap: isBitmap,
      isPgs: isPgs,
      supportsPgsDecoder: _supportsPgsDecoder,
    );
    await _applySubtitleRenderMode(
      decision,
      showUnsupportedPgsHint: showUnsupportedPgsHint,
    );
  }

  Future<void> _applySelectedSubtitleTrack(
    SubtitleTrack track, {
    required bool userInitiated,
  }) async {
    if (_isDisposing || !mounted) return;
    _activeSubtitleTrackId = track.id;
    await _player?.setSubtitleTrack(track);
    if (_isDisposing || !mounted) return;
    await _syncSubtitleRenderModeForTrack(
      track,
      showUnsupportedPgsHint: userInitiated,
    );
  }

  void _selectSubtitleTrackByUser(SubtitleTrack track) {
    _userDisabledSubtitles = false;
    _userPreferredSubtitleKey = _subtitlePreferenceKey(track);
    _autoSelectedSubOpenToken = _openMediaToken;
    final lang = SubtitleSupport.canonicalLanguageTag(
      language: track.language,
      title: track.title,
    );
    if (lang.isNotEmpty && widget.sourceManager.storage.isInitialized) {
      unawaited(widget.sourceManager.storage.setPreferredSubtitleLang(lang));
      _preferredSubtitleLang = lang;
    }
    unawaited(_applySelectedSubtitleTrack(track, userInitiated: true));
  }

  void _disableSubtitlesByUser() {
    _userDisabledSubtitles = true;
    _userPreferredSubtitleKey = null;
    _activeSubtitleTrackId = null;
    _autoSelectedSubOpenToken = _openMediaToken;
    _player?.setSubtitleTrack(SubtitleTrack.no());
    unawaited(
      _applySubtitleRenderMode(
        SubtitleSupport.decideRenderMode(isOff: true, isBitmap: false),
      ),
    );
  }

  Future<void> _attachManualExternalSubtitle(String raw) async {
    final parsed = SubtitleSupport.parseManualSubtitleInput(raw);
    if (!parsed.isValid) {
      _showHudHint(parsed.error);
      return;
    }
    final platform = _player?.platform;
    if (platform is! NativePlayer) return;
    final openToken = _openMediaToken;
    final resolver = widget.sourceManager.panResolver;
    final title = parsed.title;
    final uri = parsed.uri;
    var path = parsed.path;
    String? token;
    try {
      if (uri == null || uri.scheme == 'file') {
        if (uri != null) path = uri.toFilePath();
        if (!File(path).existsSync()) {
          _showHudHint('本地字幕文件不存在');
          return;
        }
      } else {
        final proxied = await resolver.registerSubtitleProxy(
          upstreamUrl: path,
          fileName: title,
        );
        path = proxied.toString();
        token = LocalStreamProxy.subtitleTokenFromUrl(path);
        if (!mounted || _isDisposing || openToken != _openMediaToken) {
          await resolver.unregisterSubtitleProxy(token);
          return;
        }
      }
      final lang = SubtitleSupport.inferLanguageFromFileName(title);
      await platform.command([
        'sub-add',
        path,
        'select',
        title,
        lang.isEmpty ? 'auto' : lang,
      ]);
    } catch (e) {
      if (token != null) await resolver.unregisterSubtitleProxy(token);
      debugPrint('[PlayerPage] manual subtitle failed: ${e.runtimeType}');
      if (mounted && !_isDisposing && openToken == _openMediaToken) {
        _showHudHint('外挂字幕加载失败');
      }
      return;
    }
    if (!mounted || _isDisposing || openToken != _openMediaToken) {
      if (token != null) await resolver.unregisterSubtitleProxy(token);
      return;
    }
    if (token != null) _externalSubtitleProxyTokens.add(token);
    _externalSubtitleTitlesForOpen.add(title.toLowerCase());
    _userDisabledSubtitles = false;
    _autoSelectedSubOpenToken = _openMediaToken;
    _hasExternalTracksEvaluatedForOpen = true;
    _showHudHint('已挂载外挂字幕');
  }

  void _handleSubtitleTracksUpdated(
    List<SubtitleTrack> rawTracks, {
    bool forceReevaluate = false,
  }) {
    if (_isDisposing || !mounted || _isNativeEdrActive) return;
    final realTracks = rawTracks
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();

    if (_userDisabledSubtitles) {
      if (_activeSubtitleTrackId != null ||
          _subtitleRenderMode != SubtitleRenderMode.off) {
        _activeSubtitleTrackId = null;
        _player?.setSubtitleTrack(SubtitleTrack.no());
        unawaited(
          _applySubtitleRenderMode(
            SubtitleSupport.decideRenderMode(isOff: true, isBitmap: false),
          ),
        );
      }
      return;
    }

    if (realTracks.isEmpty) {
      if (_subtitleRenderMode != SubtitleRenderMode.off) {
        unawaited(
          _applySubtitleRenderMode(
            SubtitleSupport.decideRenderMode(isOff: true, isBitmap: false),
          ),
        );
      }
      return;
    }

    final preferredKey = _userPreferredSubtitleKey;
    if (preferredKey != null && _autoSelectedSubOpenToken != _openMediaToken) {
      for (final t in realTracks) {
        if (_subtitlePreferenceKey(t) == preferredKey) {
          _autoSelectedSubOpenToken = _openMediaToken;
          unawaited(_applySelectedSubtitleTrack(t, userInitiated: false));
          return;
        }
      }
    }

    final hasExternalNow = realTracks.any(_isExternalSubtitleTrack);
    final shouldAutoPick =
        _autoSelectedSubOpenToken != _openMediaToken ||
        (preferredKey == null &&
            hasExternalNow &&
            !_hasExternalTracksEvaluatedForOpen) ||
        (forceReevaluate && preferredKey == null);

    if (shouldAutoPick) {
      _autoSelectedSubOpenToken = _openMediaToken;
      if (hasExternalNow) _hasExternalTracksEvaluatedForOpen = true;
      final descriptors = realTracks.map(_describeSubtitleTrack).toList();
      final bestIndex = SubtitleSupport.pickPreferredSubtitleIndex(
        descriptors,
        supportsPgsDecoder: _supportsPgsDecoder,
        preferredLanguage: _preferredSubtitleLang,
      );
      if (bestIndex >= 0 && bestIndex < realTracks.length) {
        unawaited(
          _applySelectedSubtitleTrack(
            realTracks[bestIndex],
            userInitiated: false,
          ),
        );
      }
      return;
    }

    final activeId = _activeSubtitleTrackId ?? _player?.state.track.subtitle.id;
    if (activeId != null && activeId != 'no' && activeId != 'auto') {
      for (final t in realTracks) {
        if (t.id == activeId) {
          unawaited(_syncSubtitleRenderModeForTrack(t));
          break;
        }
      }
    }
  }

  void _resetSubtitleStateForOpen() {
    _openMediaToken++;
    _attachedExternalSubUrlsForOpen.clear();
    _externalSubtitleTitlesForOpen.clear();
    _activeSubtitleTrackId = null;
    _hasExternalTracksEvaluatedForOpen = false;
    _subtitleDelaySec = 0.0;
    _audioDelaySec = 0.0;
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      unawaited(_setMpvProperty(platform, 'sub-visibility', 'no'));
      unawaited(_setMpvProperty(platform, 'sub-ass', 'no'));
      unawaited(
        _setMpvProperty(platform, 'sub-delay', _subtitleDelaySec.toString()),
      );
      unawaited(
        _setMpvProperty(platform, 'audio-delay', _audioDelaySec.toString()),
      );
    }
  }

  void _publishProgress() {
    if (!_showOsd) return;
    _timeline.value = (
      position: _position,
      duration: _duration,
      buffered: _bufferedPosition,
      preview: _isDraggingSlider ? _dragSliderMs : null,
    );
    _publishTelemetry();
  }

  void _publishTelemetry() {
    if (!_showInfo) {
      _telemetry.value = (false, '');
      return;
    }
    if (_showOsd) _telemetry.value = (_isBuffering, _topTelemetryLabel);
  }

  void _publishBufferStatus() {
    _bufferStatus.value = (
      _isBuffering,
      _isBuffering ? _bufferingStatusLabel : '',
    );
    _publishTelemetry();
  }

  void _onBuffer(Duration buffered) {
    _bufferedPosition = buffered;
    _publishProgress();
  }

  Future<void> _prefetchNextEpisode() async {
    final route = _routeIndex;
    final index = _episodeIndex + 1;
    final source = _currentSource!;
    final ep = source.episodes[index];
    final generation = _nextEpisodePrefetch.beginPrefetch(
      routeIndex: route,
      episodeIndex: index,
      episodeUrl: ep.url,
    );
    if (generation == null) return;
    try {
      final stream = await widget.sourceManager.resolveEpisodeStream(
        ep,
        siteKey: widget.vod.siteKey,
        playFlag: source.name,
      );
      _nextEpisodePrefetch.completePrefetch(
        generation: generation,
        routeIndex: route,
        episodeIndex: index,
        episodeUrl: ep.url,
        value: stream,
      );
    } on StateError {
      // CatVod reports an invalidated source or unavailable JS runtime this way.
      _nextEpisodePrefetch.failPrefetch(generation: generation);
    } on Exception {
      _nextEpisodePrefetch.failPrefetch(generation: generation);
    }
  }

  /// 预加载下一集解析触发, honoring 仅 Wi-Fi 预加载.
  Future<void> _maybePrefetchNextEpisode({
    required int routeIndex,
    required int episodeIndex,
  }) async {
    if (!PlayerSettings.preloadAllowedOnNetwork(
      wifiOnly: _preloadWifiOnly,
      kind: _networkKind,
    )) {
      debugPrint('[PlayerPage] preload skipped: cellular + wifi-only');
      return;
    }
    if (_isDisposing ||
        !mounted ||
        routeIndex != _routeIndex ||
        episodeIndex != _episodeIndex) {
      return;
    }
    await _prefetchNextEpisode();
  }

  void _onCompletionChanged(bool completed) {
    // EDR includes the completion flag in every state notification.
    if (_isResolving || _wasCompleted == completed) return;
    _wasCompleted = completed;
    if (completed) _startNextEpisodeCountdown();
  }

  void _startNextEpisodeCountdown() {
    if (!_autoNextEpisode ||
        _nextEpisodeCountdownSec > 0 ||
        !_hasNextEpisode ||
        _isResolving ||
        _isDraggingSlider ||
        _errorMessage.isNotEmpty) {
      return;
    }
    if (!_isModalSheetOpen) _keyboardFocusNode.requestFocus();
    setState(() => _nextEpisodeCountdownSec = 5);
    _nextEpisodeCountdownTimer = Timer.periodic(const Duration(seconds: 1), (
      timer,
    ) {
      if (_isDisposing || !mounted) {
        timer.cancel();
        return;
      }
      setState(() => _nextEpisodeCountdownSec--);
      if (_nextEpisodeCountdownSec == 0) {
        timer.cancel();
        _playEpisode(_episodeIndex + 1);
      }
    });
  }

  void _cancelNextEpisodeCountdown() {
    if (_nextEpisodeCountdownSec == 0) return;
    _nextEpisodeCountdownTimer?.cancel();
    setState(() => _nextEpisodeCountdownSec = 0);
  }

  void _applyInitialPosition(int durationMs) {
    if (_resumePromptOpen) return;
    if (_appliedIntroSkipForEpisode && _pendingSeekMs == 0) return;
    final pending = _pendingSeekMs;
    // 续播弹窗提示: ask once instead of silently resuming.
    if (_resumePrompt &&
        _rememberProgress &&
        !_resumePromptShown &&
        pending > 2000 &&
        pending < durationMs - 3000) {
      _resumePromptShown = true;
      _resumePromptOpen = true;
      _appliedIntroSkipForEpisode = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_showResumePrompt(pending, durationMs));
      });
      return;
    }
    _pendingSeekMs = 0;
    final intro = _appliedIntroSkipForEpisode
        ? null
        : SkipIntroOutroPlanner.resolveAutoIntroSeekMs(
            introSec: _autoSkipIntroOutro ? _introSkipSec : 0,
            pendingSeekMs: pending,
            durationMs: durationMs,
          );
    // Consume the decision even on resume so a later duration update cannot rewind.
    _appliedIntroSkipForEpisode = true;
    if (intro != null) {
      unawaited(_seekToPosition(Duration(milliseconds: intro), exact: true));
      _showHudHint('已跳过片头 ${formatPlaybackTime(intro)}');
    } else if (!_isNativeEdrActive &&
        pending > 2000 &&
        pending < durationMs - 3000) {
      unawaited(_seekToPosition(Duration(milliseconds: pending), exact: true));
      _showHudHint('已续播至 ${formatPlaybackTime(pending)}');
    }
  }

  Future<void> _showResumePrompt(int pendingMs, int durationMs) async {
    if (!mounted || _isDisposing) {
      _resumePromptOpen = false;
      return;
    }
    unawaited(_pausePlayback());
    final resume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => CupoAlertDialog(
        title: const Text('续播提示'),
        content: Text('上次看到 ${formatPlaybackTime(pendingMs)}，是否从上次位置继续？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('从头播放'),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('从上次位置继续'),
          ),
        ],
      ),
    );
    _resumePromptOpen = false;
    if (!mounted || _isDisposing) return;
    _pendingSeekMs = 0;
    if (resume == true) {
      unawaited(
        _seekToPosition(Duration(milliseconds: pendingMs), exact: true),
      );
      _showHudHint('已续播至 ${formatPlaybackTime(pendingMs)}');
    } else {
      final intro = SkipIntroOutroPlanner.resolveAutoIntroSeekMs(
        introSec: _autoSkipIntroOutro ? _introSkipSec : 0,
        pendingSeekMs: 0,
        durationMs: durationMs,
      );
      if (intro != null) {
        unawaited(_seekToPosition(Duration(milliseconds: intro), exact: true));
        _showHudHint('已跳过片头 ${formatPlaybackTime(intro)}');
      } else {
        _showHudHint('从头播放');
      }
    }
    unawaited(_resumePlayback());
  }

  Future<void> _readMediaProperty({required bool chapters}) async {
    if (_isDisposing || !mounted || _isNativeEdrActive) return;
    final platform = _player?.platform;
    if (platform is! NativePlayer || platform.disposed) return;
    final token = _openMediaToken;
    final query = chapters ? _chapterQuery : _hwdecQuery;
    final firstRead = query.token != token;
    if (!firstRead && !query.retry) return;

    // Mark in flight before awaiting. Only an inconclusive first read gets a retry.
    void markQuery({required bool retry}) {
      if (chapters) {
        _chapterQuery = (token: token, retry: retry);
      } else {
        _hwdecQuery = (token: token, retry: retry);
      }
    }

    markQuery(retry: false);
    final name = chapters ? 'chapter-list' : 'hwdec-current';
    String? raw;
    try {
      raw = await platform.getProperty(name);
    } on AssertionError catch (error) {
      if (!_isDisposing && mounted) {
        debugPrint('[PlayerPage] $name: ${error.runtimeType}');
      }
    } on Exception catch (error) {
      debugPrint('[PlayerPage] $name: ${error.runtimeType}');
    }
    if (_isDisposing ||
        !mounted ||
        platform.disposed ||
        token != _openMediaToken ||
        _isNativeEdrActive ||
        _isResolving) {
      return;
    }
    if (chapters) {
      final parsed = MediaChapter.parseMpvChapterList(raw);
      if (parsed.isEmpty && firstRead) markQuery(retry: true);
      if (parsed.isNotEmpty) _chapters.value = parsed;
    } else {
      final backend = raw?.trim().toLowerCase() ?? '';
      if (firstRead && (backend.isEmpty || backend == 'auto')) {
        markQuery(retry: true);
      }
      if (raw == null) return;
      final badge = MpvNativeConfig.formatHwdecBadge(backend);
      if (_hwdecBadge != badge) setState(() => _hwdecBadge = badge);
    }
  }

  void _onDuration(Duration duration) {
    _duration = duration;
    _publishProgress();
    if (duration.inMilliseconds <= 0) return;
    _hasReceivedValidPlayback = true;
    if (!_isResolving) {
      _applyInitialPosition(duration.inMilliseconds);
      if (_chapterQuery.token != _openMediaToken) {
        unawaited(_readMediaProperty(chapters: true));
      }
    }
  }

  void _onPosition(Duration pos) {
    _position = pos;
    // Keep the bundle-facing playback snapshot (getPlayInfo) fresh.
    final registry = PlaybackRegistry.instance;
    final ep = _currentEpisode;
    registry.update(
      PlaybackSnapshot(
        url:
            _variants.isNotEmpty &&
                _selectedVariantIndex >= 0 &&
                _selectedVariantIndex < _variants.length
            ? _variants[_selectedVariantIndex].url
            : (ep?.url ?? ''),
        title: widget.vod.title,
        flag: _currentSource?.name ?? '',
        episodeName: '${ep?.name ?? ''} ${ep?.panFileName ?? ''}',
        cover: widget.vod.posterUrl,
        siteKey: widget.vod.siteKey,
        vodId: widget.vod.id,
        speed: _speed,
        positionMs: pos.inMilliseconds,
        durationMs: _duration.inMilliseconds,
      ),
    );
    if (!_isResolving && _hasNextEpisode) {
      final ms = pos.inMilliseconds;
      final duration = _duration.inMilliseconds;
      if (_preloadNext &&
          NextEpisodePrefetchState.shouldStartPrefetch(
            positionMs: ms,
            durationMs: duration,
            hasNextEpisode: true,
            alreadyStartedForCurrent: _prefetchedNextForCurrentEpisode,
            triggerPercent: _preloadTriggerPercent,
          )) {
        _prefetchedNextForCurrentEpisode = true;
        unawaited(
          _maybePrefetchNextEpisode(
            routeIndex: _routeIndex,
            episodeIndex: _episodeIndex,
          ),
        );
      }
      if (_autoNextEpisode &&
          _autoSkipIntroOutro &&
          SkipIntroOutroPlanner.shouldTriggerOutroCountdown(
            outroSec: _outroSkipSec,
            positionMs: ms,
            durationMs: duration,
            hasNextEpisode: true,
            alreadyTriggeredForEpisode: _triggeredOutroForEpisode,
          )) {
        _triggeredOutroForEpisode = true;
        _startNextEpisodeCountdown();
      }
    }
    if (pos.inMilliseconds > 500) {
      if (_hwdecQuery.retry && _hwdecQuery.token == _openMediaToken) {
        unawaited(_readMediaProperty(chapters: false));
      }
      if (_chapterQuery.retry && _chapterQuery.token == _openMediaToken) {
        unawaited(_readMediaProperty(chapters: true));
      }
      _hasReceivedValidPlayback = true;
    }
    final shouldAutoClearError = _streamErrorSelfHeal.onPlaybackPosition(
      errorMessage: _errorMessage,
      isPlaying: _isPlaying,
      isBuffering: _isBuffering,
      position: pos,
    );
    if (shouldAutoClearError) {
      debugPrint(
        '[PlayerPage] Auto-cleared mpv stream error after playback '
        'advanced to ${pos.inMilliseconds}ms: $_errorMessage',
      );
      setState(() => _errorMessage = '');
    }
    _publishProgress();
  }

  void _bindPlayerStreams() {
    final player = _player;
    if (player == null) return;
    _subs.add(
      player.stream.tracks.listen((tracks) {
        if (_isDisposing || !mounted) return;
        _updateMediaBadges(_badgeVideoWidth, _badgeVideoHeight);
        unawaited(_refreshMediaBadgesFromMpv());
        _handleSubtitleTracksUpdated(tracks.subtitle);
        if (_preferredAudioLang.isNotEmpty &&
            _autoSelectedAudioOpenToken != _openMediaToken) {
          final audio = tracks.audio
              .where((t) => t.id != 'auto' && t.id != 'no')
              .toList();
          final index = SubtitleSupport.pickPreferredAudioIndex(
            audio
                .map(
                  (t) => (
                    id: t.id,
                    title: t.title ?? '',
                    language: t.language ?? '',
                  ),
                )
                .toList(),
            preferredLanguage: _preferredAudioLang,
          );
          if (index >= 0 && index < audio.length) {
            _autoSelectedAudioOpenToken = _openMediaToken;
            unawaited(player.setAudioTrack(audio[index]));
          }
        }
      }),
    );
    _subs.add(
      player.stream.track.listen((track) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        final sub = track.subtitle;
        if (sub.id == 'no') {
          _activeSubtitleTrackId = null;
          unawaited(_syncSubtitleRenderModeForTrack(sub));
          return;
        }
        if (sub.id == 'auto') return;
        final matched = player.state.tracks.subtitle.firstWhere(
          (t) => t.id == sub.id,
          orElse: () => sub,
        );
        _activeSubtitleTrackId = matched.id;
        unawaited(_syncSubtitleRenderModeForTrack(matched));
      }),
    );
    _subs.add(
      player.stream.playing.listen((playing) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if (_useAudioFocus && playing && !_isPlaying) {
          unawaited(_deviceControls.requestAudioFocus());
        }
        _playing.value = playing;
      }),
    );
    _subs.add(
      player.stream.buffering.listen((buffering) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _isBuffering = buffering;
        _publishBufferStatus();
      }),
    );
    _subs.add(
      player.stream.buffer.listen((buf) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _onBuffer(buf);
      }),
    );
    _subs.add(
      player.stream.bufferingPercentage.listen((pct) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if ((pct - _bufferingPercent).abs() >= 2 || pct >= 99) {
          _bufferingPercent = pct;
          _publishBufferStatus();
        }
      }),
    );
    _subs.add(
      player.stream.position.listen((pos) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if (_isResolving) return;
        _onPosition(pos);
      }),
    );
    _subs.add(
      player.stream.duration.listen((dur) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if (_isResolving) return;
        _onDuration(dur);
      }),
    );
    _subs.add(
      player.stream.volume.listen((vol) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        setState(() => _volume = vol);
      }),
    );
    _subs.add(
      player.stream.completed.listen((completed) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _onCompletionChanged(completed);
      }),
    );
    _subs.add(
      player.stream.videoParams.listen((vp) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted) return;
        if ((vp.w ?? 0) > 0 && (vp.h ?? 0) > 0) {
          unawaited(_readMediaProperty(chapters: false));
          if (_chapterQuery.retry && _chapterQuery.token == _openMediaToken) {
            unawaited(_readMediaProperty(chapters: true));
          }
        }
        _mpvColorMatrix = vp.colormatrix;
        _mpvColorLevels = vp.colorlevels;
        _mpvPrimaries = vp.primaries;
        _mpvGamma = vp.gamma;
        _mpvPixelFormat = vp.pixelformat;
        _mpvHwPixelFormat = vp.hwPixelformat;
        _scheduleDoviSync();
        _updateMediaBadges(vp.w ?? 0, vp.h ?? 0);
        unawaited(_refreshMediaBadgesFromMpv());
      }),
    );
    _subs.add(
      player.stream.error.listen((err) {
        if (_castDevice != null || _localMediaChanged) return;
        if (_isDisposing || !mounted || err.trim().isEmpty) return;
        if (MpvErrorClassifier.isNonFatalHardwareDecodeNoise(err)) {
          debugPrint('[PlayerPage] Ignored non-fatal mpv hwdec log: $err');
          return;
        }
        if (_tryAutoFallbackOnError(err)) {
          return;
        }
        setState(() {
          _errorMessage =
              '播放异常：${PanResolver.formatErrorMessage(err, providerName: '视频源')}';
          _streamErrorSelfHeal.recordStreamError(_position);
          _showOsd = true;
        });
      }),
    );
  }

  /// Real media badges from decoder/track facts only: resolution,
  /// HDR/Dolby Vision, fps, bitrate, audio codec/channels （全景声）.
  void _updateMediaBadges(int w, int h) {
    if (w > 0 && h > 0) {
      _badgeVideoWidth = w;
      _badgeVideoHeight = h;
    }
    final video = _player?.state.track.video;
    if ((video?.fps ?? 0) > 0) _badgeFps = video!.fps!;
    if ((video?.bitrate ?? 0) > 0) _badgeBitrateBps = video!.bitrate!;
    if ((video?.codec ?? '').isNotEmpty) _badgeVideoCodec = video!.codec!;
    final audio = _player?.state.track.audio;
    if ((audio?.codec ?? '').isNotEmpty) _badgeAudioCodec = audio!.codec!;
    if ((audio?.channelscount ?? 0) > 0) {
      _badgeAudioChannels = audio!.channelscount!;
    }
    final badges = PlayerPage.mediaBadgesFor(
      width: _badgeVideoWidth,
      height: _badgeVideoHeight,
      gamma: _mpvGamma ?? '',
      primaries: _mpvPrimaries ?? '',
      qualityLabel: _qualityLabel,
      dolbyVision: _activeDoviEngine != ActiveDoviEngine.none,
      fps: _badgeFps,
      bitrateBps: _badgeBitrateBps,
      audioCodec: _badgeAudioCodec,
      audioChannels: _badgeAudioChannels,
      videoCodec: _badgeVideoCodec,
      container: _badgeContainer,
    );
    if (badges.join('|') != _mediaBadges.join('|')) {
      setState(() => _mediaBadges = badges);
    }
  }

  /// Track fps/bitrate/codec often populate after videoParams fires,
  /// so also read real mpv properties (estimated-vf-fps,
  /// video-bitrate, audio-codec-name, channel count) and recompute.
  Future<void> _refreshMediaBadgesFromMpv() async {
    final platform = _player?.platform;
    if (platform is! NativePlayer || platform.disposed) return;
    Future<String?> prop(String name) async {
      try {
        return await platform.getProperty(name);
      } catch (_) {
        return null;
      }
    }

    final fps =
        double.tryParse((await prop('estimated-vf-fps')) ?? '') ??
        double.tryParse((await prop('container-fps')) ?? '');
    var bitrate = double.tryParse((await prop('video-bitrate')) ?? '');
    if (bitrate == null || bitrate <= 0) {
      bitrate = double.tryParse((await prop('bitrate')) ?? '');
    }
    final codec = await prop('audio-codec-name');
    final videoCodec = await prop('video-codec') ?? await prop('video-format');
    final container = await prop('file-format');
    final channels = int.tryParse(
      (await prop('audio-params/channel-count')) ?? '',
    );
    if (_isDisposing || !mounted || platform.disposed) return;
    if (fps != null && fps > 0) _badgeFps = fps;
    if (bitrate != null && bitrate > 0) _badgeBitrateBps = bitrate.round();
    if (codec != null && codec.trim().isNotEmpty) {
      _badgeAudioCodec = codec.trim();
    }
    if (channels != null && channels > 0) _badgeAudioChannels = channels;
    if (videoCodec != null && videoCodec.trim().isNotEmpty) {
      _badgeVideoCodec = videoCodec.trim();
    }
    if (container != null && container.trim().isNotEmpty) {
      _badgeContainer = container.trim();
    }
    _updateMediaBadges(_badgeVideoWidth, _badgeVideoHeight);
  }

  void _scheduleDoviSync() {
    if (_isDisposing || !mounted) return;
    _doviSyncQueue = _doviSyncQueue
        .then((_) => _syncDoviCorrection())
        .catchError(
          (Object e) =>
              debugPrint('[PlayerPage] Dolby sync failed: ${e.runtimeType}'),
        );
  }

  DoviDetectionInput _buildDoviDetectionInput() {
    final ep = _currentEpisode;
    final variant =
        (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
        ? _variants[_selectedVariantIndex]
        : null;
    return DoviDetectionInput(
      title: widget.vod.title,
      episodeName: ep?.name ?? '',
      fileName: ep?.panFileName ?? '',
      qualityLabel: variant?.label ?? _qualityLabel,
      streamUrl: _activeStreamUrl ?? variant?.url ?? '',
      container: _doviContainer,
      containerDoviProfile: _doviContainerProfile,
      colormatrix: _mpvColorMatrix,
      colorlevels: _mpvColorLevels,
      primaries: _mpvPrimaries,
      gamma: _mpvGamma,
      pixelformat: _mpvPixelFormat,
      hwPixelformat: _mpvHwPixelFormat,
      nativeEdrFailed: _nativeEdrFailed,
    );
  }

  Future<void> _handleNativeEdrMethodCall(MethodCall call) async {
    if (_isDisposing || !mounted || call.method != 'onState') return;
    final args = call.arguments;
    if (args is! Map) return;
    if (!_isNativeEdrActive || _isResolving || _castDevice != null) return;

    final failed = args['failed'] == true;
    final completed = args['completed'] == true;
    final playing = args['isPlaying'] == true;
    final buffering = args['isBuffering'] == true;
    final posMs = (args['positionMs'] as num?)?.toInt() ?? 0;
    final durMs = (args['durationMs'] as num?)?.toInt() ?? 0;

    if (failed) {
      await _fallbackFromNativeEdrToMpv(reason: '原生 EDR 不兼容当前流，已无缝切换至 GPU 校色');
      return;
    }

    if (durMs > 0 || posMs > 500) {
      _hasReceivedValidPlayback = true;
      _nativeEdrTimeoutTimer?.cancel();
    }

    _playing.value = playing;
    _isBuffering = buffering;
    if (durMs > 0) {
      _duration = Duration(milliseconds: durMs);
      _applyInitialPosition(durMs);
    }
    if (posMs >= 0) _onPosition(Duration(milliseconds: posMs));
    _publishBufferStatus();

    _onCompletionChanged(completed);
  }

  Future<void> _disposeNativeEdrPlayer() async {
    _nativeEdrTimeoutTimer?.cancel();
    _nativeEdrTimeoutTimer = null;
    if (!_isApple || widget.testDisableNativePlayer) return;
    try {
      await _nativeEdrChannel.invokeMethod<void>('dispose');
    } catch (e) {
      debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
    }
    if (!_isDisposing && mounted && _isNativeEdrActive) {
      setState(() => _isNativeEdrActive = false);
    } else {
      _isNativeEdrActive = false;
    }
  }

  String _resolveNativeEdrStreamUrl() {
    final token = _activeProxyToken;
    if (token != null && token.isNotEmpty) {
      final mp4Url = widget.sourceManager.panResolver.buildMp4ProxyUrl(token);
      if (mp4Url != null && mp4Url.isNotEmpty) {
        return mp4Url;
      }
    }
    return _activeStreamUrl ?? '';
  }

  Future<void> _openInNativeAppleEdr({required int positionMs}) async {
    if (_isDisposing || !mounted || !_isApple) return;
    final streamUrl = _resolveNativeEdrStreamUrl();
    if (streamUrl.isEmpty) return;

    try {
      await _player?.pause();
    } catch (e) {
      debugPrint('[PlayerPage] pause failed: ${e.runtimeType}');
    }
    if (_isDisposing || !mounted) return;

    _hasReceivedValidPlayback = false;
    _nativeEdrTimeoutTimer?.cancel();
    setState(() {
      _isNativeEdrActive = true;
      _activeDoviEngine = ActiveDoviEngine.nativeAppleEdr;
      _isBuffering = true;
      _publishBufferStatus();
    });

    final token = _activeProxyToken;
    final headers = (token != null && token.isNotEmpty)
        ? const <String, String>{}
        : _activeStreamHeaders;

    try {
      await _nativeEdrChannel.invokeMethod<void>('setVideoGravity', {
        'mode': _aspectSpec.appleVideoGravity,
      });
      if (_isDisposing || !mounted) return;
      await _nativeEdrChannel.invokeMethod<void>('open', {
        'url': streamUrl,
        'headers': headers,
        'positionMs': positionMs,
        'speed': _speed,
        'volume': _volume.clamp(0.0, 100.0),
        'autoplay': true,
      });
      if (_isDisposing || !mounted) return;
      _nativeEdrTimeoutTimer = Timer(const Duration(seconds: 10), () {
        if (mounted &&
            _castDevice == null &&
            _isNativeEdrActive &&
            !_hasReceivedValidPlayback) {
          unawaited(
            _fallbackFromNativeEdrToMpv(reason: '原生 EDR 缓冲超时，已切换至 GPU 校色'),
          );
        }
      });
    } catch (e) {
      debugPrint('[PlayerPage] EDR open failed: ${e.runtimeType}');
      await _fallbackFromNativeEdrToMpv(reason: '原生 EDR 启动失败，已切换至 GPU 校色');
    }
  }

  Future<void> _resumeMpvFromNativeEdr() async {
    if (_isDisposing || !mounted) return;
    final resumeMs = _position.inMilliseconds;
    await _disposeNativeEdrPlayer();
    if (_isDisposing || !mounted) return;
    _pendingSeekMs = resumeMs > 1500 ? resumeMs : 0;
    final url = _activeStreamUrl;
    if (url != null && url.isNotEmpty) {
      _streamErrorSelfHeal.clear();
      _resetSubtitleStateForOpen();
      final openToken = _openMediaToken;
      await _mpvTuningFuture;
      if (_isDisposing || !mounted) return;
      await _player?.open(
        Media(
          url,
          httpHeaders: _activeStreamHeaders.isNotEmpty
              ? _activeStreamHeaders
              : null,
        ),
      );
      if (_isDisposing || !mounted) return;
      await _attachExternalSubtitlesForCurrentOpen(openToken);
      if (_isDisposing || !mounted) return;
      await _player?.setRate(_speed);
      if (_isDisposing || !mounted) return;
      await _player?.setVolume(_volume);
      if (_isDisposing || !mounted) return;
      await _applyAspectToUnderlyingEngines(_aspectSpec);
      if (_isDisposing || !mounted) return;
      _syncVideoViewAspectParameters(_aspectSpec);
    }
  }

  Future<void> _fallbackFromNativeEdrToMpv({required String reason}) async {
    if (_isDisposing || !mounted) return;
    _nativeEdrFailed = true;
    await _resumeMpvFromNativeEdr();
    if (_isDisposing || !mounted) return;
    _showHudHint(reason);
    _scheduleDoviSync();
  }

  Future<void> _syncDoviCorrection() async {
    if (_isDisposing || !mounted) return;
    if (_castDevice != null) return;

    final seq = _loadSeq;
    final requireProfile5 =
        !kIsWeb && Platform.isAndroid && _doviPref == DoviEnginePreference.auto;
    final targetEngine = requireProfile5 && _doviContainerProfile != 5
        ? ActiveDoviEngine.none
        : DoviP5Shader.selectEngine(
            _buildDoviDetectionInput(),
            isApple: _isApple,
            preference: _doviPref,
          );

    if (targetEngine == ActiveDoviEngine.nativeAppleEdr) {
      if (!_isNativeEdrActive && (_activeStreamUrl?.isNotEmpty ?? false)) {
        final resumeMs = _position.inMilliseconds > 1500
            ? _position.inMilliseconds
            : _pendingSeekMs;
        await _openInNativeAppleEdr(positionMs: resumeMs);
      } else if (mounted &&
          _activeDoviEngine != ActiveDoviEngine.nativeAppleEdr) {
        setState(() => _activeDoviEngine = ActiveDoviEngine.nativeAppleEdr);
      }
      return;
    }

    if (_isNativeEdrActive) {
      await _resumeMpvFromNativeEdr();
      if (_isDisposing || !mounted) return;
    }

    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    final shouldEnableShader = targetEngine == ActiveDoviEngine.mpvGpuShader;
    final matrixKey = DoviP5Shader.normalizeColorMatrix(_mpvColorMatrix);
    final levelsKey = DoviP5Shader.normalizeColorLevels(_mpvColorLevels);
    final nextKey = shouldEnableShader ? '$matrixKey/$levelsKey' : 'off';

    if (nextKey != _appliedDoviShaderKey) {
      _appliedDoviShaderKey = nextKey;

      if (shouldEnableShader) {
        final file = await DoviP5Shader.writeTempShaderFile(
          colormatrix: _mpvColorMatrix,
          colorlevels: _mpvColorLevels,
        );
        if (_isDisposing || !mounted || seq != _loadSeq) {
          _deleteShader(file);
          return;
        }
        final prevFile = _tempDoviShaderFile;
        _tempDoviShaderFile = file;
        if (prevFile != null && prevFile.path != file.path) {
          _deleteShader(prevFile);
        }

        if (!kIsWeb && Platform.isAndroid && storage.hardwareDecode) {
          await _setMpvProperty(platform, 'hwdec', 'mediacodec-copy');
          if (_isDisposing || !mounted || seq != _loadSeq) return;
        }
        await _setMpvProperty(platform, 'glsl-shaders', file.path);
        if (_isDisposing || !mounted) return;
      } else {
        await _setMpvProperty(platform, 'glsl-shaders', '');
        if (_isDisposing || !mounted) return;
        if (!kIsWeb && Platform.isAndroid) {
          await _setMpvProperty(
            platform,
            'hwdec',
            MpvNativeConfig.preferredHwdec(
              hardwareDecode: storage.hardwareDecode,
              isAndroid: true,
            ),
          );
          if (_isDisposing || !mounted) return;
        }
      }
    }

    if (!_isDisposing && mounted && seq == _loadSeq) {
      setState(() => _activeDoviEngine = targetEngine);
    }
  }

  void _cycleDoviMode() {
    final DoviEnginePreference next;
    if (_isApple) {
      next = switch (_doviPref) {
        DoviEnginePreference.auto => DoviEnginePreference.nativeEdr,
        DoviEnginePreference.nativeEdr => DoviEnginePreference.gpuShader,
        DoviEnginePreference.gpuShader => DoviEnginePreference.off,
        DoviEnginePreference.off => DoviEnginePreference.auto,
      };
    } else {
      next = switch (_doviPref) {
        DoviEnginePreference.auto => DoviEnginePreference.gpuShader,
        DoviEnginePreference.gpuShader => DoviEnginePreference.off,
        DoviEnginePreference.nativeEdr => DoviEnginePreference.off,
        DoviEnginePreference.off => DoviEnginePreference.auto,
      };
    }
    setState(() => _doviPref = next);
    _scheduleDoviSync();

    final input = _buildDoviDetectionInput();
    final hint = switch (next) {
      DoviEnginePreference.auto => '杜比引擎：自动探测',
      DoviEnginePreference.nativeEdr =>
        (_isApple && !input.supportsAppleNativeEdr)
            ? 'MKV 容器暂不支持苹果原生 EDR，已切回 GPU 校色'
            : '杜比引擎：苹果原生 1600nit EDR',
      DoviEnginePreference.gpuShader => '杜比引擎：GPU 着色器校色',
      DoviEnginePreference.off => '杜比引擎：已关闭',
    };
    _showHudHint(hint);
    _wakeOsd();
  }

  String get _doviPillLabel {
    if (_isApple) {
      return switch (_doviPref) {
        DoviEnginePreference.nativeEdr =>
          _activeDoviEngine == ActiveDoviEngine.nativeAppleEdr
              ? '杜比·原生EDR'
              : '杜比·GPU校色',
        DoviEnginePreference.gpuShader => '杜比·GPU校色',
        DoviEnginePreference.off => '杜比·关',
        DoviEnginePreference.auto => switch (_activeDoviEngine) {
          ActiveDoviEngine.nativeAppleEdr => '杜比·自动(EDR)',
          ActiveDoviEngine.mpvGpuShader => '杜比·自动(GPU)',
          ActiveDoviEngine.none => '杜比引擎',
        },
      };
    }
    return switch (_doviPref) {
      DoviEnginePreference.gpuShader => '杜比校色·开',
      DoviEnginePreference.nativeEdr => '杜比校色·开',
      DoviEnginePreference.off => '杜比校色·关',
      DoviEnginePreference.auto =>
        _activeDoviEngine == ActiveDoviEngine.mpvGpuShader
            ? '杜比校色·自动(开)'
            : '杜比校色',
    };
  }

  Future<void> _togglePlayOrPause() async {
    if (_isDisposing || !mounted) return;
    if (_localMediaChanged) return _openLocalAfterCast();
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>(
          _isPlaying ? 'pause' : 'play',
        );
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    if (_isExoActive) {
      final c = _exoController!;
      c.value.isPlaying ? await c.pause() : await c.play();
      return;
    }
    await _player?.playOrPause();
  }

  Future<void> _seekToPosition(Duration target, {bool exact = false}) async {
    if (_isDisposing || !mounted) return;
    if (_castDevice != null) return _seekCast(target);
    if (_localMediaChanged) {
      _position = target;
      _publishProgress();
      return;
    }
    _cancelNextEpisodeCountdown();
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('seekTo', {
          'positionMs': target.inMilliseconds,
        });
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    _streamErrorSelfHeal.reanchor(target);
    if (_isExoActive) {
      await _exoController!.seekTo(target);
      return;
    }
    final platform = _player?.platform;
    if (exact && platform is NativePlayer) {
      if (platform.disposed) return;
      final token = _openMediaToken;
      try {
        await platform.command(
          MpvNativeConfig.buildSeekCommand(target, exact: true),
        );
        return;
      } on AssertionError catch (error) {
        if (platform.disposed) return;
        debugPrint('[PlayerPage] exact seek: ${error.runtimeType}');
      } on Exception catch (error) {
        debugPrint('[PlayerPage] exact seek: ${error.runtimeType}');
      }
      if (_isDisposing ||
          !mounted ||
          platform.disposed ||
          token != _openMediaToken) {
        return;
      }
    }
    try {
      await _player?.seek(target);
    } on AssertionError {
      if (!_isDisposing &&
          mounted &&
          !(platform is NativePlayer && platform.disposed)) {
        rethrow;
      }
    }
  }

  Future<void> _setPlaybackRate(double rate) async {
    if (_isDisposing || !mounted) return;
    setState(() => _speed = rate);
    await _applyPlaybackRate(rate);
  }

  Future<void> _applyPlaybackRate(double rate) async {
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setSpeed', {'speed': rate});
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    if (_isExoActive) {
      await _exoController!.setPlaybackSpeed(rate);
      return;
    }
    await _player?.setRate(rate);
  }

  Future<void> _setPlaybackVolume(double v) async {
    if (_isDisposing || !mounted) return;
    final clamped = _isNativeEdrActive
        ? v.clamp(0.0, 100.0)
        : v.clamp(0.0, _volumeMax.toDouble());
    setState(() => _volume = clamped);
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setVolume', {
          'volume': clamped,
        });
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    if (_isExoActive) {
      await _exoController!.setVolume((clamped / 100).clamp(0.0, 1.0));
      return;
    }
    await _player?.setVolume(clamped);
  }

  void _setTrackProperty(String name, String value) {
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      unawaited(_setMpvProperty(platform, name, value));
    }
  }

  void _setAudioChannelMode(String mode) {
    _audioChannelMode = mode;
    _setTrackProperty('audio-channels', mode);
    if (storage.isInitialized) unawaited(storage.setAudioChannelMode(mode));
  }

  void _setAudioDelay(double seconds) {
    _audioDelaySec = SubtitleSupport.clampAudioDelay(seconds);
    _setTrackProperty('audio-delay', _audioDelaySec.toStringAsFixed(1));
  }

  void _setSubtitleDelay(double seconds) {
    _subtitleDelaySec = SubtitleSupport.clampSubtitleDelay(seconds);
    _setTrackProperty('sub-delay', _subtitleDelaySec.toStringAsFixed(1));
  }

  void _setSubtitleScale(double scale) {
    _subtitleScale = SubtitleSupport.clampSubtitleScale(scale);
    _setTrackProperty('sub-scale', _subtitleScale.toStringAsFixed(2));
    _videoKey.currentState?.update(
      subtitleViewConfiguration: _buildSubtitleViewConfiguration(),
    );
    if (storage.isInitialized) {
      unawaited(storage.setSubtitleScale(_subtitleScale));
      unawaited(
        storage.setStringSetting(
          PlayerSettingKeys.subtitleSize,
          PlayerSettings.subtitleScaleToSizeKey(_subtitleScale),
        ),
      );
    }
  }

  void _setSubtitleBottomMargin(double margin) {
    _subtitleBottomMargin = SubtitleSupport.clampSubtitleBottomMargin(margin);
    final pos = SubtitleSupport.subtitleBottomMarginToMpvSubPos(
      _subtitleBottomMargin,
    );
    _setTrackProperty('sub-pos', pos.toString());
    _videoKey.currentState?.update(
      subtitleViewConfiguration: _buildSubtitleViewConfiguration(),
    );
    if (storage.isInitialized) {
      unawaited(storage.setSubtitleBottomMargin(_subtitleBottomMargin));
      unawaited(
        storage.setStringSetting(
          PlayerSettingKeys.subtitleBottom,
          PlayerSettings.subtitleMarginToBottomKey(_subtitleBottomMargin),
        ),
      );
    }
  }

  /// Automatic resilience on startup / format errors (VOD):
  ///   1. If currently routed through [LocalStreamProxy], silently retry the same
  ///      variant directly (`upstreamUrl` + `upstreamHeaders`) once.
  ///   2. If direct playback also fails and a fallback quality variant exists
  ///      (e.g. `4K 流畅` / `2K` / `超清` HLS), switch automatically with a light HUD hint.
  bool _tryAutoFallbackOnError(String err, {bool fromOpenCatch = false}) {
    if (!fromOpenCatch &&
        MpvErrorClassifier.isNonFatalHardwareDecodeNoise(err)) {
      return false;
    }
    if (_isResolving) return true;
    if (_variants.isEmpty) return false;
    final refreshPosition = _position.inMilliseconds;
    // On 429 or a startup 403 try the transcoded stream first. A mid-stream
    // 403 may just need a fresh URL at the current quality.
    final preferRefresh =
        refreshPosition > 2000 &&
        _directLinkRefreshGuard.attempts == 0 &&
        _isResolvableVodEpisode(_currentEpisode) &&
        DirectLinkRefreshGuard.isAuthOrExpiryError(err);
    final currentVariant =
        (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
        ? _variants[_selectedVariantIndex]
        : null;
    if (AccountThrottleAutoSwitchGuard.isRateLimitError(err) &&
        !preferRefresh &&
        currentVariant != null &&
        !AccountThrottleAutoSwitchGuard.isTranscodedVariant(currentVariant) &&
        _autoFallbackStep < 2) {
      final transcodedIdx =
          AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
            _variants,
            currentIndex: _selectedVariantIndex,
          );
      if (transcodedIdx != null) {
        _autoFallbackStep = 2;
        _hasAutoSwitchedThrottledStream = true;
        _throttleGuard.reset();
        final target = _variants[transcodedIdx];
        _showHudHint('原画通道触发网盘限流，已自动切换至免限速 ${target.label}');
        unawaited(
          _openVariantAt(
            transcodedIdx,
            preservePosition: _position.inMilliseconds > 2000,
            forceBypassProxy: false,
            isAutoFallback: true,
          ),
        );
        return true;
      }
    }

    if (_directLinkRefreshGuard.canRefresh(
      error: err,
      isResolvableEpisode: _isResolvableVodEpisode(_currentEpisode),
      hasReceivedValidPlayback: _hasReceivedValidPlayback,
      positionMs: refreshPosition,
      isRefreshing: _isRefreshingDirectLink,
    )) {
      _directLinkRefreshGuard.markAttempt();
      unawaited(_refreshExpiredDirectLinkAndResume(refreshPosition));
      return true;
    }
    if (!fromOpenCatch &&
        !DirectLinkRefreshGuard.isFatalMidPlaybackError(err) &&
        !err.toLowerCase().contains('failed to recognize file format')) {
      return false;
    }

    // Stage 1: bypass LocalStreamProxy only on confirmed fatal open/format errors
    // (never silently) so cloud streams stay multi-connection accelerated.
    if (_isProxyAccelerated &&
        !_retriedDirectWithoutProxy &&
        _autoFallbackStep == 0) {
      _retriedDirectWithoutProxy = true;
      _autoFallbackStep = 1;
      _showHudHint('代理兼容重试（单路直连）...');
      unawaited(
        _openVariantAt(
          _selectedVariantIndex,
          preservePosition: false,
          forceBypassProxy: true,
          isAutoFallback: true,
        ),
      );
      return true;
    }

    // Stage 2: switch to next available transcoded/alternate quality variant.
    if (_autoFallbackStep < 2) {
      final nextIdx =
          AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
            _variants,
            currentIndex: _selectedVariantIndex,
          ) ??
          (_selectedVariantIndex + 1 < _variants.length
              ? _selectedVariantIndex + 1
              : null);
      if (nextIdx != null && nextIdx < _variants.length) {
        _autoFallbackStep = 2;
        final nextVariant = _variants[nextIdx];
        final keepProxyForTranscoded =
            nextVariant.useLocalProxy &&
            (LocalStreamProxy.isPlaylistUrl(nextVariant.url) ||
                nextVariant.isTranscoded);
        _showHudHint('原画格式兼容异常，已自动切换流畅线路');
        unawaited(
          _openVariantAt(
            nextIdx,
            preservePosition: false,
            forceBypassProxy: !keepProxyForTranscoded,
            isAutoFallback: true,
          ),
        );
        return true;
      }
    }

    return _tryAutoSwitchNextVodRoute();
  }

  bool _isResolvableVodEpisode(PlayEpisode? ep) =>
      ep != null &&
      (ep.isPanLink || ep.siteKey.isNotEmpty || widget.vod.siteKey.isNotEmpty);

  Future<void> _refreshExpiredDirectLinkAndResume(int resumePosMs) async {
    final ep = _currentEpisode;
    if (ep == null) {
      setState(() => _isResolving = false);
      return;
    }
    final seq = ++_loadSeq;
    final targetPosMs = resumePosMs > 2000 ? resumePosMs : _pendingSeekMs;
    final preferredLabel = _qualityLabel;
    _isRefreshingDirectLink = true;
    _cancelNextEpisodeCountdown();
    _streamErrorSelfHeal.clear();
    setState(() {
      _isResolving = true;
      _errorMessage = '';
      _pendingSeekMs = targetPosMs;
    });
    _showHudHint('直链已失效，正在无感刷新续播...');
    try {
      await _releaseActiveProxy();
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      await _releaseExternalSubtitleProxies();
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final stream = await widget.sourceManager.refreshEpisodeStream(
        ep,
        siteKey: widget.vod.siteKey,
        playFlag: _currentSource?.name,
      );
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final variants = stream.variants.isNotEmpty
          ? stream.variants
          : [
              StreamVariant(
                label: stream.qualityLabel.isNotEmpty
                    ? stream.qualityLabel
                    : '直链',
                url: stream.url,
                headers: stream.headers,
                useLocalProxy: stream.useLocalProxy,
                mirrorUrls: stream.mirrorUrls,
                isVip: stream.isVip,
              ),
            ];
      _externalSubtitles = stream.subtitles;
      final preferred = variants.indexWhere((v) => v.label == preferredLabel);
      setState(() {
        _variants = variants;
        _selectedVariantIndex = preferred >= 0 ? preferred : 0;
        _retriedDirectWithoutProxy = false;
        _autoFallbackStep = 0;
      });
      await _openVariantAt(
        _selectedVariantIndex,
        seq: seq,
        preservePosition: false,
        isAutoFallback: true,
      );
    } on PanAuthRequiredException catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      setState(() {
        _isResolving = false;
        _needsCloudAuth = true;
        _errorMessage = e.message;
        _showOsd = true;
      });
    } catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final panLoginMessage = _bundlePanLoginMessage(e);
      if (panLoginMessage == null &&
          _tryAutoSwitchNextVodRoute(keepPosMs: targetPosMs)) {
        return;
      }
      setState(() {
        _isResolving = false;
        _needsBundleConfig = panLoginMessage != null;
        _errorMessage =
            panLoginMessage ??
            PanResolver.formatErrorMessage(e, providerName: '视频源');
        _showOsd = true;
      });
      if (panLoginMessage != null) {
        _maybeShowBundleConfigDialog(panLoginMessage);
      }
    } finally {
      if (seq == _loadSeq) _isRefreshingDirectLink = false;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_orientationInitialized) return;
    _orientationInitialized = true;
    _initMobileOrientationAndImmersive();
  }

  void _initMobileOrientationAndImmersive() {
    final size = MediaQuery.maybeSizeOf(context);
    if (size == null) return;
    _managesPhoneOrientation = CupoDeviceProfile.canManagePhoneOrientation(
      context,
      viewportSize: size,
    );
    if (!_managesPhoneOrientation) return;

    PlayerPage._orientationReleaseTimer?.cancel();
    PlayerPage._orientationEpoch++;
    _enteredFromPortrait = size.height > size.width;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _didEnterImmersive = true;
    if (_enteredFromPortrait && _preferLandscape) {
      _setPhoneOrientation(landscape: true);
    }
  }

  void _setPhoneOrientation({required bool landscape}) {
    _isLandscapeLocked = landscape;
    _didSetPreferredOrientations = true;
    SystemChrome.setPreferredOrientations(
      landscape
          ? const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const [DeviceOrientation.portraitUp],
    );
  }

  // With no lock, a phone that entered in landscape still follows the sensor.
  bool get _phoneIsLandscape => _didSetPreferredOrientations
      ? _isLandscapeLocked
      : MediaQuery.orientationOf(context) == Orientation.landscape;

  void _togglePhoneOrientation() {
    _setPhoneOrientation(landscape: !_phoneIsLandscape);
    _showHudHint(_isLandscapeLocked ? '已切换横屏' : '已切换竖屏');
    _wakeOsd();
  }

  void _restoreMobileOrientation() {
    if (!_managesPhoneOrientation) return;
    if (_didEnterImmersive) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (!_didSetPreferredOrientations) return;

    PlayerPage._orientationReleaseTimer?.cancel();
    final epoch = ++PlayerPage._orientationEpoch;
    if (!_enteredFromPortrait) {
      SystemChrome.setPreferredOrientations(const []);
      return;
    }

    // Rotate back first, then let the system resume its own rotation policy.
    SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
    PlayerPage._orientationReleaseTimer = Timer(
      const Duration(milliseconds: 350),
      () {
        if (PlayerPage._orientationEpoch != epoch) return;
        PlayerPage._orientationReleaseTimer = null;
        SystemChrome.setPreferredOrientations(const []);
      },
    );
  }

  void _syncDesktopFullscreenState() {
    if (!_isDesktop) return;
    try {
      final win = WindowManager.instance.getCurrent();
      if (win != null) {
        _isDesktopFullscreen = win.isFullScreen;
      }
    } catch (_) {
      // Ignore if running in headless test environment.
    }
  }

  void _toggleDesktopFullscreen() {
    if (!_isDesktop) return;
    try {
      final win = WindowManager.instance.getCurrent();
      if (win == null) return;
      final next = !win.isFullScreen;
      win.isFullScreen = next;
      if (next) _enteredDesktopFullscreen = true;
      setState(() => _isDesktopFullscreen = next);
    } catch (_) {
      // Ignore window manager errors.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.sourceManager.storage.danmakuSettingsRevision.removeListener(
      _onDanmakuSettingsChanged,
    );
    _danmakuSearchTitleController.dispose();
    CrashBlackBox.instance.recordBreadcrumb('PLAYER', 'dispose');
    _isDisposing = true;
    final snapshot = PlaybackRegistry.instance.current;
    if (snapshot != null &&
        snapshot.siteKey == widget.vod.siteKey &&
        snapshot.vodId == widget.vod.id) {
      PlaybackRegistry.instance.clear();
    }
    _castPoll?.cancel();
    _danmakuRetryTimer?.cancel();
    if (_danmakuRetryWait != null && !_danmakuRetryWait!.isCompleted) {
      _danmakuRetryWait!.complete();
    }
    _dlna.dispose();
    if (_castDevice != null && _castMode.requiresForeground) {
      unawaited(_castProxy.stopLanRelay());
      unawaited(_deviceControls.setKeepScreenOn(false));
    }
    _nextEpisodePrefetch.clear();
    _nextEpisodeCountdownTimer?.cancel();
    _sleepTimer?.cancel();
    _lockOverlayTimer?.cancel();
    if (_useAudioFocus) {
      _deviceControls.setAudioFocusLostHandler(null);
      unawaited(_deviceControls.abandonAudioFocus());
    }
    ++_loadSeq;
    _statsTimer?.cancel();
    _statsTimer = null;
    _osdTimer?.cancel();
    _progressSaveTimer?.cancel();
    _hudHintTimer?.cancel();
    _nativeEdrTimeoutTimer?.cancel();
    _unregisterShutdown?.call();
    _unregisterShutdown = null;
    unawaited(_persistWatchProgress());
    unawaited(_releaseActiveProxy(notify: false));
    unawaited(_releaseExternalSubtitleProxies());
    if (_isApple && !widget.testDisableNativePlayer) {
      _nativeEdrChannel.setMethodCallHandler(null);
      unawaited(_disposeNativeEdrPlayer());
    }
    final player = _player;
    unawaited(_disposeExoPlayer());
    _videoController = null;
    _chapters.dispose();
    _timeline.dispose();
    _bufferStatus.dispose();
    _telemetry.dispose();
    _playing.dispose();
    _errorPrimaryFocusNode.dispose();
    _errorScopeNode.dispose();
    _osdPrimaryFocusNode.dispose();
    _osdAspectFocusNode.dispose();
    _keyboardFocusNode.dispose();
    _restoreMobileOrientation();
    if (_isDesktop && _enteredDesktopFullscreen) {
      try {
        final win = WindowManager.instance.getCurrent();
        if (win != null && win.isFullScreen) {
          win.isFullScreen = false;
        }
      } catch (_) {
        // Ignore on exit.
      }
    }
    super.dispose();
    // Let Video finish detaching its surface before touching the native handle.
    if (player != null) {
      unawaited(Future<void>.microtask(_releasePlayerOnce));
    }
  }

  /// Exit-path teardown: mark disposing, cancel Dart stream
  /// subscriptions (property observers) first, then stop+dispose.
  /// Idempotent and shared with normal page disposal.
  Future<void> _shutdownPlayerForExit() {
    _isDisposing = true;
    ++_loadSeq;
    _progressSaveTimer?.cancel();
    _statsTimer?.cancel();
    return _releasePlayerOnce();
  }

  Future<void> _releasePlayerOnce() {
    return _playerReleaseFuture ??= _releasePlayer();
  }

  Future<void> _releasePlayer() async {
    final player = _player;
    _player = null;
    // Unsubscribe before touching native mpv so no property-change
    // callback can land after dispose starts.
    final subs = List.of(_subs);
    _subs.clear();
    await Future.wait([
      for (final sub in subs) sub.cancel().catchError((Object _) {}),
    ]).timeout(const Duration(seconds: 1), onTimeout: () => []);
    if (_isApple && !widget.testDisableNativePlayer) {
      _nativeEdrChannel.setMethodCallHandler(null);
      try {
        await _disposeNativeEdrPlayer().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
    if (player == null) return;
    try {
      await _mpvTuningFuture?.timeout(const Duration(seconds: 1));
    } catch (e) {
      debugPrint('[PlayerPage] tuning shutdown: ${e.runtimeType}');
    }
    try {
      await _doviSyncQueue.timeout(const Duration(seconds: 1));
    } catch (e) {
      debugPrint('[PlayerPage] Dolby shutdown: ${e.runtimeType}');
    }
    try {
      await player.stop().timeout(const Duration(seconds: 2));
    } catch (e) {
      debugPrint('[PlayerPage] stop failed: ${e.runtimeType}');
    }
    try {
      await player.dispose().timeout(const Duration(seconds: 2));
    } catch (e) {
      debugPrint('[PlayerPage] dispose failed: ${e.runtimeType}');
    }
    final shader = _tempDoviShaderFile;
    if (shader != null) _deleteShader(shader);
  }

  void _deleteShader(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException catch (e) {
      debugPrint('[PlayerPage] shader cleanup failed: ${e.runtimeType}');
    }
  }

  // ---------------------------------------------------------------------------
  // Media Loading & Progress Persistence
  // ---------------------------------------------------------------------------

  PlaySource? get _currentSource {
    final vod = widget.vod;
    if (vod.playSources.isEmpty) return null;
    final safeIdx = _routeIndex.clamp(0, vod.playSources.length - 1);
    return vod.playSources[safeIdx];
  }

  PlayEpisode? get _currentEpisode {
    final src = _currentSource;
    if (src == null || src.episodes.isEmpty) return null;
    final safeIdx = _episodeIndex.clamp(0, src.episodes.length - 1);
    return src.episodes[safeIdx];
  }

  bool get _hasNextEpisode {
    final src = _currentSource;
    if (src == null) return false;
    return _episodeIndex + 1 < src.episodes.length;
  }

  String get _displayTitle {
    final vodTitle = TitleCleaner.cleanTitle(widget.vod.title);
    final epName = _currentEpisode?.name ?? '';
    return epName.isNotEmpty ? '$vodTitle · $epName' : vodTitle;
  }

  LocalStreamProxy get _castProxy =>
      widget.sourceManager.panResolver.streamProxy;

  /// v1.3.1: all playback panels pop up centered and narrow
  /// (approved mockup), max ~380 wide, compact, never cut off:
  /// height capped at 86% of the screen and content scrolls inside.
  Future<T?> _showPlayerPanel<T>({
    required BuildContext context,
    required WidgetBuilder builder,
  }) {
    return showGeneralDialog<T>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭',
      barrierColor: Colors.black54,
      transitionDuration: const Duration(milliseconds: 220),
      transitionBuilder: (ctx, anim, _, child) => FadeTransition(
        opacity: anim,
        child: ScaleTransition(
          scale: Tween<double>(
            begin: 0.92,
            end: 1,
          ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
          child: child,
        ),
      ),
      pageBuilder: (ctx, _, _) {
        final size = MediaQuery.sizeOf(ctx);
        return SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 380,
                maxHeight: size.height * 0.86,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                // v1.3.5: player panels share the obsidian glass shell.
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xF714171F), Color(0xFA0A0B0E)],
                    ),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.12),
                    ),
                  ),
                  child: Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(18),
                    clipBehavior: Clip.antiAlias,
                    child: builder(ctx),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _pickCastDevice() async {
    if (_isResolving || _isModalSheetOpen || _castDevice != null) return;
    _isModalSheetOpen = true;
    _osdTimer?.cancel();
    final device = await _showPlayerPanel<DlnaDevice>(
      context: context,
      builder: (_) => const DlnaDevicePickerSheet(),
    );
    _isModalSheetOpen = false;
    if (!mounted) return;
    if (device == null || _isResolving) {
      _wakeOsd();
      return;
    }
    _cancelNextEpisodeCountdown();
    _nativeEdrTimeoutTimer?.cancel();
    _statsTimer?.cancel();
    _keyboardFocusNode.requestFocus();
    if (_variants.isNotEmpty) {
      final variant = _variants[_selectedVariantIndex];
      await _castStream(
        device,
        variant.copyWith(
          url: _activeUpstreamStreamUrl ?? variant.url,
          headers: _activeUpstreamStreamHeaders,
        ),
      );
    }
  }

  Future<void> _castStream(DlnaDevice device, StreamVariant variant) async {
    final first = _castDevice == null;
    final seq = first ? ++_loadSeq : _loadSeq;
    final wasPlaying = _isPlaying;
    final mode = DlnaCastService.classifyDeliveryMode(
      streamUrl: variant.url,
      headers: variant.headers,
      useLocalProxy: variant.useLocalProxy,
    );
    final resume = _pendingSeekMs > 0
        ? Duration(milliseconds: _pendingSeekMs)
        : _position;
    _castPoll?.cancel();
    setState(() {
      _castDevice = device;
      _castMode = mode;
      _castBusy = true;
      _castMessage = '正在连接电视…';
      _showOsd = false;
      _isResolving = false;
    });
    bool current() => mounted && seq == _loadSeq && _castDevice == device;
    try {
      if (first) {
        if (_isNativeEdrActive) {
          await _nativeEdrChannel.invokeMethod<void>('pause');
        } else {
          await _player?.pause();
        }
      }
      if (!current()) return;
      var url = variant.url;
      if (mode.requiresForeground) {
        final host = await DlnaCastService.detectLocalLanIpv4ForTarget(
          device.host,
        );
        if (!current()) return;
        if (host == '127.0.0.1') throw const FormatException('没有可用的局域网地址');
        final relay = await _castProxy.startLanRelay(
          lanHost: host,
          existingStreamToken: _activeProxyToken,
          upstreamUrl: url,
          headers: variant.headers,
          fileName: _currentEpisode?.panFileName,
          mirrorUrls: variant.mirrorUrls,
          isVip: variant.isVip,
        );
        url = relay.url.toString();
      } else {
        await _castProxy.stopLanRelay();
      }
      if (!current()) return;
      await _deviceControls.setKeepScreenOn(mode.requiresForeground);
      if (!current()) return;
      final mimeType = LocalStreamProxy.isHlsPlaylistUrl(url)
          ? 'application/vnd.apple.mpegurl'
          : Uri.parse(url).path.toLowerCase().endsWith('.mkv')
          ? 'video/x-matroska'
          : 'video/mp4';
      await _dlna.setAvTransportUri(
        device,
        url,
        title: _displayTitle,
        mimeType: mimeType,
      );
      if (!current()) return;
      await _dlna.play(device);
      if (!current()) return;
      _castPlaying = true;
      _pendingSeekMs = 0;
      _castMessage = '';
      if (resume > const Duration(seconds: 5)) {
        await _seekCast(resume);
      }
      if (!current()) return;
      setState(() => _castBusy = false);
      _castPoll = Timer.periodic(
        const Duration(seconds: 2),
        (timer) => _pollCast(device, timer),
      );
    } on Exception {
      if (!current()) return;
      await _endCast(sendStop: false, resumeLocal: first && wasPlaying);
      if (mounted) _showHudHint('投屏失败，请检查局域网或更换清晰度');
    }
  }

  Future<void> _pollCast(DlnaDevice device, Timer timer) async {
    if (_pollingCast || _isResolving) return;
    _pollingCast = true;
    try {
      final info = await _dlna.getTransportInfo(device);
      if (!timer.isActive) return;
      setState(() {
        _castPlaying = info.state == 'PLAYING' || info.state == 'TRANSITIONING';
        _castMessage = info.state == 'STOPPED' ? '电视已停止播放' : '';
      });
      final progress = await _dlna.getPositionInfo(device);
      if (!timer.isActive || progress.relTime == 'NOT_IMPLEMENTED') return;
      setState(() {
        _position = progress.position;
        if (progress.duration > Duration.zero) _duration = progress.duration;
      });
    } on Exception {
      if (timer.isActive) setState(() => _castMessage = '暂时无法同步电视状态');
    } finally {
      _pollingCast = false;
    }
  }

  Future<void> _castCommand(Future<void> Function(DlnaDevice) action) async {
    final device = _castDevice;
    if (device == null) return;
    try {
      await action(device);
    } on Exception {
      if (mounted && device == _castDevice) {
        setState(() => _castMessage = '电视未响应，请重试或更换线路');
      }
    }
  }

  Future<void> _seekCast(Duration target) => _castCommand((device) async {
    final seq = _loadSeq;
    await _dlna.seek(device, target);
    if (mounted && seq == _loadSeq) setState(() => _position = target);
  });

  Future<void> _endCast({
    bool resumeLocal = false,
    bool sendStop = true,
    bool exiting = false,
  }) async {
    if (_castDevice == null) return;
    _castPoll?.cancel();
    ++_loadSeq;
    setState(() => _castBusy = true);
    if (sendStop) await _castCommand(_dlna.stop);
    if (!mounted) return;
    await _castProxy.stopLanRelay();
    await _deviceControls.setKeepScreenOn(false);
    if (!mounted) return;
    if (exiting) {
      _castDevice = null;
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _castDevice = null;
      _castBusy = false;
      _isResolving = false;
      _playing.value = false;
      _showOsd = true;
    });
    if (_localMediaChanged) {
      if (resumeLocal) await _openLocalAfterCast();
      return;
    }
    _startProxyTelemetry();
    if (sendStop) {
      await _seekToPosition(_position, exact: true);
    }
    if (!mounted) return;
    if (resumeLocal && !_isPlaying) {
      if (_isNativeEdrActive) {
        await _nativeEdrChannel.invokeMethod<void>('play');
      } else {
        await _player?.play();
      }
    }
    if (mounted) _scheduleOsdAutoHide();
  }

  Future<void> _openLocalAfterCast() async {
    _localMediaChanged = false;
    if (_variants.isNotEmpty) {
      _pendingSeekMs = _position.inMilliseconds;
      await _openVariantAt(_selectedVariantIndex, preservePosition: false);
    } else {
      await _loadCurrentMedia();
    }
  }

  void _handleBackButtonPressed() {
    if (_castDevice != null && _castMode.requiresForeground) {
      unawaited(_confirmRelayExit());
      return;
    }
    Navigator.of(context).pop();
  }

  Future<void> _confirmRelayExit() async {
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    final exit = await showDialog<bool>(
      context: context,
      builder: (ctx) => CupoAlertDialog(
        title: const Text('结束局域网中转？'),
        content: const Text('退出本页将中断电视播放。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('保持中转继续'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('结束投屏并退出'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (exit == true) {
      await _endCast(exiting: true);
    }
    _isModalSheetOpen = false;
  }

  Widget _buildCastRemote(DlnaDevice device) {
    final busy = _castBusy || _isResolving;
    return ColoredBox(
      color: CupoColors.canvas,
      child: Column(
        children: [
          _buildTopBar(),
          if (busy) const LinearProgressIndicator(),
          Expanded(
            child: AbsorbPointer(
              absorbing: busy,
              child: DlnaCastRemoteView(
                device: device,
                mode: _castMode,
                title: _displayTitle,
                quality: _qualityLabel,
                isLive: false,
                playing: _castPlaying,
                position: _position,
                duration: _duration,
                message: _isResolving
                    ? _resolvingHint
                    : _errorMessage.isNotEmpty
                    ? '解析失败，请切换线路或剧集'
                    : _castMessage,
                onSeek: _seekCast,
                onToggle: () => _castCommand((d) async {
                  final play = !_castPlaying;
                  await (play ? _dlna.play(d) : _dlna.pause(d));
                  if (mounted && d == _castDevice) {
                    setState(() => _castPlaying = play);
                  }
                }),
                onVolume: (delta) => _castCommand((d) async {
                  final volume = await _dlna.getVolume(d);
                  if (volume != null && mounted && d == _castDevice) {
                    await _dlna.setVolume(d, volume + delta);
                  }
                }),
                onEpisodes: _showEpisodeDrawer,
                onQuality: _canSwitchQualityOrRoute
                    ? _showQualityAndRouteSheet
                    : null,
                onResumeLocal: () => _endCast(resumeLocal: true),
                onStop: _endCast,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// True when a play failure is really "pan cookie not configured
  /// inside the bundle" — the bundle's own message says so
  /// ("还没有配置夸克 Cookie，请先去配置中心登录夸克"). Returns the
  /// human message to show, or null for ordinary failures.
  String? _bundlePanLoginMessage(Object error) {
    final raw = '$error';
    final human = host_pan.bundleErrorMessage(raw);
    final probe = human.isNotEmpty ? human : raw;
    if (!host_pan.isPanLoginError(probe)) return null;
    if (human.isNotEmpty) return human;
    final provider = host_pan.panProviderForError(probe);
    return provider == null
        ? '还没有配置网盘 Cookie，请先去源配置中心登录'
        : '还没有配置${provider.name} Cookie，请先去源配置中心登录';
  }

  void _maybeShowBundleConfigDialog(String message) {
    if (_bundleConfigDialogShown ||
        widget.onOpenBundleConfigCenter == null ||
        !mounted) {
      return;
    }
    _bundleConfigDialogShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || _isDisposing) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => CupoAlertDialog(
          title: const Text('网盘尚未登录'),
          content: Text('$message\n\n前往源配置中心扫码登录后，回来点「重试」即可播放。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('稍后再说'),
            ),
            FilledButton.icon(
              autofocus: true,
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(Icons.settings_input_component_rounded),
              label: const Text('去源配置中心'),
            ),
          ],
        ),
      );
      if (go == true && mounted) {
        widget.onOpenBundleConfigCenter?.call();
      }
    });
  }

  Future<void> _loadCurrentMedia() async {
    if (_isDisposing || !mounted) return;
    _cancelNextEpisodeCountdown();

    if (_castDevice != null) {
      _castPoll?.cancel();
      _localMediaChanged = true;
    }
    _heldSeekMs = null;
    _appliedIntroSkipForEpisode = false;
    _triggeredOutroForEpisode = false;
    _wasCompleted = false;
    _prefetchedNextForCurrentEpisode = false;
    _chapters.value = const [];
    _hwdecBadge = null;
    _mediaBadges = const [];
    _badgeVideoWidth = 0;
    _badgeVideoHeight = 0;
    _badgeFps = 0;
    _badgeBitrateBps = 0;
    _badgeAudioCodec = '';
    _badgeAudioChannels = 0;
    final seq = ++_loadSeq;
    _directLinkRefreshGuard.reset();
    _isRefreshingDirectLink = false;
    final ep = _currentEpisode;
    final cached = ep == null
        ? null
        : _nextEpisodePrefetch.takeIfMatches(
            routeIndex: _routeIndex,
            episodeIndex: _episodeIndex,
            episodeUrl: ep.url,
          );
    if (cached == null) _nextEpisodePrefetch.clear();
    if (ep == null) {
      if (_tryAutoSwitchNextVodRoute()) return;
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = '当前线路暂无可播放剧集';
      });
      return;
    }

    _streamErrorSelfHeal.clear();
    setState(() {
      _isResolving = true;
      _errorMessage = '';
      _needsCloudAuth = false;
      _needsBundleConfig = false;
      _bundleConfigDialogShown = false;
      _variants = const [];
      _danmakuItems = const [];
      _activePlayableStream = null;
      _selectedVariantIndex = 0;
      _hasReceivedValidPlayback = false;
      _retriedDirectWithoutProxy = false;
      _autoFallbackStep = 0;
      _bufferedPosition = Duration.zero;
      _bufferingPercent = 0;
      _publishProgress();
      _publishBufferStatus();
      _resolvingHint = ep.panProvider == 'baidu'
          ? '正在解析百度网盘 (会员原画 / 1080P 免限速)...'
          : (ep.isPanLink ? '正在解析 4K 原画直链...' : '正在加载视频流...');
      _qualityLabel = ep.panProvider == 'baidu'
          ? '自动'
          : (ep.isPanLink ? '4K 原画' : '直链');
    });

    await _releaseActiveProxy();
    await _releaseExternalSubtitleProxies();
    _externalSubtitles = const [];
    _userDisabledSubtitles = _preferredSubtitleLang == 'off';
    _userPreferredSubtitleKey = null;
    _activeSubtitleTrackId = null;
    if (_isDisposing || !mounted || seq != _loadSeq) return;

    try {
      final stream =
          cached ??
          await widget.sourceManager.resolveEpisodeStream(
            ep,
            siteKey: widget.vod.siteKey,
            playFlag: _currentSource?.name,
          );
      if (_isDisposing || !mounted || seq != _loadSeq) return;

      final variants = stream.variants.isNotEmpty
          ? stream.variants
          : [
              StreamVariant(
                label: stream.qualityLabel.isNotEmpty
                    ? stream.qualityLabel
                    : '直链',
                url: stream.url,
                headers: stream.headers,
                useLocalProxy: stream.useLocalProxy,
                mirrorUrls: stream.mirrorUrls,
                isVip: stream.isVip,
              ),
            ];
      _hasAutoSwitchedThrottledStream = false;
      _externalSubtitles = stream.subtitles;
      _throttleGuard.reset();

      _activePlayableStream = stream;
      setState(() {
        _variants = variants;
        _selectedVariantIndex = 0;
      });
      unawaited(_loadDanmakuForCurrent(stream));

      await _openVariantAt(0, seq: seq, preservePosition: false);
    } on PanAuthRequiredException catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _needsCloudAuth = true;
        _errorMessage = e.message;
        _showOsd = true;
      });
    } catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final panLoginMessage = _bundlePanLoginMessage(e);
      // A missing pan cookie fails on every route of this bundle;
      // auto-switching routes would just repeat the same error.
      if ((panLoginMessage == null || '$e'.contains('解析失败')) &&
          _tryAutoSwitchNextVodRoute()) {
        return;
      }
      final providerLabel = switch (ep.panProvider) {
        'quark' => '夸克网盘',
        'uc' => 'UC 网盘',
        'baidu' => '百度网盘',
        _ => '视频源',
      };
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _needsBundleConfig = panLoginMessage != null;
        _errorMessage =
            panLoginMessage ??
            PanResolver.formatErrorMessage(e, providerName: providerLabel);
        _showOsd = true;
      });
      if (panLoginMessage != null) {
        _maybeShowBundleConfigDialog(panLoginMessage);
      }
    }
  }

  void _onDanmakuSettingsChanged() {
    if (mounted && !_isDisposing) setState(() {});
  }

  /// Returns loaded count, or -1 on failure (sheet stays open).
  Future<int> _loadDanmakuForCurrent(
    PlayableStream stream, {
    bool manual = false,
    String? titleOverride,
    int? episodeOverride,
    int attempt = 0,
  }) async {
    final seq = ++_danmakuLoadSeq;
    final settings = storage.danmakuSettings;
    if (!settings.enabled) {
      if (mounted && seq == _danmakuLoadSeq) {
        setState(() {
          _danmakuItems = const [];
        });
      }
      return 0;
    }
    final ep = _currentEpisode;
    String danmuSearchUrl = '';
    for (final site in widget.sourceManager.sites) {
      if (site.key == widget.vod.siteKey && site.danmuSearchUrl.isNotEmpty) {
        danmuSearchUrl = site.danmuSearchUrl;
        break;
      }
    }
    if (danmuSearchUrl.isEmpty) {
      for (final site in widget.sourceManager.sites) {
        if (site.danmuSearchUrl.isNotEmpty) {
          danmuSearchUrl = site.danmuSearchUrl;
          break;
        }
      }
    }
    // v1.4.13: config did not advertise danmuSearchUrl on any
    // site — derive the bundle's built-in danmu page from the
    // running bundle instead of giving up on cat-source danmaku.
    if (danmuSearchUrl.isEmpty) {
      try {
        danmuSearchUrl = await widget.sourceManager.bundleDanmuSearchUrl();
      } catch (_) {
        danmuSearchUrl = '';
      }
      if (!mounted || _isDisposing || seq != _danmakuLoadSeq) return -1;
    }
    // Bundle config advertises danmuSearchUrl on its nominal loopback
    // port; the running bundle listens on a fresh random port.
    // activeBundleUrl is the index.js URL (no port), so the old
    // rewrite never fired and auto-danmaku hit a dead port, forcing
    // manual search. Resolve against the running bundle instead.
    if (danmuSearchUrl.isNotEmpty) {
      try {
        danmuSearchUrl = await widget.sourceManager.resolveBundleLoopbackUrl(
          danmuSearchUrl,
        );
      } catch (_) {
        // Keep the advertised URL; loader retries transient failures.
        // (This await used to sit outside the try, so one throw killed
        // auto-danmaku for the whole episode with no retry.)
      }
      if (!mounted || _isDisposing || seq != _danmakuLoadSeq) return -1;
    }
    try {
      final result = await DanmakuLoader().loadForPlayback(
        context: DanmakuRequestContext.fromEpisodeIndex(
          // Retry attempts vary the search title (cleaned -> raw ->
          // season/year stripped): danmu APIs index titles
          // differently, and one exact form missing made auto-load
          // work for some shows and never for others.
          title: (titleOverride != null && titleOverride.trim().isNotEmpty)
              ? titleOverride.trim()
              : switch (attempt) {
                  0 => TitleCleaner.cleanTitle(widget.vod.title),
                  1 => widget.vod.title.trim(),
                  _ => DanmakuMatcher.normalizeTitle(widget.vod.title),
                },
          episodeName: episodeOverride == null
              ? (ep?.name ?? '')
              : '第$episodeOverride集',
          // Single-episode movie with unnumbered name （正片/HD):
          // do not invent episode=1, which misses movie danmaku.
          episodeIndex: episodeOverride != null
              ? episodeOverride - 1
              : ((_currentSource?.episodes.length ?? 0) <= 1 &&
                    DanmakuMatcher.extractEpisodeNumber(ep?.name ?? '') == null)
              ? null
              : _episodeIndex,
          id: widget.vod.id,
          siteKey: widget.vod.siteKey,
          flag: _currentSource?.name ?? ep?.playFlag ?? '',
        ),
        settings: settings,
        playPayload: stream.danmakuUrl.isEmpty
            ? null
            : {
                'extra': {
                  'danmaku': stream.danmakuUrl,
                  if (stream.danmakuHeaders.isNotEmpty)
                    'danmakuHeaders': stream.danmakuHeaders,
                },
              },
        danmuSearchUrl: danmuSearchUrl,
        pendingDanmuUrl: PlaybackRegistry.instance.pendingDanmuUrl,
        // null => all enabled custom APIs (legacy single field used to
        // shadow the multi-API list and starve auto-load).
        customApiUrl: null,
        baseUrl: widget.sourceManager.activeBundleUrl,
        headers: stream.danmakuHeaders,
        // 自动加载关闭时只有手动点弹幕按钮才加载。
        manual: manual,
      );
      if (!mounted || _isDisposing || seq != _danmakuLoadSeq) return -1;
      if (result.items.isEmpty && !manual && attempt < 3) {
        // Enabled danmaku must appear without manual search. One
        // 1.5s retry was not enough when the bundle/danmu API was
        // cold or the first title form missed: back off 1.5/4/9s
        // with title variants (see context above), cancellable on
        // dispose / episode change via the seq guard.
        await _danmakuBackoff(attempt);
        if (!mounted || _isDisposing || seq != _danmakuLoadSeq) return -1;
        return await _loadDanmakuForCurrent(
          stream,
          titleOverride: titleOverride,
          episodeOverride: episodeOverride,
          attempt: attempt + 1,
        );
      }
      // Consume the pushed danmu URL so the next episode does not
      // reuse this episode's danmaku.
      PlaybackRegistry.instance.pushDanmu('');
      setState(() {
        _danmakuItems = result.items;
      });
      if (result.items.isNotEmpty) {
        _showHudHint('弹幕已加载 ${result.items.length} 条');
      }
      return result.items.length;
    } catch (_) {
      // Danmaku is best-effort: never disturb playback. Auto-load
      // retries transient errors with the same backoff instead of
      // giving up for the whole episode.
      if (!mounted || _isDisposing || seq != _danmakuLoadSeq) return -1;
      if (!manual && attempt < 3) {
        await _danmakuBackoff(attempt);
        if (!mounted || _isDisposing || seq != _danmakuLoadSeq) return -1;
        return await _loadDanmakuForCurrent(
          stream,
          titleOverride: titleOverride,
          episodeOverride: episodeOverride,
          attempt: attempt + 1,
        );
      }
      setState(() {
        _danmakuItems = const [];
      });
      return -1;
    }
  }

  Future<void> _danmakuBackoff(int attempt) async {
    const delays = [1500, 4000, 9000];
    _danmakuRetryTimer?.cancel();
    final wait = Completer<void>();
    _danmakuRetryWait = wait;
    _danmakuRetryTimer = Timer(
      Duration(milliseconds: delays[attempt.clamp(0, delays.length - 1)]),
      () {
        if (!wait.isCompleted) wait.complete();
      },
    );
    await wait.future;
  }

  /// 硬解/软解选择 (v1.2.7): the top-bar 硬解 label used to be
  /// dead text. Selecting writes the same storage flag as the
  /// settings switch and applies mpv `hwdec` live.
  Future<void> _showHwdecSheet() async {
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    try {
      await _showPlayerPanel<void>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '解码方式',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  '切换立即生效；个别片源软解更稳，硬解更省电',
                  style: TextStyle(
                    color: CupoColors.textSecondary,
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(height: 12),
                for (final hard in [true, false])
                  ListTile(
                    key: ValueKey(
                      hard ? 'player_hwdec_hard' : 'player_hwdec_soft',
                    ),
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      hard
                          ? Icons.memory_rounded
                          : Icons.precision_manufacturing_rounded,
                      color: CupoColors.red,
                    ),
                    title: Text(
                      hard ? '硬解' : '软解',
                      style: const TextStyle(color: CupoColors.textPrimary),
                    ),
                    subtitle: Text(
                      hard ? 'GPU 硬件解码（VideoToolbox / MediaCodec）' : 'CPU 软件解码',
                      style: const TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    trailing: storage.hardwareDecode == hard
                        ? const Icon(Icons.check_rounded, color: CupoColors.red)
                        : null,
                    onTap: () async {
                      Navigator.of(ctx).pop();
                      await _applyHardwareDecode(hard);
                    },
                  ),
              ],
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
    }
  }

  Future<void> _applyHardwareDecode(bool hard) async {
    await storage.setHardwareDecode(hard);
    if (!mounted || _isDisposing) return;
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      await _setMpvProperty(
        platform,
        'hwdec',
        hard ? _hwdecValue(storage) : 'no',
      );
    }
    if (!mounted) return;
    setState(() => _hwdecBadge = hard ? '硬解' : '软解');
    _showHudHint(hard ? '已切换硬解' : '已切换软解');
    _wakeOsd();
  }

  Future<bool> _openInExoPlayer(String url, Map<String, String> headers) async {
    await _disposeExoPlayer();
    await _player?.pause();
    final controller = exo.VideoPlayerController.networkUrl(
      Uri.parse(url),
      httpHeaders: headers,
      videoPlayerOptions: exo.VideoPlayerOptions(mixWithOthers: false),
    );
    _exoController = controller;
    controller.addListener(_onExoValueChanged);
    try {
      await controller.initialize();
      if (_isDisposing || !mounted) return false;
      await controller.setVolume((_volume / 100).clamp(0.0, 1.0));
      await controller.setPlaybackSpeed(_speed);
      if (_pendingSeekMs > 0) {
        await controller.seekTo(Duration(milliseconds: _pendingSeekMs));
        _pendingSeekMs = 0;
      }
      await controller.play();
      if (mounted) setState(() {});
      return true;
    } catch (e) {
      debugPrint('[PlayerPage] ExoPlayer open failed: ${e.runtimeType}');
      await _disposeExoPlayer();
      return false;
    }
  }

  void _onExoValueChanged() {
    final c = _exoController;
    if (c == null || _isDisposing || !mounted) return;
    final v = c.value;
    _position = v.position;
    if (v.duration > Duration.zero) _duration = v.duration;
    if (v.buffered.isNotEmpty) _bufferedPosition = v.buffered.last.end;
    _isBuffering = v.isBuffering;
    if (_playing.value != v.isPlaying) _playing.value = v.isPlaying;
    _publishProgress();
    _publishBufferStatus();
    if (v.hasError && _errorMessage.isEmpty) {
      setState(() {
        _errorMessage = 'ExoPlayer 播放失败，可在内核选择里切回 MPV';
        _showOsd = true;
      });
    }
  }

  Future<void> _disposeExoPlayer() async {
    final c = _exoController;
    _exoController = null;
    if (c == null) return;
    c.removeListener(_onExoValueChanged);
    try {
      await c.pause();
      await c.dispose();
    } catch (_) {}
  }

  Future<void> _switchKernel(String kernel) async {
    if (kernel == 'ae' && !_aeSupported) {
      _showHudHint('当前系统不支持 AetherEngine，已回退 MPV');
      kernel = 'mpv';
    }
    if (_kernel == kernel) return;
    final resumeMs = _position.inMilliseconds;
    setState(() => _kernel = kernel);
    await widget.sourceManager.storage.setPlayerKernel(kernel);
    if (kernel != 'exoplayer') await _disposeExoPlayer();
    if (resumeMs > 1500) _pendingSeekMs = resumeMs;
    _showHudHint(
      kernel == 'exoplayer'
          ? '播放内核：ExoPlayer'
          : kernel == 'ae'
          ? '播放内核：AetherEngine（苹果原生路径）'
          : '播放内核：MPV',
    );
    await _loadCurrentMedia();
  }

  /// 播放内核选择 (v1.2.7): MPV (media_kit/libmpv) is the live
  /// kernel; Apple native EDR is selectable on Apple platforms for
  /// supported DoVi content; AetherEngine is conditionally
  /// selectable on iOS 17.4+ / macOS 14.4+, older systems fall
  /// back to libmpv (minimum OS never raised).
  Future<void> _showKernelSheet() async {
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    try {
      await _showPlayerPanel<void>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '播放内核',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                ListTile(
                  key: const ValueKey('player_kernel_mpv'),
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(
                    Icons.play_circle_rounded,
                    color: CupoColors.red,
                  ),
                  title: const Text(
                    'MPV（media_kit / libmpv）',
                    style: TextStyle(color: CupoColors.textPrimary),
                  ),
                  subtitle: const Text(
                    '当前内核，全格式硬解/软解、弹幕与字幕',
                    style: TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                  trailing:
                      _kernel == 'mpv' &&
                          _doviPref != DoviEnginePreference.nativeEdr
                      ? const Icon(Icons.check_rounded, color: CupoColors.red)
                      : null,
                  onTap: () {
                    Navigator.of(ctx).pop();
                    if (_doviPref == DoviEnginePreference.nativeEdr) {
                      setState(() => _doviPref = DoviEnginePreference.off);
                      _scheduleDoviSync();
                    }
                    unawaited(_switchKernel('mpv'));
                  },
                ),
                if (Platform.isAndroid)
                  ListTile(
                    key: const ValueKey('player_kernel_exoplayer'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.smart_display_rounded,
                      color: CupoColors.red,
                    ),
                    title: const Text(
                      'ExoPlayer（Media3）',
                      style: TextStyle(color: CupoColors.textPrimary),
                    ),
                    subtitle: const Text(
                      '安卓系统硬解内核，与 MPV 双内核切换，失败自动回退 MPV',
                      style: TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    trailing: _kernel == 'exoplayer'
                        ? const Icon(Icons.check_rounded, color: CupoColors.red)
                        : null,
                    onTap: () {
                      Navigator.of(ctx).pop();
                      unawaited(_switchKernel('exoplayer'));
                    },
                  ),
                if (_isApple)
                  ListTile(
                    key: const ValueKey('player_kernel_edr'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.hdr_on_rounded,
                      color: CupoColors.red,
                    ),
                    title: const Text(
                      '苹果原生 EDR（AVPlayer）',
                      style: TextStyle(color: CupoColors.textPrimary),
                    ),
                    subtitle: const Text(
                      '杜比视界 P5 等支持内容走原生 1600nit EDR，其余回 MPV',
                      style: TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    trailing: _doviPref == DoviEnginePreference.nativeEdr
                        ? const Icon(Icons.check_rounded, color: CupoColors.red)
                        : null,
                    onTap: () {
                      Navigator.of(ctx).pop();
                      setState(
                        () => _doviPref = DoviEnginePreference.nativeEdr,
                      );
                      _scheduleDoviSync();
                      _showHudHint('播放内核：苹果原生 EDR（支持内容）');
                    },
                  ),
                if (_isApple)
                  ListTile(
                    key: const ValueKey('player_kernel_ae'),
                    contentPadding: EdgeInsets.zero,
                    enabled: _aeSupported,
                    leading: Icon(
                      Icons.auto_awesome_rounded,
                      color: _aeSupported
                          ? CupoColors.red
                          : CupoColors.textMuted,
                    ),
                    title: Text(
                      'AetherEngine（ae）',
                      style: TextStyle(
                        color: _aeSupported
                            ? CupoColors.textPrimary
                            : CupoColors.textMuted,
                      ),
                    ),
                    subtitle: Text(
                      _aeSupported
                          ? '当前系统可用（iOS 17.4 / macOS 14.4+），苹果原生路径播放，不兼容内容自动回退 MPV'
                          : '当前系统过旧无 AE（需 iOS 17.4 / macOS 14.4+），已自动回退 libmpv，不抬高最低系统',
                      style: const TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                    trailing: _kernel == 'ae'
                        ? const Icon(Icons.check_rounded, color: CupoColors.red)
                        : null,
                    onTap: _aeSupported
                        ? () {
                            Navigator.of(ctx).pop();
                            // AE switch is decoupled from Dolby color
                            // correction: it stays whatever the user
                            // set manually (default off).
                            unawaited(_switchKernel('ae'));
                          }
                        : null,
                  ),
              ],
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
    }
  }

  Future<String> _resolveDanmuSearchUrl() async {
    final sites = widget.sourceManager.sites;
    var danmuSearchUrl = '';
    for (final site in sites) {
      if (site.key == widget.vod.siteKey &&
          site.danmuSearchUrl.trim().isNotEmpty) {
        danmuSearchUrl = site.danmuSearchUrl.trim();
        break;
      }
    }
    if (danmuSearchUrl.isEmpty) {
      for (final site in sites) {
        if (site.danmuSearchUrl.trim().isNotEmpty) {
          danmuSearchUrl = site.danmuSearchUrl.trim();
          break;
        }
      }
    }
    if (danmuSearchUrl.isEmpty) {
      final bundle = widget.sourceManager.activeBundleUrl ?? '';
      if (bundle.isNotEmpty) danmuSearchUrl = '$bundle/website/danmu/fe';
    }
    return danmuSearchUrl;
  }

  Future<List<DanmakuCandidate>> _searchDanmakuCandidates(String title) async {
    final stream = _activePlayableStream;
    if (stream == null) return const [];
    final settings = widget.sourceManager.storage.danmakuSettings;
    if (!settings.enabled) {
      await widget.sourceManager.storage.setDanmakuSettings(
        settings.copyWith(enabled: true),
      );
    }
    return DanmakuLoader().searchCandidates(
      context: DanmakuRequestContext.fromEpisodeIndex(
        title: title,
        episodeName: '',
        episodeIndex: null,
        id: widget.vod.id,
        siteKey: widget.vod.siteKey,
        flag: _currentSource?.name ?? '',
      ),
      settings: widget.sourceManager.storage.danmakuSettings,
      danmuSearchUrl: await _resolveDanmuSearchUrl(),
      baseUrl: widget.sourceManager.activeBundleUrl,
      headers: stream.danmakuHeaders,
    );
  }

  Future<int> _loadDanmakuCandidate(DanmakuCandidate candidate) async {
    final result = await DanmakuLoader().loadCandidate(
      candidate,
      context: DanmakuRequestContext.fromEpisodeIndex(
        title: candidate.title,
        episodeName: candidate.episodeName,
        episodeIndex: candidate.episodeNumber == null
            ? null
            : candidate.episodeNumber! - 1,
        id: widget.vod.id,
        siteKey: widget.vod.siteKey,
        flag: _currentSource?.name ?? '',
      ),
      settings: widget.sourceManager.storage.danmakuSettings,
    );
    if (!mounted) return 0;
    setState(() {
      _danmakuItems = result.items;
    });
    if (result.items.isNotEmpty) _showHudHint('弹幕已加载 ${result.items.length} 条');
    return result.items.length;
  }

  Future<void> _openDanmuSearchPage() async {
    final kw = _danmakuSearchTitleController.text.trim();
    final picked = await Navigator.of(context).push<DanmakuCandidate>(
      MaterialPageRoute(
        builder: (_) => _DanmuSearchPage(
          initialKeyword: kw.isEmpty ? widget.vod.title : kw,
          currentEpisode: _episodeIndex + 1,
          onSearch: _searchDanmakuCandidates,
        ),
      ),
    );
    if (picked == null || !mounted) return;
    final count = await _loadDanmakuCandidate(picked);
    if (!mounted) return;
    _showHudHint(count > 0 ? '弹幕已加载 $count 条' : '弹幕加载失败');
  }

  Future<void> _showDanmakuSettingsSheet() async {
    final storage = widget.sourceManager.storage;
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    // v1.4.10: manual danmaku search box shows the current title
    // automatically (was empty with only a hint). Refresh when the
    // box is empty or still holds the previous auto-filled title;
    // a title the user typed themselves is kept.
    final currentTitle = TitleCleaner.cleanTitle(widget.vod.title);
    if (_danmakuSearchTitleController.text.trim().isEmpty ||
        _danmakuSearchTitleController.text == _lastAutoDanmakuSearchTitle) {
      _danmakuSearchTitleController.text = currentTitle;
      _danmakuSearchTitleController.selection = TextSelection.collapsed(
        offset: currentTitle.length,
      );
    }
    _lastAutoDanmakuSearchTitle = currentTitle;
    try {
      await _showPlayerPanel<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setSheetState) {
            final s = storage.danmakuSettings;
            Future<void> apply(DanmakuSettings next) async {
              await storage.setDanmakuSettings(next);
              if (!mounted) return;
              // Sheet may already be closing; setState on a disposed
              // StatefulBuilder throws and greys the whole window.
              if (ctx.mounted) setSheetState(() {});
              setState(() {});
              if (next.enabled && _danmakuItems.isEmpty) {
                final stream = _activePlayableStream;
                if (stream != null) {
                  unawaited(_loadDanmakuForCurrent(stream));
                }
              }
            }

            Widget sliderRow(
              String label,
              String value,
              double v,
              double min,
              double max,
              int divisions,
              ValueChanged<double> onChanged,
            ) => Row(
              children: [
                SizedBox(
                  width: 64,
                  child: Text(
                    label,
                    style: const TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 13,
                    ),
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: v.clamp(min, max),
                    min: min,
                    max: max,
                    divisions: divisions,
                    activeColor: CupoColors.red,
                    onChanged: onChanged,
                  ),
                ),
                SizedBox(
                  width: 52,
                  child: Text(
                    value,
                    textAlign: TextAlign.end,
                    style: const TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            );
            return SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            '弹幕设置',
                            style: TextStyle(
                              color: CupoColors.textPrimary,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        Text(
                          _danmakuItems.isEmpty
                              ? '未加载'
                              : '已加载 ${_danmakuItems.length} 条',
                          style: const TextStyle(
                            color: CupoColors.textMuted,
                            fontSize: 12,
                          ),
                        ),
                        IconButton(
                          tooltip: '关闭',
                          onPressed: () => Navigator.of(ctx).pop(),
                          icon: const Icon(
                            Icons.close_rounded,
                            color: CupoColors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        '显示弹幕',
                        style: TextStyle(
                          color: CupoColors.textPrimary,
                          fontSize: 14,
                        ),
                      ),
                      value: s.enabled,
                      onChanged: (v) =>
                          unawaited(apply(s.copyWith(enabled: v))),
                    ),
                    sliderRow(
                      '字号',
                      s.fontSize.toStringAsFixed(0),
                      s.fontSize,
                      12,
                      24,
                      12,
                      (v) => unawaited(apply(s.copyWith(fontSize: v))),
                    ),
                    sliderRow(
                      '透明度',
                      '${(s.opacity * 100).round()}%',
                      s.opacity,
                      0.2,
                      1,
                      16,
                      (v) => unawaited(apply(s.copyWith(opacity: v))),
                    ),
                    sliderRow(
                      '速度',
                      '${s.speed.toStringAsFixed(1)}x',
                      s.speed,
                      0.5,
                      2,
                      15,
                      (v) => unawaited(apply(s.copyWith(speed: v))),
                    ),
                    sliderRow(
                      '行数',
                      s.maxLines == 0 ? '自动' : '${s.maxLines}',
                      s.maxLines.toDouble(),
                      0,
                      12,
                      12,
                      (v) => unawaited(apply(s.copyWith(maxLines: v.round()))),
                    ),
                    sliderRow(
                      '同屏上限',
                      '${s.maxOnScreen}',
                      s.maxOnScreen.toDouble(),
                      10,
                      40,
                      6,
                      (v) =>
                          unawaited(apply(s.copyWith(maxOnScreen: v.round()))),
                    ),
                    const SizedBox(height: 8),
                    sliderRow(
                      '显示区域',
                      '${s.effectiveAreaPercent}%',
                      s.effectiveAreaPercent.toDouble(),
                      10,
                      100,
                      90,
                      (v) => apply(s.copyWith(areaPercent: v.round())),
                    ),
                    const SizedBox(height: 16),
                    const Divider(color: Colors.white12, height: 1),
                    ListTile(
                      key: const ValueKey('danmaku_manual_search_entry'),
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(
                        Icons.search_rounded,
                        color: Colors.white70,
                      ),
                      title: const Text(
                        '手动搜弹幕',
                        style: TextStyle(color: Colors.white, fontSize: 15),
                      ),
                      subtitle: const Text(
                        '独立页按平台分组选集',
                        style: TextStyle(color: Colors.white54, fontSize: 12),
                      ),
                      trailing: const Icon(
                        Icons.chevron_right_rounded,
                        color: Colors.white54,
                      ),
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _openDanmuSearchPage();
                      },
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      );
    } finally {
      _isModalSheetOpen = false;
    }
  }

  Future<void> _openVariantAt(
    int index, {
    int? seq,
    bool preservePosition = true,
    bool forceBypassProxy = false,
    bool isAutoFallback = false,
  }) async {
    if (_isDisposing || !mounted) return;
    if (index < 0 || index >= _variants.length) return;
    _cancelNextEpisodeCountdown();
    _chapters.value = const [];
    _hwdecBadge = null;
    _mediaBadges = const [];
    _badgeVideoWidth = 0;
    _badgeVideoHeight = 0;
    _badgeFps = 0;
    _badgeBitrateBps = 0;
    _badgeAudioCodec = '';
    _badgeAudioChannels = 0;
    final activeSeq = seq ?? ++_loadSeq;
    _statsTimer?.cancel();
    final variant = _variants[index];
    _castPoll?.cancel();
    _localMediaChanged = _castDevice != null;

    if (!isAutoFallback) {
      _retriedDirectWithoutProxy = false;
      _autoFallbackStep = 0;
    }
    _hasReceivedValidPlayback = false;
    _nativeEdrFailed = false;
    _doviContainer = null;
    _doviContainerProfile = null;
    _mpvColorMatrix = null;
    _mpvColorLevels = null;
    _mpvPrimaries = null;
    _mpvGamma = null;
    _mpvPixelFormat = null;
    _mpvHwPixelFormat = null;
    _appliedDoviShaderKey = null;
    await _disposeNativeEdrPlayer();
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    if (preservePosition && _position.inMilliseconds > 2000) {
      _pendingSeekMs = _position.inMilliseconds;
    }

    final shouldUseProxy = variant.useLocalProxy && !forceBypassProxy;
    final proxy = widget.sourceManager.panResolver.streamProxy;

    _streamErrorSelfHeal.clear();
    setState(() {
      _selectedVariantIndex = index;
      _isResolving = true;
      _errorMessage = '';
      _bufferedPosition = Duration.zero;
      _bufferingPercent = 0;
      _publishProgress();
      _publishBufferStatus();
      _activeDoviEngine = ActiveDoviEngine.none;
      _resolvingHint = shouldUseProxy
          ? (LocalStreamProxy.isHlsPlaylistUrl(variant.url)
                ? '正在启动 ${proxy.hlsPrefetchCount} 路并发 HLS 预取缓冲 (${variant.label})...'
                : (variant.isVip == false
                      ? '正在启动 ${proxy.effectiveNonVipConcurrencyFor(variant.url)} 路非会员并发加速 (${variant.label})...'
                      : (variant.mirrorUrls.length > 1
                            ? '正在启动 ${proxy.multiMirrorConcurrency} 路多节点极速缓冲 (${variant.label})...'
                            : '正在启动 ${proxy.maxConcurrency} 路并发缓冲 (${variant.label})...')))
          : (isAutoFallback
                ? '正在自动兼容重连 (${variant.label})...'
                : '正在切换至 ${variant.label}...');
      _qualityLabel = variant.label;
    });

    await _releaseActiveProxy();
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    final ep = _currentEpisode;
    final epFileName = (ep != null && ep.panFileName.isNotEmpty)
        ? ep.panFileName
        : ep?.name;

    if (_castDevice case final device?) {
      _activeUpstreamStreamUrl = variant.url;
      _activeUpstreamStreamHeaders = variant.headers;
      await _castStream(device, variant);
      return;
    }

    final resolver = widget.sourceManager.panResolver;
    final prepared = await resolver.prepareStreamForPlayback(
      url: variant.url,
      headers: variant.headers,
      qualityLabel: variant.label,
      useLocalProxy: shouldUseProxy,
      fileName: epFileName,
      mirrorUrls: variant.mirrorUrls,
      isVip: variant.isVip,
    );

    if (_isDisposing || !mounted || activeSeq != _loadSeq) {
      await resolver.releaseProxyStream(prepared.proxyToken);
      return;
    }

    _activeProxyToken = prepared.proxyToken;
    _startProxyTelemetry();
    _isProxyAccelerated = prepared.isProxied;
    _activeStreamUrl = prepared.url;
    _activeStreamHeaders = prepared.headers;
    _activeUpstreamStreamUrl = variant.url;
    _activeUpstreamStreamHeaders = variant.headers;

    if (_isApple && prepared.isProxied && prepared.proxyToken != null) {
      final probeStats = await widget.sourceManager.panResolver
          .probeProxyStats(prepared.proxyToken)
          .timeout(
            const Duration(seconds: 4),
            onTimeout: () => ProxyStreamStats.empty,
          );
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      _doviContainer = probeStats.container;
      _doviContainerProfile = probeStats.doviProfile;
    }

    setState(() {
      _isResolving = false;
      _publishBufferStatus();
      _qualityLabel = prepared.qualityLabel.isNotEmpty
          ? prepared.qualityLabel
          : '直链';
    });

    final initialEngine = DoviP5Shader.selectEngine(
      _buildDoviDetectionInput(),
      isApple: _isApple,
      preference: _doviPref,
    );
    if (initialEngine == ActiveDoviEngine.nativeAppleEdr) {
      await _openInNativeAppleEdr(positionMs: _pendingSeekMs);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      if (preservePosition) {
        _showHudHint('已切换至 ${variant.label}');
      }
      _persistWatchProgress();
      _scheduleOsdAutoHide();
      return;
    }

    if (_kernel == 'exoplayer' && Platform.isAndroid) {
      final ok = await _openInExoPlayer(prepared.url, prepared.headers);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      if (ok) {
        if (preservePosition) _showHudHint('已切换至 ${variant.label}');
        _persistWatchProgress();
        _scheduleOsdAutoHide();
        return;
      }
      _showHudHint('ExoPlayer 打开失败，已回退 MPV');
    }

    await _mpvTuningFuture;
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    final player = _player;
    if (player != null) {
      _resetSubtitleStateForOpen();
      final openToken = _openMediaToken;
      try {
        await player.open(
          Media(
            prepared.url,
            httpHeaders: prepared.headers.isNotEmpty ? prepared.headers : null,
          ),
        );
      } catch (e) {
        if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
        if (_tryAutoFallbackOnError(e.toString(), fromOpenCatch: true)) return;
        setState(() {
          _isResolving = false;
          _errorMessage = PanResolver.formatErrorMessage(
            e,
            providerName: '视频源',
          );
          _showOsd = true;
        });
        return;
      }
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      await _attachExternalSubtitlesForCurrentOpen(openToken);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      _scheduleDoviSync();
      await player.setRate(_speed);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
    }
    if (preservePosition) {
      _showHudHint('已切换至 ${variant.label}');
    }
    _persistWatchProgress();
    _scheduleOsdAutoHide();
  }

  static bool _shouldForwardStreamHeadersToSubtitle(
    Uri subUri,
    Uri? streamUri,
  ) {
    final subHost = subUri.host.toLowerCase();
    final streamHost = streamUri?.host.toLowerCase() ?? '';
    if (subHost.isEmpty) return false;
    if (streamHost.isNotEmpty && subHost == streamHost) return true;
    if (DohResolver.isDomesticCloudDriveHost(subHost) &&
        streamHost.isNotEmpty &&
        DohResolver.isDomesticCloudDriveHost(streamHost)) {
      bool isQuark(String h) =>
          h.contains('quark.cn') || h.contains('quark.sm.cn');
      bool isUc(String h) => h.contains('uc.cn') || h.contains('ucweb.com');
      bool isBaidu(String h) =>
          h.contains('baidu.com') || h.contains('baidupcs.com');
      return (isQuark(subHost) && isQuark(streamHost)) ||
          (isUc(subHost) && isUc(streamHost)) ||
          (isBaidu(subHost) && isBaidu(streamHost));
    }
    return false;
  }

  static String _preferredSubtitleFileName(
    playback_models.SubtitleTrack subtitle,
    Uri uri,
  ) {
    if (SubtitleSupport.isSubtitleFileName(subtitle.title)) {
      return subtitle.title.trim();
    }
    return uri.pathSegments.isNotEmpty ? uri.pathSegments.last : 'subtitle.srt';
  }

  static String _subtitleStem(String fileName) {
    final trimmed = fileName.trim().toLowerCase();
    final dot = trimmed.lastIndexOf('.');
    return dot > 0 ? trimmed.substring(0, dot) : trimmed;
  }

  static Map<String, String> _mergeExternalSubtitleHeaders(
    playback_models.SubtitleTrack subtitle,
    Uri subUri,
    Uri? streamUri,
    Map<String, String> streamHeaders,
  ) {
    final merged = <String, String>{...subtitle.headers};
    if (_shouldForwardStreamHeadersToSubtitle(subUri, streamUri) &&
        streamHeaders.isNotEmpty) {
      final existingLowerKeys = merged.keys.map((k) => k.toLowerCase()).toSet();
      for (final entry in streamHeaders.entries) {
        if (!existingLowerKeys.contains(entry.key.toLowerCase())) {
          merged[entry.key] = entry.value;
        }
      }
    }
    return merged;
  }

  Future<void> _attachExternalSubtitlesForCurrentOpen(int openToken) async {
    if (_externalSubtitles.isEmpty || _isDisposing || !mounted) return;
    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    final streamUri = Uri.tryParse(
      _activeUpstreamStreamUrl ?? _activeStreamUrl ?? '',
    );
    final streamHeaders = _activeUpstreamStreamHeaders.isNotEmpty
        ? _activeUpstreamStreamHeaders
        : _activeStreamHeaders;

    // Pair VobSub `.idx` tracks with their sibling `.sub` data files so both
    // share one `/sub/<token>/` directory when `mpv` loads `<base>.idx` and
    // fetches `<base>.sub` by relative path.
    final subTracksByStem =
        <String, ({playback_models.SubtitleTrack track, Uri uri})>{};
    final idxCandidates =
        <({playback_models.SubtitleTrack track, Uri uri, String stem})>[];
    for (final subtitle in _externalSubtitles) {
      final subUrl = subtitle.url.trim();
      final uri = Uri.tryParse(subUrl);
      if (subUrl.isEmpty ||
          uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https')) {
        continue;
      }
      final fileName = _preferredSubtitleFileName(subtitle, uri);
      final lowerName = fileName.toLowerCase();
      if (lowerName.endsWith('.sub')) {
        subTracksByStem.putIfAbsent(
          _subtitleStem(fileName),
          () => (track: subtitle, uri: uri),
        );
      } else if (lowerName.endsWith('.idx')) {
        idxCandidates.add((
          track: subtitle,
          uri: uri,
          stem: _subtitleStem(fileName),
        ));
      }
    }

    final companionByIdxUrl =
        <String, ({playback_models.SubtitleTrack track, Uri uri})>{};
    final pairedSubUrls = <String>{};
    for (final idx in idxCandidates) {
      final exact = subTracksByStem[idx.stem];
      if (exact != null) {
        companionByIdxUrl[idx.track.url.trim()] = exact;
        pairedSubUrls.add(exact.track.url.trim());
      } else if (idxCandidates.length == 1 && subTracksByStem.length == 1) {
        final onlySub = subTracksByStem.values.first;
        companionByIdxUrl[idx.track.url.trim()] = onlySub;
        pairedSubUrls.add(onlySub.track.url.trim());
      }
    }

    for (final subtitle in _externalSubtitles) {
      if (_isDisposing || !mounted || openToken != _openMediaToken) return;
      final subUrl = subtitle.url.trim();
      if (subUrl.isEmpty ||
          pairedSubUrls.contains(subUrl) ||
          !_attachedExternalSubUrlsForOpen.add(subUrl)) {
        continue;
      }
      final uri = Uri.tryParse(subUrl);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
        continue;
      }

      var proxiedUrl = _externalSubtitleProxyUrls[subUrl];
      if (proxiedUrl == null) {
        final mergedHeaders = _mergeExternalSubtitleHeaders(
          subtitle,
          uri,
          streamUri,
          streamHeaders,
        );
        final preferredFileName = _preferredSubtitleFileName(subtitle, uri);
        final companion = companionByIdxUrl[subUrl];
        final companionHeaders = companion != null
            ? _mergeExternalSubtitleHeaders(
                companion.track,
                companion.uri,
                streamUri,
                streamHeaders,
              )
            : const <String, String>{};
        try {
          final proxiedUri = await widget.sourceManager.panResolver
              .registerSubtitleProxy(
                upstreamUrl: subUrl,
                headers: mergedHeaders,
                fileName: preferredFileName,
                companionSubUrl: companion?.track.url.trim(),
                companionSubHeaders: companionHeaders,
              );
          proxiedUrl = proxiedUri.toString();
          _externalSubtitleProxyUrls[subUrl] = proxiedUrl;
          final token = LocalStreamProxy.subtitleTokenFromUrl(proxiedUrl);
          if (token != null) _externalSubtitleProxyTokens.add(token);
        } catch (e) {
          debugPrint('[PlayerPage] registerSubtitleProxy failed: $e');
          continue;
        }
      }

      if (_isDisposing || !mounted || openToken != _openMediaToken) return;
      final title = subtitle.title.trim().isNotEmpty
          ? subtitle.title.trim()
          : '外挂字幕';
      final lang = subtitle.language.trim().isNotEmpty
          ? subtitle.language.trim()
          : SubtitleSupport.inferLanguageFromFileName(title);
      _externalSubtitleTitlesForOpen.add(title.toLowerCase());
      try {
        await platform.command([
          'sub-add',
          proxiedUrl,
          'auto',
          title,
          lang.isNotEmpty ? lang : 'auto',
        ]);
      } catch (e) {
        debugPrint('[PlayerPage] sub-add failed for $title: $e');
      }
    }
  }

  void _switchVodRoute(
    int nextRouteIndex, {
    bool isAutoFailover = false,
    int? overrideKeepPosMs,
  }) {
    final vod = widget.vod;
    if (nextRouteIndex < 0 ||
        nextRouteIndex >= vod.playSources.length ||
        nextRouteIndex == _routeIndex) {
      return;
    }
    if (!isAutoFailover) {
      _vodRouteFailover.reset(nextRouteIndex);
      _directLinkRefreshGuard.reset();
      _persistWatchProgress();
    }
    _nextEpisodePrefetch.clear();
    final nextSource = vod.playSources[nextRouteIndex];
    // UZN-style: switching routes keeps the current episode by episode
    // marker (S01E05/第05集), not by raw index — routes differ in extras
    // and ordering, so the same index is often a different episode.
    final nextEpIdx = EpisodePickerHelper.matchEpisodeIndex(
      from: _currentSource?.episodes ?? const [],
      to: nextSource.episodes,
      currentIndex: _episodeIndex,
    );
    final keepPos =
        overrideKeepPosMs ??
        (_position.inMilliseconds > 2000
            ? _position.inMilliseconds
            : _pendingSeekMs);
    setState(() {
      _routeIndex = nextRouteIndex;
      _episodeIndex = nextEpIdx;
      _pendingSeekMs = keepPos;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    _showHudHint(
      isAutoFailover
          ? '当前线路失败，已自动切换至 ${nextSource.name}'
          : '切换线路：${nextSource.name}',
    );
    _loadCurrentMedia();
  }

  bool _tryAutoSwitchNextVodRoute({int? keepPosMs}) {
    if (widget.testDisableAutoRouteFailover) return false;
    final vod = widget.vod;
    if (vod.playSources.length < 2) return false;
    final next = _vodRouteFailover.nextUntriedRoute(
      totalRoutes: vod.playSources.length,
      currentRouteIndex: _routeIndex,
      isEligible: (i) => vod.playSources[i].episodes.isNotEmpty,
    );
    if (next == null) return false;
    _switchVodRoute(next, isAutoFailover: true, overrideKeepPosMs: keepPosMs);
    return true;
  }

  void _playEpisode(int index, {int seekMs = 0}) {
    final src = _currentSource;
    if (src == null || index < 0 || index >= src.episodes.length) return;
    _persistWatchProgress();
    _vodRouteFailover.reset(_routeIndex);
    setState(() {
      _episodeIndex = index;
      _pendingSeekMs = seekMs;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    _loadCurrentMedia();
  }

  Future<void> _persistWatchProgress({bool periodic = false}) async {
    if (!_rememberProgress) return;
    final vod = widget.vod;
    final ep = _currentEpisode;
    if (ep == null) return;
    // Never overwrite valid resume progress with 0 while resolving, errored,
    // before duration is loaded, or before the initial resume seek has executed.
    if (_isResolving ||
        _errorMessage.isNotEmpty ||
        _duration.inMilliseconds <= 0 ||
        _pendingSeekMs > 0) {
      return;
    }
    final posMs = _position.inMilliseconds;
    final durMs = _duration.inMilliseconds;
    final progress = (vod.vodKey, _routeIndex, _episodeIndex, posMs, durMs);
    if (periodic && !_isPlaying && progress == _lastSaved) return;
    await widget.sourceManager.storage.upsertWatchHistory(
      WatchHistoryItem(
        vodKey: vod.vodKey,
        siteKey: vod.siteKey,
        siteName: vod.siteName,
        vodId: vod.id,
        title: TitleCleaner.cleanTitle(vod.title),
        posterUrl: vod.posterUrl,
        episodeName: ep.name,
        episodeIndex: _episodeIndex,
        routeIndex: _routeIndex,
        positionMs: posMs,
        durationMs: durMs,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    _lastSaved = progress;
  }

  // ---------------------------------------------------------------------------
  // OSD, Gestures & Keyboard Shortcuts
  // ---------------------------------------------------------------------------

  void _wakeOsd() {
    if (_isScreenLocked || _castDevice != null) return;
    if (!_showOsd) {
      setState(() => _showOsd = true);
    }
    _scheduleOsdAutoHide();
  }

  void _toggleOsd({bool focusOsdOnOpen = false}) {
    final nextVisible = !_showOsd;
    setState(() => _showOsd = nextVisible);
    if (nextVisible) {
      _scheduleOsdAutoHide();
      if (focusOsdOnOpen) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_showOsd) return;
          if (_osdAspectFocusNode.canRequestFocus) {
            _osdAspectFocusNode.requestFocus();
          }
        });
      }
    } else {
      _osdTimer?.cancel();
      if (mounted && _keyboardFocusNode.canRequestFocus) {
        _keyboardFocusNode.requestFocus();
      }
    }
  }

  void _focusVodOsd() {
    if (_showOsd) {
      _osdPrimaryFocusNode.requestFocus();
      _scheduleOsdAutoHide();
      return;
    }
    _wakeOsd();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _showOsd && !_isModalSheetOpen) {
        _osdPrimaryFocusNode.requestFocus();
      }
    });
  }

  void _hideOsdAndRestoreFocus() {
    _osdTimer?.cancel();
    setState(() {
      _showOsd = false;
      _osdChildFocused = false;
    });
    if (mounted && _keyboardFocusNode.canRequestFocus) {
      _keyboardFocusNode.requestFocus();
    }
  }

  void _scheduleOsdAutoHide() {
    _osdTimer?.cancel();
    final delay = _osdChildFocused
        ? const Duration(seconds: 6)
        : const Duration(milliseconds: 3500);
    _osdTimer = Timer(delay, () {
      if (!mounted) return;
      if (_isPlaying && !_isDraggingSlider && _errorMessage.isEmpty) {
        setState(() => _showOsd = false);
        if (_keyboardFocusNode.canRequestFocus) {
          _keyboardFocusNode.requestFocus();
        }
      }
    });
  }

  void _showHudHint(String text) {
    _hudHintTimer?.cancel();
    setState(() => _centerHudHint = text);
    _hudHintTimer = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) setState(() => _centerHudHint = '');
    });
  }

  void _seekRelative(int deltaSeconds) {
    if (_duration.inMilliseconds <= 0) return;
    final nextMs =
        ((_heldSeekMs ?? _position.inMilliseconds) + deltaSeconds * 1000).clamp(
          0,
          _duration.inMilliseconds,
        );
    if (_heldSeekMs != null) _heldSeekMs = nextMs;
    unawaited(_seekToPosition(Duration(milliseconds: nextMs)));
    _showHudHint(deltaSeconds > 0 ? '+${deltaSeconds}s' : '${deltaSeconds}s');
    _wakeOsd();
  }

  void _adjustVolume(double delta) {
    unawaited(_setPlaybackVolume(_volume + delta));
    if (_volume > 0) _lastNonZeroVolume = _volume;
    _showHudHint('音量 ${_volume.round()}%');
    _wakeOsd();
  }

  void _toggleMute() {
    if (_volume > 0.5) {
      _lastNonZeroVolume = _volume;
      unawaited(_setPlaybackVolume(0));
      _showHudHint('已静音');
    } else {
      final restore = _lastNonZeroVolume > 5 ? _lastNonZeroVolume : 80.0;
      unawaited(_setPlaybackVolume(restore));
      _showHudHint('音量 ${restore.round()}%');
    }
    _wakeOsd();
  }

  void _focusErrorPrimaryButton() {
    if (!mounted || _errorMessage.isEmpty) return;
    if (_isModalSheetOpen) return;
    if (_errorPrimaryFocusNode.canRequestFocus) {
      _errorPrimaryFocusNode.requestFocus();
    } else if (_errorScopeNode.canRequestFocus) {
      _errorScopeNode.requestFocus();
    }
  }

  void _restorePlayerRootFocus() {
    if (!mounted || _errorMessage.isNotEmpty) return;
    if (_isModalSheetOpen) return;
    if (_keyboardFocusNode.canRequestFocus) {
      _keyboardFocusNode.requestFocus();
    }
  }

  void _restoreFocusAfterModalClosed() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _isModalSheetOpen) return;
      if (_errorMessage.isNotEmpty) {
        _focusErrorPrimaryButton();
      } else {
        _restorePlayerRootFocus();
      }
    });
  }

  void _syncErrorFocusTransition() {
    final errorVisible = _errorMessage.isNotEmpty;
    if (errorVisible && !_wasErrorVisible) {
      _wasErrorVisible = true;
      _isScreenLocked = false;
      _lockOverlayTimer?.cancel();
      _nextEpisodeCountdownTimer?.cancel();
      _nextEpisodeCountdownSec = 0;
      _osdTimer?.cancel();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _errorMessage.isEmpty) return;
        _focusErrorPrimaryButton();
      });
    } else if (!errorVisible && _wasErrorVisible) {
      _wasErrorVisible = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _restorePlayerRootFocus();
      });
    }
  }

  void _openSourceOrEpisodeMenu() {
    if (_canSwitchQualityOrRoute) {
      unawaited(_showQualityAndRouteSheet());
      return;
    }
    if ((_currentSource?.episodes.length ?? 0) > 1) {
      unawaited(_showEpisodeDrawer());
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    final horizontal =
        key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight;
    if (event is KeyUpEvent && horizontal) {
      _seekAccelerator.reset();
      _heldSeekMs = null;
    }
    final repeat = event is KeyRepeatEvent;
    if (event is! KeyDownEvent && !(repeat && horizontal)) {
      return KeyEventResult.ignored;
    }
    if (_isScreenLocked) return KeyEventResult.handled;
    final errorVisible = _errorMessage.isNotEmpty;
    final isBackKey =
        key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack;
    final isMenuKey = VodRemoteNavigator.isMenuKey(key);
    final isDirectionKey =
        key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.tab;

    // When a modal sheet / drawer is open, never swallow its keys.
    if (_isModalSheetOpen) {
      return KeyEventResult.ignored;
    }

    if (_castDevice != null) {
      if (!isBackKey) return KeyEventResult.ignored;
      _handleBackButtonPressed();
      return KeyEventResult.handled;
    }
    if (repeat && errorVisible) return KeyEventResult.ignored;

    // Error overlay active: NEVER swallow D-Pad navigation,
    // select/enter activation, or menu key. Back still exits cleanly, Menu
    // opens route/channel switcher directly, and directional/select keys
    // operate the error overlay buttons (recovering focus into the card if
    // focus ever lingered on the player root).
    if (errorVisible) {
      if (isBackKey) {
        if (_isDesktop && _isDesktopFullscreen) {
          _toggleDesktopFullscreen();
        } else {
          _handleBackButtonPressed();
        }
        return KeyEventResult.handled;
      }
      if (isMenuKey) {
        _openSourceOrEpisodeMenu();
        return KeyEventResult.handled;
      }
      if (isDirectionKey || isTvActivateKey(key)) {
        if (!_errorScopeNode.hasFocus) {
          _focusErrorPrimaryButton();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      return KeyEventResult.ignored;
    }

    // When OSD is visible and focus is on an OSD control (e.g. TV remote D-pad),
    // allow directional and select/enter keys to operate the focused widget.
    final focusedOnOsdChild =
        _showOsd &&
        FocusManager.instance.primaryFocus != null &&
        FocusManager.instance.primaryFocus != _keyboardFocusNode;

    if (_nextEpisodeCountdownSec > 0) {
      if (isBackKey) {
        _cancelNextEpisodeCountdown();
        return KeyEventResult.handled;
      }
      if (isTvActivateKey(key)) {
        _playEpisode(_episodeIndex + 1);
        return KeyEventResult.handled;
      }
    }

    if (!focusedOnOsdChild && _isDesktop && _handleDesktopShortcut(key)) {
      return KeyEventResult.handled;
    }

    final action = VodRemoteNavigator.routeVodKey(
      key,
      isTvMode: CupoDeviceProfile.isTvMode(context),
      focusedOnOsdChild: focusedOnOsdChild,
      osdVisible: _showOsd,
      isRepeat: repeat,
    );
    switch (action) {
      case VodRemoteAction.focusOsd:
        _focusVodOsd();
      case VodRemoteAction.openEpisodeDrawer:
        if ((_currentSource?.episodes.length ?? 0) > 1 ||
            _chapters.value.isNotEmpty) {
          unawaited(_showEpisodeDrawer());
        } else {
          _focusVodOsd();
        }
      case VodRemoteAction.openMenu:
        _openSourceOrEpisodeMenu();
      case VodRemoteAction.hideOsd:
        _hideOsdAndRestoreFocus();
      case VodRemoteAction.prevEpisode:
      case VodRemoteAction.nextEpisode:
        _playEpisode(
          _episodeIndex + (action == VodRemoteAction.nextEpisode ? 1 : -1),
        );
        _wakeOsd();
      case VodRemoteAction.playPause:
        unawaited(_togglePlayOrPause());
        _showHudHint(_isPlaying ? '暂停' : '播放');
        _wakeOsd();
      case VodRemoteAction.seekLeft:
      case VodRemoteAction.seekRight:
        // Repeats can arrive faster than the decoder reports the previous seek.
        if (!repeat) _heldSeekMs = _position.inMilliseconds;
        final step = _seekAccelerator.nextStepSeconds(
          isRepeat: repeat,
          baseSeconds: _seekSeconds,
        );
        _seekRelative(action == VodRemoteAction.seekLeft ? -step : step);
      case VodRemoteAction.volumeUp:
      case VodRemoteAction.volumeDown:
        _adjustVolume(action == VodRemoteAction.volumeUp ? 10 : -10);
      case VodRemoteAction.back:
        if (_isDesktop && _isDesktopFullscreen) {
          _toggleDesktopFullscreen();
        } else {
          _handleBackButtonPressed();
        }
      case VodRemoteAction.ignored:
        if (focusedOnOsdChild) _scheduleOsdAutoHide();
        if (key == LogicalKeyboardKey.keyF) {
          _toggleDesktopFullscreen();
        } else if (key == LogicalKeyboardKey.keyM) {
          _toggleMute();
        } else {
          return KeyEventResult.ignored;
        }
    }
    return KeyEventResult.handled;
  }

  // ---------------------------------------------------------------------------
  // Track, Speed, Aspect & Drawer Modals
  // ---------------------------------------------------------------------------

  List<AudioTrack> get _audioTracks =>
      _player?.state.tracks.audio
          .where((t) => t.id != 'auto' && t.id != 'no')
          .toList() ??
      const [];

  List<SubtitleTrack> get _subtitleTracks =>
      _player?.state.tracks.subtitle
          .where((t) => t.id != 'auto' && t.id != 'no')
          .toList() ??
      const [];

  void _selectAudioTrackByUser(AudioTrack track) {
    _autoSelectedAudioOpenToken = _openMediaToken;
    unawaited(_player?.setAudioTrack(track));
    final lang = SubtitleSupport.canonicalLanguageTag(
      language: track.language,
      title: track.title,
    );
    if (lang.isNotEmpty && widget.sourceManager.storage.isInitialized) {
      _preferredAudioLang = lang;
      unawaited(widget.sourceManager.storage.setPreferredAudioLang(lang));
    }
  }

  bool _handleDesktopShortcut(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.bracketLeft ||
        key == LogicalKeyboardKey.bracketRight) {
      final up = key == LogicalKeyboardKey.bracketRight;
      final rate = up
          ? _speedOptions.firstWhere(
              (r) => r > _speed,
              orElse: () => _speedOptions.last,
            )
          : _speedOptions.lastWhere(
              (r) => r < _speed,
              orElse: () => _speedOptions.first,
            );
      unawaited(_setPlaybackRate(rate));
      _showHudHint('倍速 ${rate}x');
      return true;
    }
    if (_isNativeEdrActive) return false;
    if (key == LogicalKeyboardKey.keyZ || key == LogicalKeyboardKey.keyX) {
      _setSubtitleDelay(
        _subtitleDelaySec + (key == LogicalKeyboardKey.keyX ? 0.5 : -0.5),
      );
      _showHudHint('字幕延迟 ${_subtitleDelaySec.toStringAsFixed(1)}s');
      return true;
    }
    if (key == LogicalKeyboardKey.keyA) {
      final tracks = _audioTracks;
      if (tracks.isEmpty) {
        _showHudHint('无可用音轨');
      } else {
        final id = _player?.state.track.audio.id;
        final next =
            tracks[(tracks.indexWhere((t) => t.id == id) + 1) % tracks.length];
        _selectAudioTrackByUser(next);
        _showHudHint('音轨 ${_formatAudioTrackLabel(next)}');
      }
      return true;
    }
    if (key == LogicalKeyboardKey.keyS) {
      final tracks = _subtitleTracks;
      if (tracks.isEmpty) {
        _showHudHint('无可用字幕轨');
        return true;
      }
      final id = _userDisabledSubtitles
          ? null
          : _activeSubtitleTrackId ?? _player?.state.track.subtitle.id;
      final next = tracks.indexWhere((t) => t.id == id) + 1;
      if (next == tracks.length) {
        _disableSubtitlesByUser();
        _showHudHint('字幕已关闭');
      } else {
        _selectSubtitleTrackByUser(tracks[next]);
        _showHudHint('字幕 ${_formatSubtitleTrackLabel(tracks[next])}');
      }
      return true;
    }
    return false;
  }

  Future<void> _showTracksDialog() async {
    if (_isModalSheetOpen) return;
    final player = _player;
    final audioTracks = _audioTracks;
    final subTracks = _subtitleTracks;
    final activeAudio = player?.state.track.audio;
    final activeSub = player?.state.track.subtitle;
    final effectiveSubId = _userDisabledSubtitles
        ? 'no'
        : (_activeSubtitleTrackId ?? activeSub?.id);
    final isSubOffSelected =
        effectiveSubId == null ||
        effectiveSubId == 'no' ||
        effectiveSubId == 'auto';

    _isModalSheetOpen = true;
    try {
      await _showPlayerPanel<void>(
        context: context,
        builder: (_) => StatefulBuilder(
          builder: (ctx, setSheetState) {
            Widget row(String label, List<Widget> controls) => Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    label,
                    style: const TextStyle(color: CupoColors.textSecondary),
                  ),
                  ...controls,
                ],
              ),
            );

            Widget pill(
              String text,
              VoidCallback change, {
              bool selected = false,
            }) => CupoFocusPill(
              label: text,
              selected: selected,
              fontSize: 12.5,
              borderRadius: 10,
              backgroundColor: CupoColors.surfaceElevated,
              onSelect: () => setSheetState(change),
            );

            Widget delay(
              String label,
              double value,
              double step,
              ValueChanged<double> set,
            ) => row(label, [
              pill('-${step}s', () => set(value - step)),
              pill('${value.toStringAsFixed(1)}s · 归零', () => set(0)),
              pill('+${step}s', () => set(value + step)),
            ]);

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '音轨与字幕',
                        style: TextStyle(
                          color: CupoColors.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (_isNativeEdrActive) ...[
                        const SizedBox(height: 12),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: CupoColors.surfaceElevated,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: CupoColors.gold.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                '当前为 Apple 原生 EDR 渲染模式，暂不支持内封与外挂字幕切换。',
                                style: TextStyle(
                                  color: CupoColors.textPrimary,
                                  fontSize: 12.5,
                                ),
                              ),
                              const SizedBox(height: 10),
                              CupoFocusPill(
                                label: '切至 GPU 校色并启用完整字幕',
                                selected: true,
                                autofocus: true,
                                fontSize: 12.5,
                                borderRadius: 10,
                                backgroundColor: CupoColors.surface,
                                onSelect: () {
                                  if (_isDisposing || !mounted) return;
                                  Navigator.of(ctx).pop();
                                  setState(
                                    () => _doviPref =
                                        DoviEnginePreference.gpuShader,
                                  );
                                  _scheduleDoviSync();
                                  _showHudHint('已切换至 GPU 校色并启用完整字幕');
                                },
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      const Text(
                        '音轨',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (audioTracks.isEmpty)
                        const Text(
                          '当前片源仅包含默认音轨',
                          style: TextStyle(
                            color: CupoColors.textMuted,
                            fontSize: 13,
                          ),
                        )
                      else
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (var i = 0; i < audioTracks.length; i++)
                              CupoFocusPill(
                                label: _formatAudioTrackLabel(audioTracks[i]),
                                selected: activeAudio?.id == audioTracks[i].id,
                                autofocus:
                                    !_isNativeEdrActive &&
                                    (activeAudio?.id == audioTracks[i].id ||
                                        (i == 0 && activeAudio == null)),
                                fontSize: 12.5,
                                borderRadius: 10,
                                backgroundColor: CupoColors.surfaceElevated,
                                onSelect: () {
                                  if (_isDisposing || !mounted) return;
                                  _selectAudioTrackByUser(audioTracks[i]);
                                  Navigator.of(ctx).pop();
                                },
                              ),
                          ],
                        ),
                      if (!_isNativeEdrActive) ...[
                        row('声道', [
                          for (final (mode, label) in const [
                            ('auto-safe', '自动 (auto-safe)'),
                            ('stereo', '立体声 2.0'),
                          ])
                            pill(
                              label,
                              () => _setAudioChannelMode(mode),
                              selected: _audioChannelMode == mode,
                            ),
                        ]),
                        delay('音画同步', _audioDelaySec, 0.1, _setAudioDelay),
                      ],
                      row('音量增益', [
                        pill('-10%', () => _adjustVolume(-10)),
                        Text(
                          '${_volume.round()}%',
                          style: TextStyle(
                            color: _volume > 100
                                ? CupoColors.gold
                                : CupoColors.textPrimary,
                          ),
                        ),
                        pill('+10%', () => _adjustVolume(10)),
                      ]),
                      const SizedBox(height: 18),
                      const Text(
                        '内封 / 外挂字幕',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          CupoFocusPill(
                            label: '关闭字幕',
                            selected: isSubOffSelected,
                            autofocus:
                                !_isNativeEdrActive &&
                                audioTracks.isEmpty &&
                                isSubOffSelected,
                            fontSize: 12.5,
                            borderRadius: 10,
                            backgroundColor: CupoColors.surfaceElevated,
                            onSelect: () {
                              if (_isDisposing || !mounted) return;
                              _disableSubtitlesByUser();
                              Navigator.of(ctx).pop();
                            },
                          ),
                          for (final track in subTracks)
                            CupoFocusPill(
                              label: _formatSubtitleTrackLabel(track),
                              selected:
                                  !_userDisabledSubtitles &&
                                  effectiveSubId == track.id,
                              autofocus:
                                  !_isNativeEdrActive &&
                                  audioTracks.isEmpty &&
                                  !_userDisabledSubtitles &&
                                  effectiveSubId == track.id,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                if (_isDisposing || !mounted) return;
                                _selectSubtitleTrackByUser(track);
                                Navigator.of(ctx).pop();
                              },
                            ),
                        ],
                      ),
                      if (!_isNativeEdrActive) ...[
                        TextButton(
                          onPressed: () async {
                            var input = '';
                            final value = await showDialog<String>(
                              context: ctx,
                              builder: (dialogCtx) => CupoAlertDialog(
                                title: const Text('添加外挂字幕'),
                                content: TextField(
                                  autofocus: true,
                                  onChanged: (value) => input = value,
                                  decoration: const InputDecoration(
                                    hintText: '字幕链接或本地绝对路径',
                                  ),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(dialogCtx),
                                    child: const Text('取消'),
                                  ),
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(dialogCtx, input),
                                    child: const Text('挂载'),
                                  ),
                                ],
                              ),
                            );
                            if (value == null || !ctx.mounted) return;
                            Navigator.pop(ctx);
                            await _attachManualExternalSubtitle(value);
                          },
                          child: const Text('+ 添加外挂字幕'),
                        ),
                        delay(
                          '字幕偏移',
                          _subtitleDelaySec,
                          0.5,
                          _setSubtitleDelay,
                        ),
                        row('字幕字号', [
                          for (final scale in const [0.75, 1.0, 1.25, 1.5])
                            pill(
                              '${scale}x',
                              () => _setSubtitleScale(scale),
                              selected: _subtitleScale == scale,
                            ),
                        ]),
                        row('字幕底边', [
                          for (final (margin, label) in const [
                            (18.0, '低'),
                            (36.0, '标准'),
                            (64.0, '高'),
                            (96.0, '更高'),
                          ])
                            pill(
                              label,
                              () => _setSubtitleBottomMargin(margin),
                              selected: _subtitleBottomMargin == margin,
                            ),
                        ]),
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  dynamic get storage => widget.sourceManager.storage;
  String _fmtSkip(int sec) =>
      '${(sec ~/ 60).toString().padLeft(2, '0')}:${(sec % 60).toString().padLeft(2, '0')}';
  Widget _moreRow({
    required IconData icon,
    required String label,
    required String value,
    required VoidCallback onTap,
    Key? rowKey,
  }) {
    return ListTile(
      key: rowKey,
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: Icon(icon, color: Colors.white70, size: 22),
      title: Text(
        label,
        style: const TextStyle(color: Colors.white, fontSize: 15),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: const TextStyle(color: Colors.white54, fontSize: 13),
          ),
          const SizedBox(width: 4),
          const Icon(
            Icons.chevron_right_rounded,
            color: Colors.white38,
            size: 20,
          ),
        ],
      ),
      onTap: onTap,
    );
  }

  Widget _moreChipRow({
    Key? key,
    required Widget label,
    required VoidCallback onPressed,
  }) {
    final text = label is Text ? (label.data ?? '') : '';
    final parts = text.split(RegExp(r'[:：]'));
    final title = parts.first.trim();
    final value = parts.length > 1 ? parts.sublist(1).join(':').trim() : '';
    IconData icon = Icons.tune_rounded;
    if (title.contains('杜比')) icon = Icons.hdr_on_rounded;
    if (title.contains('内核')) icon = Icons.memory_rounded;
    if (title.contains('硬解') || title.contains('软解') || title.contains('解码')) {
      icon = Icons.developer_board_rounded;
    }
    if (title.contains('比例') || title.contains('画面')) {
      icon = Icons.aspect_ratio_rounded;
    }
    if (title.contains('画中画')) {
      icon = Icons.picture_in_picture_alt_rounded;
    }
    return ListTile(
      key: key,
      leading: Icon(icon),
      title: Text(title),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (value.isNotEmpty) Text(value),
          const Icon(Icons.chevron_right_rounded),
        ],
      ),
      onTap: onPressed,
    );
  }

  Widget _skipControls(BuildContext ctx) {
    final storage = widget.sourceManager.storage;
    final key = widget.vod.vodKey;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '跳过片头片尾',
          style: TextStyle(
            color: Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        _moreRow(
          icon: Icons.skip_next_rounded,
          label: '设片头',
          value: _introSkipSec <= 0 ? '未设置' : '片头 ${_fmtSkip(_introSkipSec)}',
          onTap: () {
            final sec = _position.inSeconds;
            if (sec <= 0) {
              _showHudHint('播放后可设置片头');
              return;
            }
            storage.setVodSkipSettings(key, introSec: sec);
            _introSkipSec = sec;
            Navigator.of(ctx).pop();
            _showHudHint('设片头 ${'$sec秒'}');
          },
        ),
        _moreRow(
          icon: Icons.skip_previous_rounded,
          label: '设片尾',
          value: _outroSkipSec <= 0
              ? '片尾 未设置'
              : '片尾 ${_fmtSkip(_duration.inSeconds > _outroSkipSec ? _duration.inSeconds - _outroSkipSec : 0)} 距结尾${_fmtSkip(_outroSkipSec)}',
          onTap: () {
            Navigator.of(ctx).pop();
            if (_duration.inSeconds <= 0) {
              _showHudHint('请等待视频时长加载');
              return;
            }
            final remain = _duration.inSeconds - _position.inSeconds;
            if (remain <= 0) {
              _showHudHint('播放后可设置片尾');
              return;
            }
            storage.setVodSkipSettings(key, outroSec: remain);
            _outroSkipSec = remain;
            Navigator.of(ctx).pop();
            _showHudHint('片尾剩 ${'$remain秒'} 跳过');
          },
        ),
        if (_introSkipSec > 0 || _outroSkipSec > 0)
          _moreRow(
            icon: Icons.clear_rounded,
            label: '清除',
            value: '',
            onTap: () {
              storage.clearVodSkipSettings(key);
              _introSkipSec = 0;
              _outroSkipSec = 0;
              Navigator.of(ctx).pop();
              _showHudHint('已清除');
            },
          ),
      ],
    );
  }

  Future<void> _showSpeedSheet() async {
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    try {
      await _showPlayerPanel<void>(
        context: context,
        builder: (ctx) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '播放倍速',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                Column(
                  children: [
                    for (final rate in _speedOptions)
                      SizedBox(
                        width: 168,
                        height: 44,
                        child: CupoFocusPill(
                          label: '${rate}x',
                          selected: (_speed - rate).abs() < 0.01,
                          autofocus: (_speed - rate).abs() < 0.01,
                          fontSize: 13,
                          borderRadius: 10,
                          backgroundColor: CupoColors.surfaceElevated,
                          onSelect: () {
                            if (!mounted) return;
                            unawaited(_setPlaybackRate(rate));
                            _showHudHint('倍速 ${rate}x');
                            Navigator.of(ctx).pop();
                          },
                        ),
                      ),
                  ],
                ),
                ...[const SizedBox(height: 0)],
              ],
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  Future<void> _showMoreSheet() async {
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    try {
      await _showPlayerPanel<void>(
        context: context,
        builder: (ctx) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _skipControls(ctx),
                const SizedBox(height: 16),
                Text('更多功能'),
                Column(
                  children: [
                    _moreChipRow(
                      key: const ValueKey('more_dovi_chip'),
                      label: Text(_doviPillLabel),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _cycleDoviMode();
                      },
                    ),
                    _moreChipRow(
                      key: const ValueKey('more_kernel_chip'),
                      label: const Text('内核'),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        Future<void>.delayed(
                          const Duration(milliseconds: 400),
                          () {
                            if (mounted) unawaited(_showKernelSheet());
                          },
                        );
                      },
                    ),
                    _moreChipRow(
                      key: const ValueKey('more_hwdec_chip'),
                      label: Text(
                        widget.sourceManager.storage.hardwareDecode
                            ? '硬解'
                            : '软解',
                      ),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        Future<void>.delayed(
                          const Duration(milliseconds: 400),
                          () {
                            if (mounted) unawaited(_showHwdecSheet());
                          },
                        );
                      },
                    ),
                    _moreChipRow(
                      key: const ValueKey('more_aspect_chip'),
                      label: Text('画幅·$_aspectLabel'),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        _cycleAspectRatio();
                      },
                    ),
                    _moreChipRow(
                      key: const ValueKey('more_pip_chip'),
                      label: const Text('画中画'),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        unawaited(_enterPictureInPicture());
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  bool get _canSwitchQualityOrRoute {
    final routeCount = widget.vod.playSources.length;
    return _variants.length > 1 || routeCount > 1;
  }

  Future<void> _showQualityAndRouteSheet() async {
    if (!_canSwitchQualityOrRoute || _isModalSheetOpen) return;
    final routes = widget.vod.playSources;
    final hasVariants = _variants.length > 1;
    final safeRouteIndex = routes.isEmpty
        ? 0
        : _routeIndex.clamp(0, routes.length - 1);

    _isModalSheetOpen = true;
    try {
      await _showPlayerPanel<void>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: SingleChildScrollView(
              child: FocusTraversalGroup(
                policy: OrderedTraversalPolicy(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '清晰度与线路切换',
                      style: TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (hasVariants) ...[
                      const SizedBox(height: 14),
                      const Text(
                        '清晰度（支持 8 路原画 / CDN 流畅秒切）',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < _variants.length; i++)
                            CupoFocusPill(
                              key: ValueKey('player_variant_pill_$i'),
                              label: _variants[i].useLocalProxy
                                  ? '${_variants[i].label} · ${(LocalStreamProxy.isPlaylistUrl(_variants[i].url) || _variants[i].isTranscoded) ? '免限速代理' : (_variants[i].mirrorUrls.length > 1 ? '16路加速' : '${_variants[i].isVip == false ? widget.sourceManager.panResolver.streamProxy.effectiveNonVipConcurrencyFor(_variants[i].url) : widget.sourceManager.panResolver.streamProxy.maxConcurrency}路加速')}'
                                  : _variants[i].label,
                              selected: i == _selectedVariantIndex,
                              autofocus: i == _selectedVariantIndex,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                Navigator.of(ctx).pop();
                                if (!mounted || i == _selectedVariantIndex) {
                                  return;
                                }
                                unawaited(
                                  _openVariantAt(i, preservePosition: true),
                                );
                              },
                            ),
                        ],
                      ),
                    ],
                    if (routes.length > 1) ...[
                      const SizedBox(height: 18),
                      const Text(
                        '播放线路',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < routes.length; i++)
                            CupoFocusPill(
                              key: ValueKey('player_route_pill_$i'),
                              label: routes[i].name,
                              selected: i == safeRouteIndex,
                              autofocus: !hasVariants && i == safeRouteIndex,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                Navigator.of(ctx).pop();
                                if (!mounted) return;
                                _switchVodRoute(i);
                              },
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  static String _formatSpeed(double bytesPerSecond) {
    if (bytesPerSecond >= 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSecond >= 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(0)} KB/s';
    }
    return '';
  }

  String get _bufferingStatusLabel {
    final parts = <String>[];
    if (_bufferingPercent > 0 && _bufferingPercent < 99.5) {
      parts.add('正在缓冲 ${_bufferingPercent.round()}%');
    } else {
      parts.add('正在缓冲...');
    }
    if (_showInfo) {
      final speed = _formatSpeed(_proxySpeedBps);
      if (speed.isNotEmpty) parts.add(speed);
    }
    return parts.join(' · ');
  }

  String get _topTelemetryLabel {
    if (!_showInfo) return '';
    final aheadSec = (_bufferedPosition - _position).inSeconds;
    return ProxyTelemetryBadge.formatTopLabel(
      isResolving: _isResolving,
      isBuffering: _isBuffering,
      bufferingPercent: _bufferingPercent,
      isProxyAccelerated: _isProxyAccelerated,
      activeWorkers: _proxyActiveWorkers,
      effectiveWorkers: _proxyEffectiveWorkers,
      maxWorkers: _proxyMaxWorkers,
      proxyBufferedBytes: _proxyBufferedBytes,
      proxyMaxMemoryBytes:
          widget.sourceManager.panResolver.streamProxy.maxMemoryBytes,
      speedBps: _proxySpeedBps,
      bufferedAheadSeconds: aheadSec,
      isLiveMode: false,
    );
  }

  void _syncVideoViewAspectParameters(PlayerAspectSpec spec) {
    final videoState = _videoKey.currentState;
    if (videoState == null) return;
    final current = videoState.videoViewParametersNotifier.value;
    final next = PlayerAspectSpec.buildVideoViewParameters(current, spec);
    if (next != current) {
      videoState.videoViewParametersNotifier.value = next;
    }
  }

  Future<void> _applyAspectToUnderlyingEngines(PlayerAspectSpec spec) async {
    if (_isDisposing || !mounted) return;
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setVideoGravity', {
          'mode': spec.appleVideoGravity,
        });
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      await PlayerAspectSpec.applyToMpv(
        (key, value) => _setMpvProperty(platform, key, value),
        spec,
      );
    }
  }

  void _cycleAspectRatio() {
    final next = PlayerAspectSpec.nextOf(_aspectMode);
    setState(() => _aspectMode = next.id);
    if (storage.isInitialized) {
      unawaited(storage.setAspectRatioMode(next.id));
      unawaited(
        storage.setStringSetting(
          PlayerSettingKeys.aspectFill,
          PlayerSettings.specIdToAspectFill(next.id),
        ),
      );
    }
    // Run after VideoState.didUpdateWidget's own post-frame callback so we
    // explicitly reset aspectRatio back to null (bypassing media_kit_video's
    // VideoViewParameters.copyWith null-coalescing bug).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.microtask(() {
        if (!mounted) return;
        _syncVideoViewAspectParameters(_aspectSpec);
      });
    });
    unawaited(_applyAspectToUnderlyingEngines(next));
    _showHudHint('画面：${next.label}');
    _wakeOsd();
  }

  Future<void> _showEpisodeDrawer() async {
    final src = _currentSource;
    if (src == null || _isModalSheetOpen) return;

    final isCompactHeight = MediaQuery.sizeOf(context).height < 450;
    _isModalSheetOpen = true;
    try {
      await _showPlayerPanel<void>(
        context: context,
        builder: (ctx) => DraggableScrollableSheet(
          expand: false,
          initialChildSize: isCompactHeight ? 0.82 : 0.62,
          maxChildSize: 0.9,
          builder: (_, scrollCtrl) => ValueListenableBuilder(
            valueListenable: _chapters,
            builder: (_, chapters, _) => PlayerEpisodeSheet(
              source: src,
              currentEpisodeIndex: _episodeIndex,
              scrollController: scrollCtrl,
              chapters: chapters,
              onSelectChapter: (chapter) {
                Navigator.of(ctx).pop();
                unawaited(
                  _seekToPosition(
                    Duration(milliseconds: chapter.startMs),
                    exact: true,
                  ),
                );
              },
              onSelectEpisode: (idx) {
                Navigator.of(ctx).pop();
                if (!mounted) return;
                _playEpisode(idx, seekMs: 0);
              },
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  PlayerAspectSpec get _aspectSpec => PlayerAspectSpec.fromId(_aspectMode);

  BoxFit get _videoBoxFit => _aspectSpec.fit;

  double? get _videoAspectRatio => _aspectSpec.aspectRatio;

  String get _aspectLabel => _aspectSpec.shortLabel;

  @override
  Widget build(BuildContext context) {
    final cast = _castDevice;
    if (cast == null) _syncErrorFocusTransition();
    final interceptRelay = cast != null && _castMode.requiresForeground;
    final screenW = MediaQuery.sizeOf(context).width;
    final errorVisible = _errorMessage.isNotEmpty;
    final isMobileTouch = CupoDeviceProfile.isMobileTouch(context);
    final interceptBackToHideOsd =
        !isMobileTouch &&
        cast == null &&
        _showOsd &&
        _osdChildFocused &&
        !errorVisible;

    return PopScope(
      canPop:
          !interceptRelay &&
          !interceptBackToHideOsd &&
          _nextEpisodeCountdownSec == 0 &&
          !_isScreenLocked,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (interceptRelay) {
          unawaited(_confirmRelayExit());
        } else if (_isScreenLocked) {
          _toggleUnlockButton();
        } else if (_nextEpisodeCountdownSec > 0) {
          _cancelNextEpisodeCountdown();
        } else if (interceptBackToHideOsd) {
          _hideOsdAndRestoreFocus();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _keyboardFocusNode,
          autofocus: true,
          onKeyEvent: _handleKeyEvent,
          child: MouseRegion(
            onHover: (_) => _wakeOsd(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Native libmpv 4K Video surface or Apple AVPlayerLayer 1600-nit EDR view
                Center(
                  child: _isExoActive
                      ? AspectRatio(
                          aspectRatio: _exoController!.value.aspectRatio == 0
                              ? 16 / 9
                              : _exoController!.value.aspectRatio,
                          child: exo.VideoPlayer(_exoController!),
                        )
                      : _isNativeEdrActive
                      ? _buildNativeAppleEdrSurface()
                      : (_videoController != null
                            ? Video(
                                key: _videoKey,
                                controller: _videoController!,
                                controls: NoVideoControls,
                                fit: _videoBoxFit,
                                aspectRatio: _videoAspectRatio,
                                fill: Colors.black,
                                subtitleViewConfiguration:
                                    _buildSubtitleViewConfiguration(),
                              )
                            : const ColoredBox(color: Colors.black)),
                ),

                if (_danmakuItems.isNotEmpty &&
                    widget.sourceManager.storage.danmakuSettings.enabled)
                  // Danmaku hugs the very top (v1.2.4, user directive:
                  // no occlusion avoidance — the old top:76 inset pushed
                  // lanes into the middle of the picture).
                  Positioned(
                    key: const ValueKey('player_danmaku_top'),
                    top: 0,
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: DanmakuOverlay(
                      items: _danmakuItems,
                      settings: widget.sourceManager.storage.danmakuSettings,
                      position: _position,
                      positionStream: _player?.stream.position,
                      playing: _isPlaying && !_isBuffering,
                      playbackRate: _speed,
                    ),
                  ),

                // Gesture layer (tap to toggle OSD; double-tap left/center/right;
                // mobile/tablet left-half brightness & right-half volume swipe)
                Positioned.fill(
                  child: PlayerTouchGestureLayer.realtime(
                    locked: _isScreenLocked,
                    onTap: _isScreenLocked ? _toggleUnlockButton : _toggleOsd,
                    allowLongPressSpeed: true,
                    longPressSpeed: _longPressSpeed,
                    useSystemVolume: _systemVolume,
                    readAppVolume: () =>
                        (_volume / 100).clamp(0.0, 1.0).toDouble(),
                    onAppVolumeChanged: (fraction) {
                      unawaited(_setPlaybackVolume(fraction * 100));
                      if (fraction > 0) _lastNonZeroVolume = fraction * 100;
                    },
                    onLongPressSpeedStart: () {
                      _speedBeforeLongPress = _speed;
                      unawaited(_applyPlaybackRate(_longPressSpeed));
                    },
                    onLongPressSpeedEnd: () {
                      unawaited(
                        _applyPlaybackRate(_speedBeforeLongPress ?? _speed),
                      );
                      _speedBeforeLongPress = null;
                    },
                    onDoubleTapDown: (details) {
                      final dx = details.localPosition.dx;
                      if (dx < screenW * 0.32) {
                        _seekRelative(-_seekSeconds);
                      } else if (dx > screenW * 0.68) {
                        _seekRelative(_seekSeconds);
                      } else {
                        unawaited(_togglePlayOrPause());
                        _showHudHint(_isPlaying ? '暂停' : '播放');
                      }
                    },
                    allowHorizontalSeek: true,
                    readProgress: () => (_position, _duration),
                    onHorizontalSeekStart: _cancelNextEpisodeCountdown,
                    onHorizontalSeekCommit: (target) {
                      unawaited(_seekToPosition(target, exact: true));
                    },
                  ),
                ),

                if (cast != null)
                  _buildCastRemote(cast)
                else ...[
                  // Buffering / Resolving indicator
                  ValueListenableBuilder(
                    valueListenable: _bufferStatus,
                    builder: (_, status, _) {
                      if (!_isResolving && (!status.$1 || errorVisible)) {
                        return const SizedBox.shrink();
                      }
                      return IgnorePointer(
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 14,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xCC0A0B0E),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: CupoColors.hairline),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.2,
                                    color: CupoColors.red,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Flexible(
                                  child: Text(
                                    _isResolving ? _resolvingHint : status.$2,
                                    style: const TextStyle(
                                      color: CupoColors.textPrimary,
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),

                  // Center transient HUD hint (+10s, Volume, Speed, Pause)
                  if (_centerHudHint.isNotEmpty)
                    IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xD90A0B0E),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: CupoColors.hairlineStrong,
                            ),
                          ),
                          child: Text(
                            _centerHudHint,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ),

                  // Cinema OSD Overlay (excluded from focus & pointer when error
                  // overlay is active so TV D-Pad stays cleanly on error actions)
                  Focus(
                    canRequestFocus: false,
                    skipTraversal: true,
                    onFocusChange: (hasFocus) {
                      if (_osdChildFocused != hasFocus && mounted) {
                        setState(() => _osdChildFocused = hasFocus);
                        if (hasFocus) _scheduleOsdAutoHide();
                      }
                    },
                    child: ExcludeFocus(
                      excluding: !_showOsd || errorVisible,
                      child: IgnorePointer(
                        ignoring: !_showOsd || errorVisible,
                        child: AnimatedOpacity(
                          opacity: _showOsd && !errorVisible ? 1.0 : 0.0,
                          duration: const Duration(milliseconds: 240),
                          curve: Curves.easeOutCubic,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              AnimatedSlide(
                                offset: _showOsd
                                    ? Offset.zero
                                    : const Offset(0, -0.35),
                                duration: const Duration(milliseconds: 280),
                                curve: Curves.easeOutCubic,
                                child: _buildTopBar(),
                              ),
                              AnimatedSlide(
                                offset: _showOsd
                                    ? Offset.zero
                                    : const Offset(0, 0.35),
                                duration: const Duration(milliseconds: 280),
                                curve: Curves.easeOutCubic,
                                child: _buildBottomBar(),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                  if (isMobileTouch && !errorVisible) _buildLockButton(),
                  _buildRightIconRail(),
                  if (_nextEpisodeCountdownSec > 0 && !errorVisible)
                    IgnorePointer(
                      ignoring: _isScreenLocked,
                      child: _buildNextEpisodeCountdown(),
                    ),

                  // Error / Cloud Auth Required overlay (topmost Z-layer with
                  // isolated FocusScope and high-contrast TV action buttons)
                  if (errorVisible) _buildErrorOverlay(),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildErrorOverlay() {
    final showCloudBind = _needsCloudAuth && widget.onOpenCloudSettings != null;
    final showBundleConfig =
        _needsBundleConfig && widget.onOpenBundleConfigCenter != null;
    final hasVodSwitchRoute = _canSwitchQualityOrRoute;
    final hasVodEpisodes = (_currentSource?.episodes.length ?? 0) > 1;
    final hasMenuDrawer = hasVodSwitchRoute || hasVodEpisodes;

    final buttons = <Widget>[];
    var assignedPrimary = false;
    FocusNode? takePrimaryFocusNode() {
      if (assignedPrimary) return null;
      assignedPrimary = true;
      return _errorPrimaryFocusNode;
    }

    {
      if (showBundleConfig) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_bundle_config_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: CupoTvActionButtonVariant.primary,
            icon: Icons.settings_input_component_rounded,
            label: '去源配置中心登录',
            onPressed: () {
              _bundleConfigDialogShown = true;
              widget.onOpenBundleConfigCenter?.call();
            },
          ),
        );
      }
      if (showCloudBind) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_cloud_bind_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: CupoTvActionButtonVariant.primary,
            icon: Icons.qr_code_scanner_rounded,
            label: '前往设置扫码绑定',
            onPressed: () {
              Navigator.of(context).pop();
              widget.onOpenCloudSettings?.call();
            },
          ),
        );
      }
      if (hasVodSwitchRoute) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_switch_route_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: fn != null
                ? CupoTvActionButtonVariant.primary
                : CupoTvActionButtonVariant.secondary,
            icon: Icons.alt_route_rounded,
            label: '切换线路',
            onPressed: () => unawaited(_showQualityAndRouteSheet()),
          ),
        );
      }
      final retryFn = takePrimaryFocusNode();
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('vod_error_retry_btn'),
          focusNode: retryFn,
          autofocus: retryFn != null,
          variant: retryFn != null
              ? CupoTvActionButtonVariant.primary
              : CupoTvActionButtonVariant.secondary,
          icon: Icons.refresh_rounded,
          label: '重试',
          onPressed: _loadCurrentMedia,
        ),
      );
      if (hasVodEpisodes) {
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_episodes_btn'),
            variant: CupoTvActionButtonVariant.secondary,
            icon: Icons.video_library_rounded,
            label: '选集',
            onPressed: () => unawaited(_showEpisodeDrawer()),
          ),
        );
      }
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('vod_error_back_btn'),
          variant: CupoTvActionButtonVariant.ghost,
          icon: Icons.arrow_back_rounded,
          label: '返回',
          onPressed: () => Navigator.of(context).pop(),
        ),
      );
    }

    return Positioned.fill(
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.56),
        child: FocusScope(
          node: _errorScopeNode,
          autofocus: true,
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Container(
                key: const ValueKey('player_error_card'),
                constraints: const BoxConstraints(maxWidth: 520),
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 22,
                ),
                decoration: BoxDecoration(
                  color: CupoColors.surface.withValues(alpha: 0.97),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: CupoColors.hairlineStrong),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.65),
                      blurRadius: 28,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _needsCloudAuth
                          ? Icons.cloud_off_rounded
                          : Icons.error_outline_rounded,
                      color: _needsCloudAuth ? CupoColors.gold : CupoColors.red,
                      size: 38,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _errorMessage,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 14,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 18),
                    FocusTraversalGroup(
                      policy: OrderedTraversalPolicy(),
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        alignment: WrapAlignment.center,
                        children: [
                          for (var i = 0; i < buttons.length; i++)
                            FocusTraversalOrder(
                              order: NumericFocusOrder(i.toDouble()),
                              child: buttons[i],
                            ),
                        ],
                      ),
                    ),
                    if (hasMenuDrawer &&
                        CupoDeviceProfile.isTvMode(context)) ...[
                      const SizedBox(height: 14),
                      Text(
                        '遥控器方向键切换操作 · 菜单键快速打开换源/选集',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: CupoColors.textMuted,
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _toggleUnlockButton() {
    _lockOverlayTimer?.cancel();
    setState(() => _showLockOverlayButton = !_showLockOverlayButton);
    if (_showLockOverlayButton) {
      _lockOverlayTimer = Timer(const Duration(seconds: 3), () {
        if (_isDisposing || !mounted) return;
        setState(() => _showLockOverlayButton = false);
      });
    }
  }

  void _toggleScreenLock() {
    _lockOverlayTimer?.cancel();
    setState(() {
      _isScreenLocked = !_isScreenLocked;
      _showLockOverlayButton = false;
    });
    if (_isScreenLocked) {
      _hideOsdAndRestoreFocus();
      _toggleUnlockButton();
    } else {
      _wakeOsd();
    }
  }

  /// UZN-style 定时关闭: preset countdown, pauses playback on fire.
  Future<void> _showSleepTimerSheet() async {
    final picked = await _showPlayerPanel<int>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                '定时关闭',
                style: TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            for (final minutes in const [15, 30, 45, 60, 90])
              ListTile(
                key: ValueKey('player_sleep_$minutes'),
                title: Text(
                  '$minutes 分钟后暂停',
                  style: const TextStyle(color: CupoColors.textPrimary),
                ),
                trailing: _sleepTimerMinutes == minutes
                    ? const Icon(Icons.check_rounded, color: CupoColors.red)
                    : null,
                onTap: () => Navigator.of(context).pop(minutes),
              ),
            ListTile(
              key: const ValueKey('player_sleep_off'),
              title: const Text(
                '关闭定时',
                style: TextStyle(color: CupoColors.textPrimary),
              ),
              onTap: () => Navigator.of(context).pop(0),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    _sleepTimer?.cancel();
    setState(() => _sleepTimerMinutes = picked);
    if (picked > 0) {
      _sleepTimer = Timer(Duration(minutes: picked), () {
        if (!mounted || _isDisposing) return;
        setState(() => _sleepTimerMinutes = 0);
        if (_playing.value) unawaited(_togglePlayOrPause());
        _showHudHint('定时关闭：已暂停播放');
        _wakeOsd();
      });
      _showHudHint('$picked 分钟后自动暂停');
    } else {
      _showHudHint('定时关闭已取消');
    }
  }

  /// Right-side vertical icon rail (reference layout): danmaku,
  /// subtitles, aspect, episodes — glass circles, our theme.
  Future<void> _enterPictureInPicture() async {
    try {
      final result = await const MethodChannel('com.cupo.x/device')
          .invokeMethod<dynamic>('enterPictureInPicture', {
            'url': _activeStreamUrl,
            'headers': _activeStreamHeaders,
            'positionMs': _position.inMilliseconds,
          });
      if (!mounted) return;
      if (Platform.isMacOS || Platform.isWindows) {
        setState(() => _desktopPipActive = result == true);
        _showHudHint(_desktopPipActive ? '已进入画中画小窗' : '已恢复窗口');
      } else if (result == true) {
        _showHudHint('已进入画中画');
      } else {
        _showHudHint('当前设备不支持画中画');
      }
    } on MissingPluginException {
      if (mounted) _showHudHint('当前平台未接通画中画');
    } on PlatformException catch (e) {
      if (mounted) _showHudHint('画中画失败：${e.message ?? e.code}');
    }
  }

  Widget _buildRightIconRail() {
    Widget railButton(
      String key,
      IconData icon,
      String tooltip,
      VoidCallback onTap,
    ) => Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: IconButton(
        key: ValueKey(key),
        tooltip: tooltip,
        style: IconButton.styleFrom(
          backgroundColor: Colors.black54,
          side: const BorderSide(color: CupoColors.hairline),
        ),
        icon: Icon(icon, color: Colors.white, size: 20),
        onPressed: () {
          onTap();
          _wakeOsd();
        },
      ),
    );
    return Align(
      alignment: Alignment.centerRight,
      child: SafeArea(
        minimum: const EdgeInsets.only(right: 12),
        child: IgnorePointer(
          ignoring: !_showOsd,
          child: AnimatedSlide(
            offset: _showOsd ? Offset.zero : const Offset(0.6, 0),
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            child: AnimatedOpacity(
              opacity: _showOsd ? 1 : 0,
              duration: const Duration(milliseconds: 220),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // No danmaku button here: the bottom OSD pill
                  // （弹幕设置） is the single entry (v1.2.0 de-dup).
                  railButton(
                    'player_rail_pip_btn',
                    Icons.picture_in_picture_alt_rounded,
                    '画中画',
                    _enterPictureInPicture,
                  ),
                  railButton(
                    'player_rail_sleep_btn',
                    Icons.bedtime_rounded,
                    _sleepTimerMinutes > 0
                        ? '定时关闭（$_sleepTimerMinutes 分钟）'
                        : '定时关闭',
                    _showSleepTimerSheet,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLockButton() {
    final visible = _isScreenLocked ? _showLockOverlayButton : _showOsd;
    return Align(
      alignment: Alignment.centerLeft,
      child: SafeArea(
        minimum: const EdgeInsets.only(left: 12),
        child: IgnorePointer(
          ignoring: !visible,
          child: AnimatedOpacity(
            opacity: visible ? 1 : 0,
            duration: const Duration(milliseconds: 180),
            child: IconButton(
              key: Key(
                _isScreenLocked ? 'player_unlock_btn' : 'player_lock_btn',
              ),
              tooltip: _isScreenLocked ? '解锁' : '锁屏',
              style: IconButton.styleFrom(backgroundColor: Colors.black54),
              icon: Icon(
                _isScreenLocked ? Icons.lock_rounded : Icons.lock_open_rounded,
                color: Colors.white,
                size: 20,
              ),
              onPressed: _toggleScreenLock,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildNextEpisodeCountdown() {
    final nextEp = _currentSource!.episodes[_episodeIndex + 1];
    return SafeArea(
      minimum: EdgeInsets.fromLTRB(12, 8, 16, _showOsd ? 132 : 16),
      child: Align(
        alignment: Alignment.bottomRight,
        child: Material(
          color: const Color(0xDC161923),
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.only(left: 12, right: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    '${_nextEpisodeCountdownSec}s 后播放下一集：${nextEp.name}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: Colors.white),
                  ),
                ),
                TextButton(
                  onPressed: () => _playEpisode(_episodeIndex + 1),
                  child: const Text(
                    '立即播放',
                    style: TextStyle(color: CupoColors.gold),
                  ),
                ),
                TextButton(
                  onPressed: _cancelNextEpisodeCountdown,
                  child: const Text(
                    '取消',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Media badges (4K/HDR/杜比/码率/帧率）: v1.2.7 moved from
  /// under the title to just above the progress bar, far left.
  /// Rendered inside the bottom bar, so it fades/slides with the
  /// control OSD exactly like the progress bar itself.
  Widget _buildMediaBadgeRow() {
    if (!_showMediaBadges || _mediaBadges.isEmpty) {
      return const SizedBox.shrink();
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Wrap(
          key: const ValueKey('player_media_badges'),
          alignment: WrapAlignment.start,
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final badge in _mediaBadges) MediaBadgeChip(label: badge),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar() {
    final controls = <Widget>[
      IconButton(
        key: const ValueKey('player_back_btn'),
        constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
        onPressed: _handleBackButtonPressed,
        icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
        color: Colors.white,
        tooltip: '返回',
      ),
      const SizedBox(width: 6),
      Expanded(
        child: _showTitleLogo
            ? Row(
                children: [
                  const OnlyBrandMark(logoSize: 24, showWordmark: false),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              )
            : const SizedBox.shrink(),
      ),
      if (_managesPhoneOrientation && _castDevice == null)
        IconButton(
          key: const ValueKey('player_osd_rotate_btn'),
          tooltip: _phoneIsLandscape ? '切换竖屏' : '切换横屏',
          onPressed: _togglePhoneOrientation,
          icon: const Icon(
            Icons.screen_rotation_rounded,
            size: 20,
            color: Colors.white,
          ),
        ),
      if (!CupoDeviceProfile.isTvMode(context))
        IconButton(
          key: const ValueKey('player_cast_btn'),
          tooltip: _castDevice == null ? '投屏' : '投屏中',
          onPressed: _castDevice == null && !_isResolving
              ? _pickCastDevice
              : null,
          icon: Icon(
            _castDevice == null
                ? Icons.cast_rounded
                : Icons.cast_connected_rounded,
            color: _castDevice == null ? Colors.white : CupoColors.success,
          ),
        ),
    ];
    final badges = <Widget>[
      if (_castDevice == null) ...[
        ValueListenableBuilder(
          valueListenable: _telemetry,
          builder: (_, badge, _) {
            if (badge.$2.isEmpty) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: badge.$1
                      ? CupoColors.gold.withValues(alpha: 0.22)
                      : Colors.white.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: badge.$1
                        ? CupoColors.gold.withValues(alpha: 0.5)
                        : CupoColors.hairline,
                  ),
                ),
                child: Text(
                  badge.$2,
                  style: TextStyle(
                    color: badge.$1 ? CupoColors.gold : CupoColors.textPrimary,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            );
          },
        ),
        if (_showMediaBadges && _hwdecBadge != null && !_isNativeEdrActive)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: InkWell(
              key: const Key('player_hwdec_badge'),
              onTap: () => unawaited(_showHwdecSheet()),
              borderRadius: BorderRadius.circular(8),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: CupoColors.hairline),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _hwdecBadge!,
                      style: const TextStyle(color: Colors.white, fontSize: 11),
                    ),
                    const SizedBox(width: 2),
                    const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 13,
                      color: Colors.white,
                    ),
                  ],
                ),
              ),
            ),
          ),
        // v1.2.8: top 直链 chip removed; bottom 线路 is the only entry.
      ],
    ];
    final compact = MediaQuery.sizeOf(context).width < 600;
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xD90A0B0E), Color(0x000A0B0E)],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: compact
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Row(children: controls),
                    Wrap(
                      alignment: WrapAlignment.start,
                      runSpacing: 4,
                      children: badges,
                    ),
                  ],
                )
              : Row(children: [...controls, ...badges]),
        ),
      ),
    );
  }

  Widget _buildBottomBar() {
    final isTv = CupoDeviceProfile.isTvMode(context);
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xE60A0B0E), Color(0x990A0B0E), Color(0x000A0B0E)],
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildMediaBadgeRow(),
              ValueListenableBuilder(
                valueListenable: _timeline,
                builder: (_, progress, _) {
                  final totalMs = progress.duration.inMilliseconds.toDouble();
                  final currentMs =
                      progress.preview ??
                      progress.position.inMilliseconds.toDouble().clamp(
                        0.0,
                        totalMs,
                      );
                  return Row(
                    children: [
                      Text(
                        formatPlaybackTime(currentMs.round()),
                        style: const TextStyle(
                          color: CupoColors.textPrimary,
                          fontSize: 12,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                      Expanded(
                        child: ExcludeFocus(
                          excluding: isTv,
                          child: Slider(
                            value: totalMs > 0
                                ? currentMs.clamp(0.0, totalMs)
                                : 0.0,
                            max: totalMs > 0 ? totalMs : 1.0,
                            secondaryTrackValue: progress
                                .buffered
                                .inMilliseconds
                                .toDouble()
                                .clamp(0.0, totalMs),
                            onChangeStart: (v) {
                              _cancelNextEpisodeCountdown();
                              _isDraggingSlider = true;
                              _dragSliderMs = v;
                              _publishProgress();
                              _osdTimer?.cancel();
                            },
                            onChanged: (v) {
                              _dragSliderMs = v;
                              _publishProgress();
                            },
                            onChangeEnd: (v) {
                              _isDraggingSlider = false;
                              _publishProgress();
                              unawaited(
                                _seekToPosition(
                                  Duration(milliseconds: v.round()),
                                  exact: true,
                                ),
                              );
                              _scheduleOsdAutoHide();
                            },
                          ),
                        ),
                      ),
                      Text(
                        formatPlaybackTime(progress.duration.inMilliseconds),
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 4),
              FocusTraversalGroup(
                policy: OrderedTraversalPolicy(),
                child: Row(
                  children: [
                    ValueListenableBuilder(
                      valueListenable: _playing,
                      builder: (_, playing, _) => Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _OsdPillButton(
                            key: const ValueKey('player_osd_prev_ep_btn'),
                            label: MediaQuery.sizeOf(context).width < 360
                                ? ''
                                : '上一集',
                            icon: Icons.skip_previous,
                            enabled: _episodeIndex > 0,
                            onTap: () => _playEpisode(_episodeIndex - 1),
                          ),
                          const SizedBox(width: 8),
                          _OsdPillButton(
                            key: const ValueKey('player_osd_play_pause_btn'),
                            focusNode: _osdPrimaryFocusNode,
                            label: playing ? '暂停' : '播放',
                            icon: playing ? Icons.pause : Icons.play_arrow,
                            onTap: () => unawaited(_togglePlayOrPause()),
                          ),
                          const SizedBox(width: 8),
                          _OsdPillButton(
                            key: const ValueKey('player_osd_next_ep_btn'),
                            label: MediaQuery.sizeOf(context).width < 360
                                ? ''
                                : '下一集',
                            icon: Icons.skip_next,
                            enabled: _hasNextEpisode,
                            onTap: () => _playEpisode(_episodeIndex + 1),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_isDesktop && !isTv) ...[
                      IconButton(
                        onPressed: _toggleMute,
                        icon: Icon(
                          _volume <= 0.5
                              ? Icons.volume_off_rounded
                              : Icons.volume_up_rounded,
                          size: 21,
                          color: CupoColors.textPrimary,
                        ),
                        tooltip: '静音 (M)',
                      ),
                      SizedBox(
                        width: MediaQuery.sizeOf(context).width >= 640
                            ? 104
                            : 16,
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 3,
                            activeTrackColor: CupoColors.red,
                            inactiveTrackColor: Colors.white.withValues(
                              alpha: 0.24,
                            ),
                            thumbColor: Colors.white,
                            overlayColor: CupoColors.red.withValues(
                              alpha: 0.18,
                            ),
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 6,
                            ),
                            overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 13,
                            ),
                          ),
                          child: Slider(
                            key: const ValueKey('player_osd_volume_slider'),
                            value: _volume.clamp(0.0, _volumeMax.toDouble()),
                            max: _volumeMax.toDouble(),
                            onChanged: (v) {
                              if (v > 0) _lastNonZeroVolume = v;
                              unawaited(_setPlaybackVolume(v));
                              _wakeOsd();
                            },
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 40,
                        child: Text(
                          '${_volume.round()}%',
                          key: const ValueKey('player_osd_volume_percent'),
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            color: _volume > 100
                                ? CupoColors.red
                                : CupoColors.textPrimary,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ...[
                                if (_canSwitchQualityOrRoute) ...[
                                  _OsdPillButton(
                                    key: const ValueKey(
                                      'player_osd_quality_btn',
                                    ),
                                    label: _variants.length > 1 ? '清晰度' : '线路',
                                    onTap: _showQualityAndRouteSheet,
                                  ),
                                  const SizedBox(width: 8),
                                ],
                                _OsdPillButton(
                                  key: const ValueKey('player_osd_speed_btn'),
                                  label: '${_speed}x',
                                  onTap: _showSpeedSheet,
                                ),
                                const SizedBox(width: 8),
                                _OsdPillButton(
                                  key: const ValueKey('player_osd_danmaku_btn'),
                                  label: '弹幕',
                                  icon: Icons.chat_bubble_outline,
                                  onTap: _showDanmakuSettingsSheet,
                                ),
                                const SizedBox(width: 8),
                                _OsdPillButton(
                                  key: const ValueKey('player_osd_tracks_btn'),
                                  label: '音轨/字幕',
                                  onTap: () => unawaited(_showTracksDialog()),
                                ),
                                const SizedBox(width: 8),
                              ],

                              _OsdPillButton(
                                key: const ValueKey('player_osd_aspect_btn'),
                                focusNode: _osdAspectFocusNode,
                                label: _aspectLabel,
                                highlighted:
                                    _aspectMode !=
                                    PlayerAspectSpec.fitOriginal.id,
                                onTap: _cycleAspectRatio,
                              ),
                              const SizedBox(width: 8),
                              _OsdPillButton(
                                key: const ValueKey('player_osd_drawer_btn'),
                                label: '选集',
                                onTap: () => unawaited(_showEpisodeDrawer()),
                              ),
                              const SizedBox(width: 8),
                              _OsdPillButton(
                                key: const ValueKey('player_osd_more_btn'),
                                label: '更多',
                                onTap: _showMoreSheet,
                              ),
                              if (_isDesktop && !isTv) ...[
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: 36,
                                  height: 36,
                                  child: IconButton(
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 36,
                                      height: 36,
                                    ),
                                    onPressed: _toggleDesktopFullscreen,
                                    icon: Icon(
                                      _isDesktopFullscreen
                                          ? Icons.fullscreen_exit_rounded
                                          : Icons.fullscreen_rounded,
                                      color: Colors.white,
                                      size: 23,
                                    ),
                                    tooltip: '全屏 (F)',
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (isTv && _showOsd)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    '方向键选择 · 确认打开 · 频道键切集 · 返回隐藏',
                    key: Key('player_tv_remote_hint'),
                    style: TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNativeAppleEdrSurface() {
    final Widget platformView;
    if (!kIsWeb && Platform.isIOS) {
      platformView = const IgnorePointer(
        child: UiKitView(viewType: _nativeEdrViewType),
      );
    } else if (!kIsWeb && Platform.isMacOS) {
      platformView = const IgnorePointer(
        child: AppKitView(viewType: _nativeEdrViewType),
      );
    } else {
      platformView = const SizedBox.shrink();
    }

    final ratio = _videoAspectRatio;
    if (ratio != null) {
      return AspectRatio(aspectRatio: ratio, child: platformView);
    }
    return SizedBox.expand(child: platformView);
  }

  String _formatAudioTrackLabel(AudioTrack track) {
    final parts = <String>[
      if ((track.title ?? '').trim().isNotEmpty) track.title!.trim(),
      if ((track.language ?? '').trim().isNotEmpty) track.language!.trim(),
    ];
    return parts.isNotEmpty ? parts.join(' · ') : '音轨 ${track.id}';
  }

  String _formatSubtitleTrackLabel(SubtitleTrack track) {
    return SubtitleSupport.formatTrackLabel(
      _describeSubtitleTrack(track),
      supportsPgsDecoder: _supportsPgsDecoder,
    );
  }
}

class _OsdPillButton extends StatelessWidget {
  const _OsdPillButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.highlighted = false,
    this.enabled = true,
    this.focusNode,
  });

  final String label;
  final IconData? icon;
  final VoidCallback onTap;
  final bool highlighted;
  final bool enabled;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      focusNode: focusNode,
      ensureVisibleOnFocus: true,
      onTap: enabled ? onTap : null,
      builder: (_, focused, hovered) => AnimatedScale(
        scale: focused ? 1.05 : 1.0,
        duration: const Duration(milliseconds: 120),
        child: AnimatedContainer(
          height: 36,
          alignment: Alignment.center,
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: highlighted
                ? CupoColors.red.withValues(alpha: focused ? 0.96 : 0.82)
                : (focused || hovered
                      ? (enabled ? Colors.white : Colors.white38).withValues(
                          alpha: 0.24,
                        )
                      : (enabled ? Colors.white : Colors.white38).withValues(
                          alpha: 0.12,
                        )),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: focused
                  ? (enabled ? Colors.white : Colors.white38)
                  : (highlighted ? CupoColors.red : CupoColors.hairline),
              width: focused ? 2.2 : 1.0,
            ),
            boxShadow: focused
                ? [
                    BoxShadow(
                      color: (enabled ? Colors.white : Colors.white38)
                          .withValues(alpha: 0.28),
                      blurRadius: 10,
                    ),
                  ]
                : const [],
          ),
          child: icon != null
              ? Tooltip(
                  message: label,
                  child: Icon(
                    icon,
                    color: (enabled ? Colors.white : Colors.white38),
                    size: 26,
                  ),
                )
              : Text(
                  label,
                  style: TextStyle(
                    color: (enabled ? Colors.white : Colors.white38),
                    fontSize: 12,
                    fontWeight: focused || highlighted
                        ? FontWeight.w700
                        : FontWeight.w600,
                  ),
                ),
        ),
      ),
    );
  }
}

class _DanmuSearchPage extends StatefulWidget {
  const _DanmuSearchPage({
    required this.initialKeyword,
    required this.currentEpisode,
    required this.onSearch,
  });
  final String initialKeyword;
  final int currentEpisode;
  final Future<List<DanmakuCandidate>> Function(String keyword) onSearch;
  @override
  State<_DanmuSearchPage> createState() => _DanmuSearchPageState();
}

class _DanmuSearchPageState extends State<_DanmuSearchPage> {
  late final TextEditingController _ctrl = TextEditingController(
    text: widget.initialKeyword,
  );
  bool _loading = false;
  bool _searched = false;
  String? _error;
  List<DanmakuCandidate> _candidates = const [];
  String? _platform;
  DanmakuCandidate? _preview;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _search());
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final kw = _ctrl.text.trim();
    if (kw.isEmpty || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.onSearch(kw);
      if (!mounted) return;
      final platforms = <String>[];
      for (final c in list) {
        final p = DanmakuCandidate.candidatePlatformOf(c);
        if (!platforms.contains(p)) platforms.add(p);
      }
      setState(() {
        _candidates = list;
        _searched = true;
        _loading = false;
        if (_platform == null || !platforms.contains(_platform)) {
          _platform = platforms.isEmpty ? null : platforms.first;
          _preview =
              list
                  .where(
                    (c) =>
                        DanmakuCandidate.candidatePlatformOf(c) == _platform &&
                        c.episodeNumber == widget.currentEpisode,
                  )
                  .firstOrNull ??
              list
                  .where(
                    (c) => DanmakuCandidate.candidatePlatformOf(c) == _platform,
                  )
                  .firstOrNull;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _searched = true;
        _error = '$e';
      });
    }
  }

  String _fullTitle(DanmakuCandidate c) {
    final name = c.episodeName.trim();
    if (name.isEmpty || name == c.title) return c.title;
    if ((c.episodeNumber ?? 0) > 0 && !name.startsWith('第${c.episodeNumber}')) {
      return '第${c.episodeNumber}集 $name';
    }
    return name;
  }

  bool _isMovieGroup(List<DanmakuCandidate> list) =>
      list.length == 1 &&
      (list.first.episodeNumber ?? 0) <= 0 &&
      !list.first.episodeName.contains('期');

  String _cellLabel(DanmakuCandidate c, bool movie) {
    if (movie) return '加载';
    final name = c.episodeName.trim();
    final variety = RegExp(r'(\d+)\s*期\s*(上|中|下)?').firstMatch(name);
    if (variety != null) {
      return '${variety.group(1)}期${variety.group(2) ?? ''}';
    }
    if (name.contains('上') || name.contains('中') || name.contains('下')) {
      final part = RegExp(r'(上|中|下)').firstMatch(name)?.group(1) ?? '';
      final num = RegExp(r'\d+').firstMatch(name)?.group(0) ?? '';
      if (num.isNotEmpty) return '$num$part';
    }
    if ((c.episodeNumber ?? 0) > 0) return '${c.episodeNumber}';
    return name.isEmpty ? '加载' : name;
  }

  @override
  Widget build(BuildContext context) {
    final platforms = <String>[];
    for (final c in _candidates) {
      final p = DanmakuCandidate.candidatePlatformOf(c);
      if (!platforms.contains(p)) platforms.add(p);
    }
    final shown = _candidates
        .where((c) => DanmakuCandidate.candidatePlatformOf(c) == _platform)
        .toList();
    final byTitle = <String, List<DanmakuCandidate>>{};
    final mq = MediaQuery.of(context);
    final isPhone = mq.size.shortestSide < 600;
    final gridDelegate = isPhone
        ? SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: mq.orientation == Orientation.landscape ? 10 : 5,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            mainAxisExtent: 44,
          )
        : const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 92,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            mainAxisExtent: 44,
          );
    for (final c in shown) {
      byTitle.putIfAbsent(c.title, () => []).add(c);
    }
    for (final list in byTitle.values) {
      list.sort(
        (a, b) => (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0),
      );
    }
    return Scaffold(
      backgroundColor: const Color(0xFF111111),
      appBar: AppBar(
        backgroundColor: const Color(0xFF111111),
        foregroundColor: Colors.white,
        title: const Text('弹幕搜索'),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _ctrl,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        hintText: '输入剧名搜索弹幕',
                        hintStyle: TextStyle(color: Colors.white38),
                        prefixIcon: Icon(
                          Icons.search_rounded,
                          color: Colors.white54,
                        ),
                        filled: true,
                        fillColor: Color(0xFF1E1E1E),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.all(Radius.circular(12)),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onSubmitted: (_) => _search(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton(
                    onPressed: _loading ? null : _search,
                    child: const Text('搜索'),
                  ),
                ],
              ),
            ),
            if (platforms.isNotEmpty)
              SizedBox(
                height: 44,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: platforms.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (_, i) {
                    final p = platforms[i];
                    final count = _candidates
                        .where(
                          (c) => DanmakuCandidate.candidatePlatformOf(c) == p,
                        )
                        .length;
                    return ChoiceChip(
                      label: Text(
                        p.isEmpty ? '其他（接口未提供平台字段） · $count' : '$p · $count',
                      ),
                      selected: _platform == p,
                      onSelected: (_) => setState(() => _platform = p),
                    );
                  },
                ),
              ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                  ? Center(
                      child: Text(
                        '搜索失败：$_error',
                        style: const TextStyle(color: Colors.white70),
                      ),
                    )
                  : !_searched || shown.isEmpty
                  ? const Center(
                      child: Text(
                        '未找到弹幕，换个剧名试试',
                        style: TextStyle(color: Colors.white54),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                      children: [
                        for (final entry in byTitle.entries) ...[
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            child: Text(
                              entry.key,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (_preview != null &&
                              entry.value.contains(_preview))
                            Container(
                              width: double.infinity,
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                border: Border.all(
                                  color: Colors.redAccent,
                                  width: 1.5,
                                ),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                _fullTitle(_preview!),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          GridView.builder(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            gridDelegate: _isMovieGroup(entry.value)
                                ? const SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: 1,
                                    mainAxisExtent: 52,
                                  )
                                : gridDelegate,
                            itemCount: entry.value.length,
                            itemBuilder: (_, i) {
                              final c = entry.value[i];
                              final current =
                                  c.episodeNumber == widget.currentEpisode;
                              final movie = _isMovieGroup(entry.value);
                              final label = _cellLabel(c, movie);
                              final selected = identical(c, _preview);
                              return GestureDetector(
                                onLongPress: () => setState(() => _preview = c),
                                child: OutlinedButton(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: current
                                        ? Colors.black
                                        : Colors.white,
                                    backgroundColor: current
                                        ? Theme.of(context).colorScheme.primary
                                        : const Color(0xFF1E1E1E),
                                    side: BorderSide(
                                      color: selected
                                          ? Colors.redAccent
                                          : current
                                          ? Theme.of(context)
                                                .colorScheme
                                                .primary
                                          : Colors.white24,
                                      width: selected ? 1.5 : 1,
                                    ),
                                    padding: EdgeInsets.zero,
                                  ),
                                  onPressed: () {
                                    setState(() => _preview = c);
                                    Navigator.of(context).pop(c);
                                  },
                                  child: Text(
                                    label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 13),
                                  ),
                                ),
                              );
                            },
                          ),
                        ],
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
