import 'package:material_ui/material_ui.dart';

/// Typed keys + pure value mapping for the 播放器与弹幕 settings group.
///
/// The settings page persists these through `StorageService`'s generic
/// `cupox.setting.` prefix; `PlayerPage` consumes them through the typed
/// getters on `StorageService`. Keeping the mapping here (instead of inline
/// string parsing in the player) makes every option unit-testable.
abstract final class PlayerSettingKeys {
  static const aspectFill = 'player.aspect_fill';
  static const preferLandscape = 'player.prefer_landscape';
  static const subtitleSize = 'player.subtitle_size';
  static const subtitleOpacity = 'player.subtitle_opacity';
  static const subtitleColor = 'player.subtitle_color';
  static const subtitleBorder = 'player.subtitle_border';
  static const subtitleBackground = 'player.subtitle_background';
  static const subtitleBottom = 'player.subtitle_bottom';
  static const seekSeconds = 'player.seek_seconds';
  static const longPressSpeed = 'player.long_press_speed';
  static const backgroundPause = 'player.background_pause';
  static const resumePrompt = 'player.resume_prompt';
  static const rememberProgress = 'player.remember_progress';
  static const autoNextEpisode = 'player.auto_next_episode';
  static const autoSkipIntroOutro = 'player.auto_skip_intro_outro';
  static const systemVolume = 'player.system_volume';
  static const preloadNext = 'player.preload_next';
  static const preloadTrigger = 'player.preload_trigger';
  static const preloadWifiOnly = 'player.preload_wifi_only';
  static const bufferLimit = 'player.buffer_limit';
  static const backBuffer = 'player.back_buffer';
  static const showInfo = 'player.show_info';
  static const showMediaBadges = 'player.show_media_badges';
  static const showTitleLogo = 'player.show_title_logo';
  // Kernel advanced (all really forwarded to libmpv properties).
  static const hwdecMode = 'player.hwdec_mode';
  static const mpvCache = 'player.mpv_cache';
  static const mpvDiskCache = 'player.mpv_disk_cache';
  static const mpvNetworkTimeout = 'player.mpv_network_timeout';
  static const mpvFramedrop = 'player.mpv_framedrop';
  static const mpvVolumeMax = 'player.mpv_volume_max';
}

enum PlayerNetworkKind { wifiOrWired, cellular, unknown }

abstract final class PlayerSettings {
  // --- 画面填充 -------------------------------------------------------------
  /// Settings value -> `PlayerAspectSpec.id`.
  static String aspectFillToSpecId(String? value) => switch (value) {
    'fill' => 'cover', // 填充裁剪
    'stretch' => 'fill', // 拉伸铺满
    _ => 'fit', // fit 适应屏幕 / original 原始比例
  };

  /// `PlayerAspectSpec.id` -> settings value (for keeping both rows in sync).
  static String specIdToAspectFill(String specId) => switch (specId) {
    'cover' => 'fill',
    'fill' => 'stretch',
    _ => 'fit',
  };

  // --- 字幕大小 / 透明度 / 样式 ---------------------------------------------
  static double subtitleSizeScale(String? value) => switch (value) {
    'small' => 0.85,
    'large' => 1.2,
    'xlarge' => 1.4,
    _ => 1.0, // medium
  };

  static String subtitleScaleToSizeKey(double scale) {
    if (scale < 0.93) return 'small';
    if (scale < 1.1) return 'medium';
    if (scale < 1.3) return 'large';
    return 'xlarge';
  }

  static double subtitleOpacity(String? value) {
    final percent = int.tryParse(value ?? '') ?? 100;
    return percent.clamp(30, 100) / 100.0;
  }

  static Color subtitleColor(String? value, {double opacity = 1.0}) {
    final base = switch (value) {
      'yellow' => const Color(0xFFFFE14D),
      'cyan' => const Color(0xFF7DE8FF),
      'green' => const Color(0xFF8DFF9A),
      _ => Colors.white,
    };
    return base.withValues(alpha: opacity.clamp(0.0, 1.0));
  }

  /// mpv `sub-color` in `#AARRGGBB` form (alpha carries the opacity setting
  /// into libmpv's own ASS/PGS rendering, not just the Flutter overlay).
  static String mpvSubtitleColor(String? value, {double opacity = 1.0}) {
    final color = subtitleColor(value, opacity: opacity);
    String hex(double channel) =>
        (channel * 255).round().clamp(0, 255).toRadixString(16).padLeft(2, '0');
    return '#${hex(color.a)}${hex(color.r)}${hex(color.g)}${hex(color.b)}'
        .toUpperCase();
  }

  /// mpv `sub-border-size`; the Flutter overlay mirrors it with shadows.
  static double subtitleBorderSize(String? value) => switch (value) {
    'none' => 0,
    'thick' => 4,
    _ => 2, // thin
  };

  static List<Shadow> subtitleShadows(String? border) => switch (border) {
    'none' => const [],
    'thick' => const [
      Shadow(color: Colors.black, blurRadius: 2, offset: Offset(1.5, 1.5)),
      Shadow(color: Colors.black, blurRadius: 2, offset: Offset(-1.5, -1.5)),
      Shadow(color: Colors.black, blurRadius: 6),
    ],
    _ => const [Shadow(color: Colors.black, blurRadius: 8)],
  };

  /// Flutter overlay text background; `null` = no box.
  static Color? subtitleBackgroundColor(String? value) => switch (value) {
    'translucent' => const Color(0x80000000),
    'solid' => const Color(0xE6000000),
    _ => null,
  };

  /// mpv `sub-back-color` (`#AARRGGBB`).
  static String mpvSubtitleBackColor(String? value) => switch (value) {
    'translucent' => '#80000000',
    'solid' => '#E6000000',
    _ => '#00000000',
  };

  /// 底部位置档位 -> Flutter overlay bottom margin (px). Kept in sync with
  /// the persisted `subtitleBottomMargin` used by the in-player sheet.
  static double subtitleBottomMargin(String? value) => switch (value) {
    'low' => 24,
    'high' => 72,
    _ => 36, // default
  };

  static String subtitleMarginToBottomKey(double margin) {
    if (margin < 30) return 'low';
    if (margin > 54) return 'high';
    return 'default';
  }

  // --- 跳转 / 倍速 -----------------------------------------------------------
  static int seekSeconds(String? value) {
    final parsed = int.tryParse(value ?? '') ?? 10;
    return const {5, 10, 15, 30}.contains(parsed) ? parsed : 10;
  }

  static double longPressSpeed(String? value) {
    final parsed = double.tryParse(value ?? '') ?? 2.0;
    return {1.5, 2.0, 3.0}.contains(parsed) ? parsed : 2.0;
  }

  static String formatSpeed(double speed) =>
      speed == speed.roundToDouble() ? '${speed.round()}.0x' : '${speed}x';

  // --- 预加载 / 缓冲 ---------------------------------------------------------
  static int preloadTriggerPercent(String? value) {
    final parsed = int.tryParse(value ?? '') ?? 80;
    return const {70, 80, 90}.contains(parsed) ? parsed : 80;
  }

  /// Explicit 前向缓冲上限 seconds, or `null` for 自动 (device profile).
  static int? bufferLimitSecs(String? value) {
    final parsed = int.tryParse(value ?? '');
    return const {30, 60, 120, 300}.contains(parsed) ? parsed : null;
  }

  /// Explicit 向后缓冲 seconds, or `null` for 自动 (device profile).
  static int? backBufferSecs(String? value) {
    final parsed = int.tryParse(value ?? '');
    return const {10, 30, 60, 120}.contains(parsed) ? parsed : null;
  }

  /// Effective mpv buffer numbers: an explicit seconds choice drives
  /// `cache-secs`/`demuxer-readahead-secs` directly and scales the demuxer
  /// byte caps off the device profile (capped at 2x profile so a 300s choice
  /// on a low-memory TV cannot OOM; mpv then simply stops at the byte cap).
  /// 向后缓冲 converts at ~1 MiB/s (8 Mbps) with the same 2x cap.
  static ({
    int cacheSecs,
    int demuxerMaxBytes,
    int demuxerBackBytes,
    int playerBufferBytes,
  })
  effectiveBuffers({
    required ({
      int cacheSecs,
      int demuxerMaxBytes,
      int demuxerBackBytes,
      int playerBufferBytes,
    })
    profile,
    int? bufferLimitSecs,
    int? backBufferSecs,
  }) {
    const mb = 1024 * 1024;
    final cacheSecs = bufferLimitSecs ?? profile.cacheSecs;
    var demuxerMax = profile.demuxerMaxBytes;
    var playerBuffer = profile.playerBufferBytes;
    if (bufferLimitSecs != null && profile.cacheSecs > 0) {
      demuxerMax = (profile.demuxerMaxBytes * cacheSecs ~/ profile.cacheSecs)
          .clamp(16 * mb, profile.demuxerMaxBytes * 2);
      playerBuffer =
          (profile.playerBufferBytes * cacheSecs ~/ profile.cacheSecs).clamp(
            16 * mb,
            profile.playerBufferBytes * 2,
          );
    }
    final demuxerBack = backBufferSecs == null
        ? profile.demuxerBackBytes
        : (backBufferSecs * mb).clamp(4 * mb, profile.demuxerBackBytes * 2);
    return (
      cacheSecs: cacheSecs,
      demuxerMaxBytes: demuxerMax,
      demuxerBackBytes: demuxerBack,
      playerBufferBytes: playerBuffer,
    );
  }

  /// Classifies the active network from OS interface names. Presence of a
  /// Wi-Fi/wired interface wins (phones keep a cellular interface listed
  /// while on Wi-Fi); cellular-only means 移动网络. Unknown (desktop VMs,
  /// interface list unavailable) is treated as unmetered by the caller so
  /// preloading is never silently dead.
  static PlayerNetworkKind classifyNetwork(Iterable<String> interfaceNames) {
    var cellular = false;
    for (final raw in interfaceNames) {
      final name = raw.toLowerCase();
      if (name.contains('wlan') ||
          name.contains('wi-fi') ||
          name.contains('wifi') ||
          name == 'en0' ||
          name.startsWith('eth') ||
          name.startsWith('en')) {
        return PlayerNetworkKind.wifiOrWired;
      }
      if (name.startsWith('pdp_ip') ||
          name.startsWith('rmnet') ||
          name.startsWith('ccmni') ||
          name.startsWith('wwan') ||
          name.contains('cellular')) {
        cellular = true;
      }
    }
    return cellular ? PlayerNetworkKind.cellular : PlayerNetworkKind.unknown;
  }

  static bool preloadAllowedOnNetwork({
    required bool wifiOnly,
    required PlayerNetworkKind kind,
  }) => !wifiOnly || kind != PlayerNetworkKind.cellular;

  // --- 内核高级 --------------------------------------------------------------
  /// mpv `hwdec` value for the 高级解码模式 choice. `auto` follows the
  /// existing 硬件解码 switch + platform default.
  static String hwdecValue(
    String? mode, {
    required bool hardwareDecode,
    required bool isAndroid,
    required bool isApple,
    required bool isWindows,
  }) {
    switch (mode) {
      case 'software':
        return 'no';
      case 'copy':
        if (isAndroid) return 'mediacodec-copy';
        if (isApple) return 'videotoolbox-copy';
        if (isWindows) return 'd3d11va-copy';
        return 'auto-copy';
      case 'direct':
        if (isAndroid) return 'mediacodec';
        if (isApple) return 'videotoolbox';
        if (isWindows) return 'd3d11va';
        return 'auto-safe';
      default: // auto
        if (!hardwareDecode) return 'no';
        return isAndroid ? 'mediacodec,mediacodec-copy' : 'auto-safe';
    }
  }

  static int networkTimeoutSecs(String? value) {
    final parsed = int.tryParse(value ?? '') ?? 20;
    return const {10, 20, 30, 60}.contains(parsed) ? parsed : 20;
  }

  static String framedrop(String? value) =>
      const {'no', 'vo', 'decoder'}.contains(value) ? value! : 'vo';

  static int volumeMax(String? value) {
    final parsed = int.tryParse(value ?? '') ?? 130;
    return const {100, 130, 150}.contains(parsed) ? parsed : 130;
  }

  /// mpv `alang`/`slang` list for a preferred language tag; `null` keeps
  /// the built-in default list.
  static String? mpvLanguageList(String preferredLang) =>
      switch (preferredLang.trim().toLowerCase()) {
        'zh' => 'zh,chi,zho,chs,zh-CN,zh-Hans,cht,zh-TW,zh-Hant',
        'yue' => 'yue,zh,chi,zho',
        'en' => 'en,eng',
        'ja' => 'ja,jpn',
        'ko' => 'ko,kor',
        '' || 'off' => null,
        final other => other,
      };
}
