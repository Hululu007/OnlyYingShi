/// Danmaku (bullet-comment) core: models, settings, payload parsing,
/// source resolution, title/episode matching, fetching and lane layout.
///
/// Protocol surface (CatPaw / 猫源):
/// * play result `extra.danmaku` — a direct danmaku download URL
///   (Bilibili XML or JSON), extracted by [DanmakuSources.fromPlayPayload].
/// * config `video.danmuSearchUrl` — a danmaku *search page* the shell
///   opens in a WebView; the page pushes the chosen URL back through the
///   `danmuPush` action. See [DanmakuSources.danmuSearchUrlFromConfig] and
///   [DanmakuSources.buildSearchPageUrl]. Some bundles instead expose a
///   JSON search API at that address, so [DanmakuLoader] also tries to
///   fetch it when it does not look like an HTML page.
/// * `danmuPush` action `opt.url` — surfaced today as
///   `PlaybackRegistry.pendingDanmuUrl`; pass it to [DanmakuLoader].
/// * User custom API — a URL template with `{title}` / `{episode}` /
///   `{id}` placeholders, or a bare endpoint that receives query
///   parameters (FongMi/LogVar style `?name=..&episode=..` included).
///
/// This file is UI-free (colors are ARGB ints) so every rule is unit
/// testable; rendering lives in `lib/ui/widgets/danmaku_overlay.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:xml/xml.dart' as xml;

import '../utils/http_client.dart' as cupo_http;
import '../utils/title_cleaner.dart';

// ---------------------------------------------------------------------------
// Modes & display area
// ---------------------------------------------------------------------------

/// How a danmaku item moves / where it is anchored.
enum DanmakuMode {
  /// Right-to-left scrolling (Bilibili mode 1/2/3).
  scroll,

  /// Left-to-right scrolling (Bilibili mode 6).
  reverse,

  /// Fixed at the top (Bilibili mode 5).
  top,

  /// Fixed at the bottom (Bilibili mode 4).
  bottom;

  bool get isScrolling => this == DanmakuMode.scroll || this == reverse;
  bool get isFixed => !isScrolling;
}

/// Fraction of the video height danmaku may occupy (from the top for
/// scrolling/top items, from the bottom for bottom items).
enum DanmakuArea {
  quarter(0.25, '四分之一屏'),
  half(0.5, '半屏'),
  threeQuarter(0.75, '四分之三屏'),
  full(1.0, '全屏');

  const DanmakuArea(this.fraction, this.label);

  final double fraction;
  final String label;

  static DanmakuArea fromValue(Object? value) {
    if (value is num) {
      final v = value > 1 ? value / 100 : value.toDouble();
      if (v <= 0.3) return DanmakuArea.quarter;
      if (v <= 0.6) return DanmakuArea.half;
      if (v <= 0.85) return DanmakuArea.threeQuarter;
      return DanmakuArea.full;
    }
    return switch (value?.toString().trim().toLowerCase()) {
      'quarter' || '1/4' || '25%' || '四分之一屏' => DanmakuArea.quarter,
      'threequarter' ||
      'three_quarter' ||
      '3/4' ||
      '75%' ||
      '四分之三屏' => DanmakuArea.threeQuarter,
      'full' || '1' || '100%' || '全屏' => DanmakuArea.full,
      _ => DanmakuArea.half,
    };
  }
}

// ---------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------

/// Where danmaku is loaded from.
enum DanmakuSourceMode {
  /// Cat-source danmaku first, custom API as fallback.
  auto('自动（猫源优先）'),

  /// Only cat-source bundled danmaku (play extra / danmuPush / search).
  cat('仅猫源自带'),

  /// Only the user-configured external API ([DanmakuSettings.customApiUrl]).
  custom('仅外接弹幕源');

  const DanmakuSourceMode(this.label);
  final String label;

  static DanmakuSourceMode fromValue(Object? value) =>
      switch (value?.toString().trim().toLowerCase()) {
        'cat' || 'bundle' || 'builtin' => DanmakuSourceMode.cat,
        'custom' || 'api' || 'external' => DanmakuSourceMode.custom,
        _ => DanmakuSourceMode.auto,
      };
}

/// How item colors are rendered.
enum DanmakuColorMode {
  /// Keep the color each item carries from its source.
  original('原色'),

  /// Force every item white.
  white('白色'),

  /// Force every item to [DanmakuSettings.customColorArgb].
  custom('自定义'),

  /// Deterministic per-item rainbow hue (五彩斑斓).
  rainbow('五彩斑斓');

  const DanmakuColorMode(this.label);
  final String label;

  static DanmakuColorMode fromValue(Object? value) =>
      switch (value?.toString().trim().toLowerCase()) {
        'white' => DanmakuColorMode.white,
        'custom' => DanmakuColorMode.custom,
        'rainbow' || 'colorful' || '五彩斑斓' => DanmakuColorMode.rainbow,
        _ => DanmakuColorMode.original,
      };
}

/// Text outline (shadow) strength.
enum DanmakuStrokeLevel {
  none('无'),
  light('轻'),
  strong('强');

  const DanmakuStrokeLevel(this.label);
  final String label;

  static DanmakuStrokeLevel fromValue(Object? value) =>
      switch (value?.toString().trim().toLowerCase()) {
        'none' || 'off' || '0' => DanmakuStrokeLevel.none,
        'strong' || 'heavy' || '2' => DanmakuStrokeLevel.strong,
        _ => DanmakuStrokeLevel.light,
      };
}

/// Decoration applied to fancy （花样） danmaku.
enum DanmakuFancyStyle {
  /// Rounded accent pill behind the text.
  badge('徽章底色'),

  /// Colored glow shadows around the text.
  glow('彩色光晕'),

  /// Rainbow hue text, bold.
  rainbow('五彩文字'),

  /// Rounded outline frame around the text.
  frame('描边边框');

  const DanmakuFancyStyle(this.label);
  final String label;

  static DanmakuFancyStyle fromValue(Object? value) =>
      switch (value?.toString().trim().toLowerCase()) {
        'glow' => DanmakuFancyStyle.glow,
        'rainbow' => DanmakuFancyStyle.rainbow,
        'frame' || 'outline' => DanmakuFancyStyle.frame,
        _ => DanmakuFancyStyle.badge,
      };
}

/// One user-added external danmaku API (增删改/启停/排序).
class DanmakuApiSource {
  const DanmakuApiSource({
    this.name = '',
    required this.url,
    this.enabled = true,
  });
  final String name;
  final String url;
  final bool enabled;
  String get displayName => name.trim().isEmpty ? url : name.trim();
  DanmakuApiSource copyWith({String? name, String? url, bool? enabled}) =>
      DanmakuApiSource(
        name: name ?? this.name,
        url: url ?? this.url,
        enabled: enabled ?? this.enabled,
      );
  Map<String, dynamic> toJson() => {
    'name': name,
    'url': url,
    'enabled': enabled,
  };
  factory DanmakuApiSource.fromJson(Object? raw) {
    if (raw is String) return DanmakuApiSource(url: raw);
    if (raw is Map) {
      return DanmakuApiSource(
        name: '${raw['name'] ?? ''}',
        url: '${raw['url'] ?? raw['api'] ?? ''}',
        enabled: raw['enabled'] != false,
      );
    }
    return const DanmakuApiSource(url: '');
  }
  @override
  bool operator ==(Object other) =>
      other is DanmakuApiSource &&
      other.name == name &&
      other.url == url &&
      other.enabled == enabled;
  @override
  int get hashCode => Object.hash(name, url, enabled);
}

/// User danmaku preferences. Persisted by `StorageService`
/// (`danmakuSettings` / `setDanmakuSettings`).
class DanmakuSettings {
  const DanmakuSettings({
    this.enabled = true,
    this.autoLoad = true,
    this.sourceMode = DanmakuSourceMode.auto,
    this.customApiUrl = '',
    this.customApis = const [],
    this.opacity = 0.85,
    this.fontSize = 15.0,
    this.speed = 1.0,
    this.blockedWords = const [],
    this.area = DanmakuArea.half,
    this.areaPercent,
    this.maxOnScreen = 30,
    this.maxLines = 0,
    this.topMargin = 0,
    this.lineSpacing = 1.0,
    this.delaySeconds = 0,
    this.showScroll = true,
    this.showTop = true,
    this.showBottom = true,
    this.colorMode = DanmakuColorMode.original,
    this.customColorArgb = 0xFFFFCC00,
    this.bold = true,
    this.strokeLevel = DanmakuStrokeLevel.light,
    this.fancyEnabled = false,
    this.fancyProbability = 0.1,
    this.fancyStyle = DanmakuFancyStyle.badge,
    this.fancyRoleName = '',
  });

  /// Master switch. When false the loader returns nothing and the
  /// overlay renders nothing.
  final bool enabled;

  /// Load danmaku automatically when playback starts. When false,
  /// danmaku only loads on an explicit manual request (player toggle /
  /// search page), never by itself.
  final bool autoLoad;

  /// Which sources are tried (cat bundle vs external custom API).
  final DanmakuSourceMode sourceMode;

  /// External danmaku source: URL template with `{title}` / `{episode}` /
  /// `{episodeName}` / `{id}` placeholders, or a bare endpoint that
  /// receives `name/title/episode/id` query parameters.
  final String customApiUrl;

  /// Multiple user APIs, tried concurrently in list order (priority).
  final List<DanmakuApiSource> customApis;

  List<DanmakuApiSource> get enabledCustomApis => [
    for (final a in customApis)
      if (a.enabled && a.url.trim().isNotEmpty) a,
    if (customApis.isEmpty && customApiUrl.trim().isNotEmpty)
      DanmakuApiSource(url: customApiUrl.trim()),
  ];

  /// 0.1–1.0.
  final double opacity;

  /// Base font size in logical pixels, 12–36. Per-item source size is
  /// applied as a scale on top of this.
  final double fontSize;

  /// Scroll speed multiplier, 0.5–2.5 (1.0 ≈ 9s crossing time).
  final double speed;

  /// Substrings (case-insensitive) that hide a danmaku item.
  final List<String> blockedWords;

  final DanmakuArea area;
  final int? areaPercent;
  int get effectiveAreaPercent =>
      (areaPercent ?? (area.fraction * 100).round()).clamp(10, 100);
  double get effectiveAreaFraction => effectiveAreaPercent / 100;

  /// Hard cap on simultaneously rendered items (performance guard).
  final int maxOnScreen;

  /// Display line cap for the top lane pool; 0 = derive from [area].
  final int maxLines;

  /// Extra inset (logical px, 0–240) above the first scrolling/top lane.
  final double topMargin;

  /// Lane-height multiplier, 0.8–2.0 (1.0 = fontSize × 1.4 per lane).
  final double lineSpacing;

  /// Whole-track timing shift in seconds, −30–30. Positive delays
  /// danmaku (appears later), negative advances it.
  final double delaySeconds;

  /// Per-mode visibility: scrolling (incl. reverse) / top / bottom.
  final bool showScroll;
  final bool showTop;
  final bool showBottom;

  final DanmakuColorMode colorMode;

  /// Color used when [colorMode] is [DanmakuColorMode.custom] (ARGB).
  final int customColorArgb;

  /// Bold text (w700) vs regular (w400).
  final bool bold;

  final DanmakuStrokeLevel strokeLevel;

  /// Fancy （花样） danmaku: a deterministic [fancyProbability] share of
  /// items gets [fancyStyle] decoration and, when [fancyRoleName] is
  /// non-empty, a `【角色名】` prefix.
  final bool fancyEnabled;

  /// 0–1 share of items decorated when [fancyEnabled].
  final double fancyProbability;

  final DanmakuFancyStyle fancyStyle;

  /// Role name prefixed to fancy items; empty = no prefix.
  final String fancyRoleName;

  static const DanmakuSettings defaults = DanmakuSettings();

  /// Lane height in logical px for the current font size / spacing.
  double get laneHeight =>
      normalized().fontSize * 1.55 * normalized().lineSpacing;

  bool modeVisible(DanmakuMode mode) => switch (mode) {
    DanmakuMode.scroll || DanmakuMode.reverse => showScroll,
    DanmakuMode.top => showTop,
    DanmakuMode.bottom => showBottom,
  };

  /// Stable per-item hash (FNV-1a over time+mode+text) so color and
  /// fancy decisions never flicker between frames or seeks.
  static int itemHash(DanmakuItem item) {
    var hash = 0x811c9dc5;
    final seed = '${item.time.inMilliseconds}|${item.mode.name}|${item.text}';
    for (final unit in seed.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash;
  }

  /// Render color (ARGB, alpha from [opacity]) for [item] under the
  /// current [colorMode]. Rainbow hue is hash-derived per item.
  int colorArgbFor(DanmakuItem item) {
    final s = normalized();
    final rgb = switch (s.colorMode) {
      DanmakuColorMode.original => item.colorArgb & 0xFFFFFF,
      DanmakuColorMode.white => 0xFFFFFF,
      DanmakuColorMode.custom => s.customColorArgb & 0xFFFFFF,
      DanmakuColorMode.rainbow => _hsvToRgb(
        (itemHash(item) % 360).toDouble(),
        0.75,
        1.0,
      ),
    };
    final alpha = (s.opacity.clamp(0.0, 1.0) * 255).round();
    return (alpha << 24) | rgb;
  }

  static int _hsvToRgb(double hue, double saturation, double value) {
    final c = value * saturation;
    final x = c * (1 - ((hue / 60) % 2 - 1).abs());
    final m = value - c;
    final (r, g, b) = switch (hue) {
      < 60 => (c, x, 0.0),
      < 120 => (x, c, 0.0),
      < 180 => (0.0, c, x),
      < 240 => (0.0, x, c),
      < 300 => (x, 0.0, c),
      _ => (c, 0.0, x),
    };
    int channel(double v) => ((v + m) * 255).round().clamp(0, 255);
    return (channel(r) << 16) | (channel(g) << 8) | channel(b);
  }

  /// Whether [item] is drawn as fancy danmaku: deterministic hash
  /// draw against [fancyProbability] (same item, same verdict).
  bool isFancy(DanmakuItem item) {
    final s = normalized();
    if (!s.fancyEnabled || s.fancyProbability <= 0) return false;
    if (s.fancyProbability >= 1) return true;
    return (itemHash(item) % 10000) / 10000 < s.fancyProbability;
  }

  /// Display text for [item]: fancy items get the role-name prefix.
  String displayTextFor(DanmakuItem item) {
    final s = normalized();
    if (!s.isFancy(item) || s.fancyRoleName.isEmpty) return item.text;
    return '【${s.fancyRoleName}】${item.text}';
  }

  /// Item as it should be measured/painted (fancy prefix applied).
  DanmakuItem displayItemFor(DanmakuItem item) {
    final text = displayTextFor(item);
    return text == item.text ? item : item.copyWith(text: text);
  }

  /// Fancy fields back to defaults, everything else untouched.
  DanmakuSettings resetFancy() => copyWith(
    fancyEnabled: defaults.fancyEnabled,
    fancyProbability: defaults.fancyProbability,
    fancyStyle: defaults.fancyStyle,
    fancyRoleName: defaults.fancyRoleName,
  );

  /// Clamps every field into its supported range and normalizes the
  /// blocked-word list (trim, drop empties, dedupe case-insensitively).
  DanmakuSettings normalized() {
    final seen = <String>{};
    final words = <String>[];
    for (final raw in blockedWords) {
      final word = raw.trim();
      if (word.isEmpty || !seen.add(word.toLowerCase())) continue;
      words.add(word);
      if (words.length >= 200) break;
    }
    double clampOr(double v, double lo, double hi, double fallback) =>
        v.isFinite ? v.clamp(lo, hi).toDouble() : fallback;
    return DanmakuSettings(
      enabled: enabled,
      autoLoad: autoLoad,
      sourceMode: sourceMode,
      customApiUrl: customApiUrl.trim(),
      customApis: List.unmodifiable(
        [
          for (final a in customApis)
            if (a.url.trim().isNotEmpty)
              a.copyWith(name: a.name.trim(), url: a.url.trim()),
        ].take(20),
      ),
      opacity: clampOr(opacity, 0.1, 1.0, 0.85),
      fontSize: clampOr(fontSize, 12.0, 24.0, 15),
      speed: clampOr(speed, 0.5, 2.5, 1.0),
      blockedWords: List.unmodifiable(words),
      area: area,
      areaPercent: effectiveAreaPercent,
      maxOnScreen: maxOnScreen.clamp(0, 40),
      maxLines: maxLines.clamp(0, 40),
      topMargin: clampOr(topMargin, 0, 240, 0),
      lineSpacing: clampOr(lineSpacing, 0.8, 2.0, 1.0),
      delaySeconds: clampOr(delaySeconds, -30, 30, 0),
      showScroll: showScroll,
      showTop: showTop,
      showBottom: showBottom,
      colorMode: colorMode,
      customColorArgb: 0xFF000000 | (customColorArgb & 0xFFFFFF),
      bold: bold,
      strokeLevel: strokeLevel,
      fancyEnabled: fancyEnabled,
      fancyProbability: clampOr(fancyProbability, 0, 1, 0.1),
      fancyStyle: fancyStyle,
      fancyRoleName: fancyRoleName.trim().length > 12
          ? fancyRoleName.trim().substring(0, 12)
          : fancyRoleName.trim(),
    );
  }

  DanmakuSettings copyWith({
    bool? enabled,
    bool? autoLoad,
    DanmakuSourceMode? sourceMode,
    String? customApiUrl,
    List<DanmakuApiSource>? customApis,
    double? opacity,
    double? fontSize,
    double? speed,
    List<String>? blockedWords,
    DanmakuArea? area,
    int? areaPercent,
    int? maxOnScreen,
    int? maxLines,
    double? topMargin,
    double? lineSpacing,
    double? delaySeconds,
    bool? showScroll,
    bool? showTop,
    bool? showBottom,
    DanmakuColorMode? colorMode,
    int? customColorArgb,
    bool? bold,
    DanmakuStrokeLevel? strokeLevel,
    bool? fancyEnabled,
    double? fancyProbability,
    DanmakuFancyStyle? fancyStyle,
    String? fancyRoleName,
  }) {
    return DanmakuSettings(
      enabled: enabled ?? this.enabled,
      autoLoad: autoLoad ?? this.autoLoad,
      sourceMode: sourceMode ?? this.sourceMode,
      customApiUrl: customApiUrl ?? this.customApiUrl,
      customApis: customApis ?? this.customApis,
      opacity: opacity ?? this.opacity,
      fontSize: fontSize ?? this.fontSize,
      speed: speed ?? this.speed,
      blockedWords: blockedWords ?? this.blockedWords,
      area: area ?? this.area,
      areaPercent:
          areaPercent ??
          (area == null ? this.areaPercent : (area.fraction * 100).round()),
      maxOnScreen: maxOnScreen ?? this.maxOnScreen,
      maxLines: maxLines ?? this.maxLines,
      topMargin: topMargin ?? this.topMargin,
      lineSpacing: lineSpacing ?? this.lineSpacing,
      delaySeconds: delaySeconds ?? this.delaySeconds,
      showScroll: showScroll ?? this.showScroll,
      showTop: showTop ?? this.showTop,
      showBottom: showBottom ?? this.showBottom,
      colorMode: colorMode ?? this.colorMode,
      customColorArgb: customColorArgb ?? this.customColorArgb,
      bold: bold ?? this.bold,
      strokeLevel: strokeLevel ?? this.strokeLevel,
      fancyEnabled: fancyEnabled ?? this.fancyEnabled,
      fancyProbability: fancyProbability ?? this.fancyProbability,
      fancyStyle: fancyStyle ?? this.fancyStyle,
      fancyRoleName: fancyRoleName ?? this.fancyRoleName,
    ).normalized();
  }

  /// Splits user input (comma / Chinese comma / semicolon / newline
  /// separated) into a blocked-word list.
  static List<String> parseBlockedWords(String raw) {
    return DanmakuSettings(blockedWords: raw.split(RegExp(r'[,，;；\n\r]+')))
        .normalized()
        .blockedWords;
  }

  bool isBlocked(String text) {
    if (blockedWords.isEmpty || text.isEmpty) return false;
    final lower = text.toLowerCase();
    for (final word in blockedWords) {
      if (word.isNotEmpty && lower.contains(word.toLowerCase())) return true;
    }
    return false;
  }

  /// Items with blocked words and hidden modes removed (order kept).
  List<DanmakuItem> filterItems(Iterable<DanmakuItem> items) {
    return items
        .where((item) => modeVisible(item.mode) && !isBlocked(item.text))
        .toList();
  }

  Map<String, dynamic> toJson() {
    final s = normalized();
    return {
      'enabled': s.enabled,
      'autoLoad': s.autoLoad,
      'sourceMode': s.sourceMode.name,
      'customApiUrl': s.customApiUrl,
      'customApis': [for (final a in s.customApis) a.toJson()],
      'opacity': s.opacity,
      'fontSize': s.fontSize,
      'speed': s.speed,
      'blockedWords': s.blockedWords,
      'area': s.area.name,
      'areaPercent': s.effectiveAreaPercent,
      'maxOnScreen': s.maxOnScreen,
      'maxLines': s.maxLines,
      'topMargin': s.topMargin,
      'lineSpacing': s.lineSpacing,
      'delaySeconds': s.delaySeconds,
      'showScroll': s.showScroll,
      'showTop': s.showTop,
      'showBottom': s.showBottom,
      'colorMode': s.colorMode.name,
      'customColorArgb': s.customColorArgb,
      'bold': s.bold,
      'strokeLevel': s.strokeLevel.name,
      'fancyEnabled': s.fancyEnabled,
      'fancyProbability': s.fancyProbability,
      'fancyStyle': s.fancyStyle.name,
      'fancyRoleName': s.fancyRoleName,
    };
  }

  /// Tolerant decode: accepts alternate key spellings, percent opacity,
  /// blocked words as a delimited string, area as name/fraction/percent.
  /// Missing keys (settings saved by older versions) take defaults, so
  /// pre-existing stored JSON keeps working unchanged.
  factory DanmakuSettings.fromJson(Map<String, dynamic> json) {
    Object? pick(List<String> keys) {
      for (final key in keys) {
        if (json.containsKey(key) && json[key] != null) return json[key];
      }
      return null;
    }

    double? asDouble(Object? v) =>
        v is num ? v.toDouble() : double.tryParse('${v ?? ''}'.trim());

    bool asBool(Object? v, bool fallback) => switch (v) {
      bool b => b,
      num n => n != 0,
      String s => !['false', '0', 'off', 'no'].contains(s.trim().toLowerCase()),
      _ => fallback,
    };

    var opacity = asDouble(pick(['opacity', 'alpha']));
    if (opacity != null && opacity > 1) opacity = opacity / 100;

    final rawWords = pick(['blockedWords', 'blockWords', 'blocked', 'filter']);
    final words = switch (rawWords) {
      List list => list.map((e) => e.toString()).toList(),
      String text => parseBlockedWords(text),
      _ => const <String>[],
    };

    // Legacy generic-settings spellings (danmaku.colorful / line_spacing
    // / font_weight) still decode if they ever land in this JSON.
    final colorful = pick(['colorful']);
    final colorModeRaw = pick(['colorMode', 'color']);
    final lineSpacingRaw = pick(['lineSpacing', 'line_spacing']);
    final fontWeightRaw = pick(['fontWeight', 'font_weight']);
    final customColorRaw = pick(['customColorArgb', 'customColor']);

    return DanmakuSettings(
      enabled: asBool(pick(['enabled', 'enable', 'on']), true),
      autoLoad: asBool(pick(['autoLoad', 'auto_load', 'autoload']), true),
      sourceMode: DanmakuSourceMode.fromValue(pick(['sourceMode', 'source'])),
      customApiUrl: (pick(['customApiUrl', 'customApi', 'apiUrl', 'api']) ?? '')
          .toString(),
      customApis: switch (pick(['customApis', 'apis'])) {
        List list => [for (final e in list) DanmakuApiSource.fromJson(e)],
        _ => const <DanmakuApiSource>[],
      },
      opacity: opacity ?? 0.85,
      fontSize: asDouble(pick(['fontSize', 'size', 'font'])) ?? 15,
      speed: asDouble(pick(['speed', 'speedRate', 'rate'])) ?? 1.0,
      blockedWords: words,
      areaPercent:
          (pick(['areaPercent', 'area_percent']) as num?)?.round() ??
          int.tryParse('${pick(['areaPercent', 'area_percent']) ?? ''}'),
      area: DanmakuArea.fromValue(pick(['area', 'displayArea', 'region'])),
      maxOnScreen:
          (pick(['maxOnScreen', 'maxVisible', 'limit']) as num?)?.toInt() ??
          int.tryParse(
            '${pick(['maxOnScreen', 'maxVisible', 'limit']) ?? ''}',
          ) ??
          30,
      maxLines:
          (pick(['maxLines', 'lines', 'lineCount']) as num?)?.toInt() ??
          int.tryParse('${pick(['maxLines', 'lines', 'lineCount']) ?? ''}') ??
          0,
      topMargin: asDouble(pick(['topMargin', 'marginTop', 'top_margin'])) ?? 0,
      lineSpacing: switch (lineSpacingRaw) {
        num n => n.toDouble(),
        'compact' => 0.85,
        'loose' => 1.3,
        _ => asDouble(lineSpacingRaw) ?? 1.0,
      },
      delaySeconds:
          asDouble(pick(['delaySeconds', 'delay_seconds', 'delay'])) ?? 0,
      showScroll: asBool(pick(['showScroll', 'show_scroll', 'scroll']), true),
      showTop: asBool(pick(['showTop', 'show_top', 'top']), true),
      showBottom: asBool(pick(['showBottom', 'show_bottom', 'bottom']), true),
      colorMode: colorModeRaw != null
          ? DanmakuColorMode.fromValue(colorModeRaw)
          : (colorful != null && !asBool(colorful, true)
                ? DanmakuColorMode.white
                : DanmakuColorMode.original),
      customColorArgb:
          DanmakuParser.parseColorValue(customColorRaw) ?? 0xFFFFCC00,
      bold: pick(['bold']) != null
          ? asBool(pick(['bold']), true)
          : switch (fontWeightRaw?.toString().trim().toLowerCase()) {
              'bold' || '700' || '800' => true,
              'normal' || 'regular' || '400' => false,
              _ => true,
            },
      strokeLevel: DanmakuStrokeLevel.fromValue(
        pick(['strokeLevel', 'stroke']),
      ),
      fancyEnabled: asBool(pick(['fancyEnabled', 'fancy']), false),
      fancyProbability: () {
        var v = asDouble(pick(['fancyProbability', 'fancyRate']));
        if (v != null && v > 1) v = v / 100;
        return v ?? 0.1;
      }(),
      fancyStyle: DanmakuFancyStyle.fromValue(pick(['fancyStyle'])),
      fancyRoleName: (pick(['fancyRoleName', 'roleName']) ?? '').toString(),
    ).normalized();
  }

  @override
  bool operator ==(Object other) =>
      other is DanmakuSettings &&
      other.enabled == enabled &&
      other.autoLoad == autoLoad &&
      other.sourceMode == sourceMode &&
      other.customApiUrl == customApiUrl &&
      _listEquals(other.customApis, customApis) &&
      other.opacity == opacity &&
      other.fontSize == fontSize &&
      other.speed == speed &&
      other.area == area &&
      other.effectiveAreaPercent == effectiveAreaPercent &&
      other.maxOnScreen == maxOnScreen &&
      other.maxLines == maxLines &&
      other.topMargin == topMargin &&
      other.lineSpacing == lineSpacing &&
      other.delaySeconds == delaySeconds &&
      other.showScroll == showScroll &&
      other.showTop == showTop &&
      other.showBottom == showBottom &&
      other.colorMode == colorMode &&
      other.customColorArgb == customColorArgb &&
      other.bold == bold &&
      other.strokeLevel == strokeLevel &&
      other.fancyEnabled == fancyEnabled &&
      other.fancyProbability == fancyProbability &&
      other.fancyStyle == fancyStyle &&
      other.fancyRoleName == fancyRoleName &&
      _listEquals(other.blockedWords, blockedWords);

  @override
  int get hashCode => Object.hashAll([
    enabled,
    autoLoad,
    sourceMode,
    customApiUrl,
    Object.hashAll(customApis),
    opacity,
    fontSize,
    speed,
    area,
    maxOnScreen,
    maxLines,
    topMargin,
    lineSpacing,
    delaySeconds,
    showScroll,
    showTop,
    showBottom,
    colorMode,
    customColorArgb,
    bold,
    strokeLevel,
    fancyEnabled,
    fancyProbability,
    fancyStyle,
    fancyRoleName,
    Object.hashAll(blockedWords),
  ]);

  @override
  String toString() =>
      'DanmakuSettings(enabled: $enabled, autoLoad: $autoLoad, '
      'source: ${sourceMode.name}, opacity: $opacity, '
      'fontSize: $fontSize, speed: $speed, area: ${area.name}, '
      'lines: $maxLines, topMargin: $topMargin, '
      'scroll/top/bottom: $showScroll/$showTop/$showBottom, '
      'color: ${colorMode.name}, bold: $bold, stroke: ${strokeLevel.name}, '
      'fancy: $fancyEnabled@$fancyProbability/${fancyStyle.name}, '
      'blocked: ${blockedWords.length}, maxOnScreen: $maxOnScreen)';
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Item
// ---------------------------------------------------------------------------

/// One danmaku comment anchored to a playback timestamp.
class DanmakuItem {
  const DanmakuItem({
    required this.time,
    required this.text,
    this.mode = DanmakuMode.scroll,
    this.colorArgb = 0xFFFFFFFF,
    this.fontScale = 1.0,
    this.id = '',
  });

  /// Appearance time from the start of the video.
  final Duration time;
  final String text;
  final DanmakuMode mode;

  /// ARGB color (alpha is replaced by settings opacity at render time).
  final int colorArgb;

  /// Source size relative to the Bilibili default (25), clamped 0.6–1.6.
  final double fontScale;

  /// Source row id when available (dedupe/debug only).
  final String id;

  double get timeSeconds =>
      time.inMicroseconds / Duration.microsecondsPerSecond;

  DanmakuItem copyWith({
    Duration? time,
    String? text,
    DanmakuMode? mode,
    int? colorArgb,
    double? fontScale,
    String? id,
  }) {
    return DanmakuItem(
      time: time ?? this.time,
      text: text ?? this.text,
      mode: mode ?? this.mode,
      colorArgb: colorArgb ?? this.colorArgb,
      fontScale: fontScale ?? this.fontScale,
      id: id ?? this.id,
    );
  }

  Map<String, dynamic> toJson() => {
    'time': timeSeconds,
    'text': text,
    'mode': mode.name,
    'color': colorArgb & 0xFFFFFF,
    if (fontScale != 1.0) 'fontScale': fontScale,
    if (id.isNotEmpty) 'id': id,
  };

  @override
  bool operator ==(Object other) =>
      other is DanmakuItem &&
      other.time == time &&
      other.text == text &&
      other.mode == mode &&
      other.colorArgb == colorArgb &&
      other.fontScale == fontScale &&
      other.id == id;

  @override
  int get hashCode => Object.hash(time, text, mode, colorArgb, fontScale, id);

  @override
  String toString() =>
      'DanmakuItem(${timeSeconds.toStringAsFixed(2)}s, ${mode.name}, "$text")';
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

enum DanmakuPayloadFormat { bilibiliXml, json, ass, unknown }

class DanmakuParseResult {
  const DanmakuParseResult({
    required this.items,
    required this.format,
    this.skipped = 0,
  });

  /// Sorted by time, deduped, capped.
  final List<DanmakuItem> items;
  final DanmakuPayloadFormat format;

  /// Entries dropped as unparseable/empty/duplicate/over-cap.
  final int skipped;

  bool get isEmpty => items.isEmpty;
}

/// How numeric `mode`/`type` values in JSON payloads are interpreted.
///
/// * [bilibili]: 1/2/3 scroll, 4 bottom, 5 top, 6 reverse (XML `p`
///   attribute and DanDanPlay `p` field always use this).
/// * [dplayer]: 0 scroll, 1 top, 2 bottom (DPlayer/ArtPlayer style).
/// * [auto]: `mode` fields follow Bilibili (with 0 = scroll), `type`
///   fields follow DPlayer when 0–2 and Bilibili otherwise; array rows
///   follow DPlayer.
enum DanmakuModeEncoding { auto, bilibili, dplayer }

/// Tolerant parser for the danmaku payload shapes seen in the wild:
///
/// * Bilibili XML: `<d p="time,mode,size,color,...">text</d>`
/// * DanDanPlay/LogVar JSON: `{"comments":[{"p":"time,mode,color,uid","m":"text"}]}`
/// * Generic JSON arrays/objects with `time/text/color/mode` (many
///   alias spellings, nested under `data/list/items/...`)
/// * DPlayer rows: `{"data":[[time,type,color,author,text],...]}`
/// * ASS subtitles with `\pos` top/bottom hints (basic)
///
/// Never throws on malformed input; returns what it could salvage.
abstract final class DanmakuParser {
  /// Default safety cap so a hostile/huge payload cannot exhaust memory
  /// or the render loop. A dense 2h movie rarely exceeds ~30k.
  static const int defaultMaxItems = 30000;
  static const int maxTextLength = 200;

  static List<DanmakuItem> parse(
    Object? payload, {
    int maxItems = defaultMaxItems,
    DanmakuModeEncoding modeEncoding = DanmakuModeEncoding.auto,
  }) => parseDetailed(
    payload,
    maxItems: maxItems,
    modeEncoding: modeEncoding,
  ).items;

  static DanmakuParseResult parseDetailed(
    Object? payload, {
    int maxItems = defaultMaxItems,
    DanmakuModeEncoding modeEncoding = DanmakuModeEncoding.auto,
  }) {
    if (payload == null) {
      return const DanmakuParseResult(
        items: [],
        format: DanmakuPayloadFormat.unknown,
      );
    }
    if (payload is String) {
      return parseText(payload, maxItems: maxItems, modeEncoding: modeEncoding);
    }
    final collector = _Collector(maxItems);
    _collectJson(payload, collector, modeEncoding, depth: 0);
    return collector.finish(DanmakuPayloadFormat.json);
  }

  static DanmakuParseResult parseText(
    String raw, {
    int maxItems = defaultMaxItems,
    DanmakuModeEncoding modeEncoding = DanmakuModeEncoding.auto,
  }) {
    var text = raw;
    if (text.startsWith('\uFEFF')) text = text.substring(1);
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      return const DanmakuParseResult(
        items: [],
        format: DanmakuPayloadFormat.unknown,
      );
    }

    // XML (Bilibili) — also catches XML wrapped in stray leading text.
    if (trimmed.startsWith('<') || trimmed.contains('<d p=')) {
      final result = _parseXml(trimmed, maxItems);
      if (result.items.isNotEmpty) return result;
      // Fall through: maybe it was HTML/JSONP noise around JSON.
    }

    // JSON / JSONP.
    final jsonText = _unwrapJsonp(trimmed);
    if (jsonText != null) {
      try {
        final decoded = jsonDecode(jsonText);
        final collector = _Collector(maxItems);
        _collectJson(decoded, collector, modeEncoding, depth: 0);
        final result = collector.finish(DanmakuPayloadFormat.json);
        if (result.items.isNotEmpty) return result;
      } catch (_) {
        // Try the lenient slice below.
      }
      final sliced = _sliceJson(jsonText);
      if (sliced != null && sliced != jsonText) {
        try {
          final decoded = jsonDecode(sliced);
          final collector = _Collector(maxItems);
          _collectJson(decoded, collector, modeEncoding, depth: 0);
          final result = collector.finish(DanmakuPayloadFormat.json);
          if (result.items.isNotEmpty) return result;
        } catch (_) {}
      }
    }

    // ASS.
    if (trimmed.contains('[Events]') || trimmed.contains('Dialogue:')) {
      final result = _parseAss(trimmed, maxItems);
      if (result.items.isNotEmpty) return result;
    }

    // Last resort: regex-salvage `<d p="...">` rows from broken XML.
    if (trimmed.contains('<d ')) {
      final result = _parseXmlRegex(trimmed, maxItems);
      if (result.items.isNotEmpty) return result;
    }

    return const DanmakuParseResult(
      items: [],
      format: DanmakuPayloadFormat.unknown,
    );
  }

  // -- XML ------------------------------------------------------------------

  static DanmakuParseResult _parseXml(String text, int maxItems) {
    final collector = _Collector(maxItems);
    try {
      final doc = xml.XmlDocument.parse(text);
      for (final element in doc.descendants.whereType<xml.XmlElement>()) {
        final name = element.name.local.toLowerCase();
        if (name == 'd') {
          final p = element.getAttribute('p');
          final item = p == null
              ? _itemFromFields(
                  time: element.getAttribute('time'),
                  text: element.innerText,
                  mode: element.getAttribute('mode'),
                  color: element.getAttribute('color'),
                  size: element.getAttribute('size'),
                )
              : _itemFromBilibiliP(p, element.innerText);
          collector.add(item);
        } else if (name == 'danmaku' || name == 'comment' || name == 'item') {
          // Generic XML shapes; only when they carry time+text directly
          // (a root <danmaku> wrapper has neither and is skipped).
          final time =
              element.getAttribute('time') ??
              element.getAttribute('stime') ??
              element.getAttribute('start');
          if (time == null) continue;
          collector.add(
            _itemFromFields(
              time: time,
              text:
                  element.getAttribute('text') ??
                  element.getAttribute('content') ??
                  element.innerText,
              mode:
                  element.getAttribute('mode') ?? element.getAttribute('type'),
              color: element.getAttribute('color'),
              size: element.getAttribute('size'),
            ),
          );
        }
        if (collector.isFull) break;
      }
    } catch (_) {
      return _parseXmlRegex(text, maxItems);
    }
    return collector.finish(DanmakuPayloadFormat.bilibiliXml);
  }

  static final RegExp _dRowPattern = RegExp(
    r'''<d\s+[^>]*\bp\s*=\s*"([^"]*)"[^>]*>(.*?)</d\s*>''',
    dotAll: true,
  );

  static DanmakuParseResult _parseXmlRegex(String text, int maxItems) {
    final collector = _Collector(maxItems);
    for (final match in _dRowPattern.allMatches(text)) {
      collector.add(
        _itemFromBilibiliP(
          match.group(1)!,
          _decodeXmlEntities(match.group(2)!),
        ),
      );
      if (collector.isFull) break;
    }
    return collector.finish(DanmakuPayloadFormat.bilibiliXml);
  }

  /// Bilibili `p="time,mode,size,color,timestamp,pool,uid,rowId"`.
  /// DanDanPlay shortens it to `time,mode,color,uid`.
  static DanmakuItem? _itemFromBilibiliP(String p, String text) {
    final parts = p.split(',');
    if (parts.isEmpty) return null;
    final time = parseTimeValue(parts[0]);
    if (time == null) return null;
    final mode = parts.length > 1
        ? modeFromBilibiliCode(int.tryParse(parts[1].trim()))
        : DanmakuMode.scroll;
    // 8-field Bilibili: size at [2], color at [3].
    // 4-field DanDanPlay: color at [2], no size.
    final isShort = parts.length <= 5;
    final color = parseColorValue(
      isShort
          ? (parts.length > 2 ? parts[2] : null)
          : (parts.length > 3 ? parts[3] : null),
    );
    final size = isShort || parts.length <= 2
        ? null
        : double.tryParse(parts[2].trim());
    return _makeItem(
      time: time,
      text: text,
      mode: mode,
      colorArgb: color,
      fontScale: fontScaleFromSize(size),
      id: parts.length > 7 ? parts[7].trim() : '',
    );
  }

  static DanmakuMode modeFromBilibiliCode(int? code) {
    return switch (code) {
      4 => DanmakuMode.bottom,
      5 => DanmakuMode.top,
      6 => DanmakuMode.reverse,
      // 1/2/3 scroll; 7 advanced / 8 code degrade to scroll.
      _ => DanmakuMode.scroll,
    };
  }

  static DanmakuMode modeFromDplayerCode(int? code) {
    return switch (code) {
      1 => DanmakuMode.top,
      2 => DanmakuMode.bottom,
      _ => DanmakuMode.scroll,
    };
  }

  // -- JSON -----------------------------------------------------------------

  static const _containerKeys = [
    'comments',
    'danmaku',
    'danmu',
    'data',
    'list',
    'items',
    'result',
    'results',
    'rows',
    'content',
  ];

  static void _collectJson(
    Object? node,
    _Collector collector,
    DanmakuModeEncoding encoding, {
    required int depth,
  }) {
    if (node == null || depth > 6 || collector.isFull) return;
    if (node is List) {
      for (final entry in node) {
        if (collector.isFull) return;
        if (entry is List) {
          collector.add(_itemFromRow(entry));
        } else if (entry is Map) {
          _collectJson(entry, collector, encoding, depth: depth + 1);
        } else if (entry is String) {
          // A list of JSON strings / XML fragments.
          final nested = parseText(entry, maxItems: collector.remaining);
          for (final item in nested.items) {
            collector.add(item);
          }
        }
      }
      return;
    }
    if (node is Map) {
      final map = <String, dynamic>{};
      node.forEach((k, v) => map[k.toString()] = v);

      // A single comment object?
      final item = _itemFromMap(map, encoding);
      if (item != null) {
        collector.add(item);
        return;
      }
      // Otherwise descend into known containers first, then any
      // list-valued field (search wrappers vary wildly).
      var descended = false;
      for (final key in _containerKeys) {
        final child = map[key] ?? map[_capitalized(key)];
        if (child is List || child is Map) {
          descended = true;
          _collectJson(child, collector, encoding, depth: depth + 1);
          if (collector.isFull) return;
        }
      }
      if (!descended) {
        for (final child in map.values) {
          if (child is List) {
            _collectJson(child, collector, encoding, depth: depth + 1);
            if (collector.isFull) return;
          }
        }
      }
      return;
    }
    if (node is String) {
      final nested = parseText(node, maxItems: collector.remaining);
      for (final item in nested.items) {
        collector.add(item);
      }
    }
  }

  static String _capitalized(String s) =>
      s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';

  static Object? _pick(Map<String, dynamic> map, List<String> keys) {
    for (final key in keys) {
      final value = map[key];
      if (value != null && value.toString().trim().isNotEmpty) return value;
    }
    // Case-insensitive fallback.
    final lower = <String, Object?>{};
    map.forEach((k, v) => lower[k.toLowerCase()] = v);
    for (final key in keys) {
      final value = lower[key.toLowerCase()];
      if (value != null && value.toString().trim().isNotEmpty) return value;
    }
    return null;
  }

  static DanmakuItem? _itemFromMap(
    Map<String, dynamic> map,
    DanmakuModeEncoding encoding,
  ) {
    // DanDanPlay: {"cid":..,"p":"time,mode,color,uid","m":"text"}
    final p = map['p'];
    final m = map['m'];
    if (p is String && m != null && p.contains(',')) {
      final item = _itemFromBilibiliP(p, m.toString());
      if (item != null) {
        final cid = map['cid'] ?? map['id'];
        return cid == null ? item : item.copyWith(id: cid.toString());
      }
    }

    final text = _pick(map, const [
      'text',
      'content',
      'message',
      'msg',
      'comment',
      'body',
      'danmu',
      'danmaku',
      'm',
    ]);
    if (text == null || text is Map || text is List) return null;

    final timeRaw = _pick(map, const [
      'time',
      'stime',
      'start',
      'startTime',
      'offset',
      'position',
      'progress',
      'timestamp',
      't',
      'timeMs',
      'startMs',
      'offsetMs',
      'ms',
    ]);
    if (timeRaw == null) return null;
    final timeKeyIsMs = map.keys.any(
      (k) =>
          const {
            'timems',
            'startms',
            'offsetms',
            'ms',
          }.contains(k.toLowerCase()) &&
          map[k] == timeRaw,
    );
    final time = parseTimeValue(timeRaw, assumeMilliseconds: timeKeyIsMs);
    if (time == null) return null;

    // Mode: explicit string wins; numeric depends on field + encoding.
    var mode = DanmakuMode.scroll;
    final modeRaw = _pick(map, const ['mode', 'positionType', 'place']);
    final typeRaw = _pick(map, const ['type', 'kind']);
    final rawMode = modeRaw ?? typeRaw;
    if (rawMode is String && int.tryParse(rawMode.trim()) == null) {
      mode = _modeFromString(rawMode);
    } else if (rawMode != null) {
      final code = rawMode is num
          ? rawMode.toInt()
          : int.tryParse(rawMode.toString().trim());
      mode = switch (encoding) {
        DanmakuModeEncoding.bilibili => modeFromBilibiliCode(code),
        DanmakuModeEncoding.dplayer => modeFromDplayerCode(code),
        DanmakuModeEncoding.auto =>
          modeRaw != null
              ? modeFromBilibiliCode(code)
              : (code != null && code <= 2
                    ? modeFromDplayerCode(code)
                    : modeFromBilibiliCode(code)),
      };
    }

    return _makeItem(
      time: time,
      text: text.toString(),
      mode: mode,
      colorArgb: parseColorValue(
        _pick(map, const ['color', 'colour', 'colorArgb', 'fontColor']),
      ),
      fontScale: fontScaleFromSize(
        _asDouble(_pick(map, const ['size', 'fontSize', 'fontsize'])),
      ),
      id: (_pick(map, const ['id', 'cid', 'rowId', 'dmid']) ?? '').toString(),
    );
  }

  /// DPlayer row `[time, type, color, author, text]`, plus the
  /// shorter `[time, text]` / `[time, mode, text]` variants.
  static DanmakuItem? _itemFromRow(List<dynamic> row) {
    if (row.length < 2) return null;
    final time = parseTimeValue(row[0]);
    if (time == null) return null;
    if (row.length == 2) {
      return _makeItem(time: time, text: row[1].toString());
    }
    // Last element is the text in every known row layout.
    final text = row.last.toString();
    final typeCode = row[1] is num
        ? (row[1] as num).toInt()
        : int.tryParse(row[1].toString().trim());
    final mode = row.length >= 5
        ? modeFromDplayerCode(typeCode)
        : (typeCode != null && typeCode >= 4
              ? modeFromBilibiliCode(typeCode)
              : modeFromDplayerCode(typeCode));
    final color = row.length >= 4 ? parseColorValue(row[2]) : null;
    return _makeItem(time: time, text: text, mode: mode, colorArgb: color);
  }

  static DanmakuMode _modeFromString(String raw) {
    final s = raw.trim().toLowerCase();
    if (s.contains('top') || s.contains('上') || s == '5') {
      return DanmakuMode.top;
    }
    if (s.contains('bottom') || s.contains('下') || s == '4') {
      return DanmakuMode.bottom;
    }
    if (s.contains('reverse') || s.contains('逆') || s == '6') {
      return DanmakuMode.reverse;
    }
    return DanmakuMode.scroll;
  }

  // -- ASS (basic) ----------------------------------------------------------

  static DanmakuParseResult _parseAss(String text, int maxItems) {
    final collector = _Collector(maxItems);
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('Dialogue:')) continue;
      // Dialogue: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
      final parts = trimmed.substring('Dialogue:'.length).split(',');
      if (parts.length < 10) continue;
      final time = parseTimeValue(parts[1].trim());
      if (time == null) continue;
      var body = parts.sublist(9).join(',');
      var mode = DanmakuMode.scroll;
      final pos = RegExp(r'\\pos\([^,]+,\s*([0-9.]+)\)').firstMatch(body);
      if (body.contains(r'\an8') || body.contains(r'\a6')) {
        mode = DanmakuMode.top;
      } else if (body.contains(r'\an2') || body.contains(r'\a2')) {
        mode = DanmakuMode.bottom;
      } else if (pos != null) {
        final y = double.tryParse(pos.group(1)!) ?? 0;
        mode = y < 200 ? DanmakuMode.top : DanmakuMode.bottom;
      }
      int? color;
      final colorMatch = RegExp(r'\\c&H([0-9A-Fa-f]{6})&').firstMatch(body);
      if (colorMatch != null) {
        // ASS colors are BGR.
        final bgr = int.parse(colorMatch.group(1)!, radix: 16);
        final b = (bgr >> 16) & 0xFF, g = (bgr >> 8) & 0xFF, r = bgr & 0xFF;
        color = 0xFF000000 | (r << 16) | (g << 8) | b;
      }
      body = body
          .replaceAll(RegExp(r'\{[^}]*\}'), '')
          .replaceAll(r'\N', ' ')
          .replaceAll(r'\n', ' ')
          .replaceAll(r'\h', ' ');
      collector.add(
        _makeItem(time: time, text: body, mode: mode, colorArgb: color),
      );
      if (collector.isFull) break;
    }
    return collector.finish(DanmakuPayloadFormat.ass);
  }

  // -- Scalars --------------------------------------------------------------

  static DanmakuItem? _itemFromFields({
    required Object? time,
    required Object? text,
    Object? mode,
    Object? color,
    Object? size,
  }) {
    final parsedTime = parseTimeValue(time);
    if (parsedTime == null || text == null) return null;
    final modeCode = mode is num
        ? mode.toInt()
        : int.tryParse('${mode ?? ''}'.trim());
    return _makeItem(
      time: parsedTime,
      text: text.toString(),
      mode: mode is String && modeCode == null
          ? _modeFromString(mode)
          : modeFromBilibiliCode(modeCode),
      colorArgb: parseColorValue(color),
      fontScale: fontScaleFromSize(_asDouble(size)),
    );
  }

  static DanmakuItem? _makeItem({
    required Duration time,
    required String text,
    DanmakuMode mode = DanmakuMode.scroll,
    int? colorArgb,
    double fontScale = 1.0,
    String id = '',
  }) {
    final clean = sanitizeText(text);
    if (clean.isEmpty || time.isNegative) return null;
    return DanmakuItem(
      time: time,
      text: clean,
      mode: mode,
      colorArgb: colorArgb ?? 0xFFFFFFFF,
      fontScale: fontScale.clamp(0.85, 1.15).toDouble(),
      id: id,
    );
  }

  /// Strips control characters / markup, collapses whitespace, caps
  /// length. Danmaku is single-line by definition.
  static String sanitizeText(String raw) {
    var text = raw
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .replaceAll(RegExp(r'[\u0000-\u001F\u007F]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (text.length > maxTextLength) {
      text = text.substring(0, maxTextLength).trimRight();
    }
    return text;
  }

  /// Parses seconds (`12.5`), milliseconds (`12500` with
  /// [assumeMilliseconds] or an `ms` suffix), clock strings
  /// (`01:23.4`, `1:02:03`) and suffixed values (`12s`).
  ///
  /// Bare numbers are seconds, except implausibly large ones
  /// (> 6 hours in "seconds") which are treated as milliseconds —
  /// several JSON APIs emit ms without saying so.
  static Duration? parseTimeValue(
    Object? raw, {
    bool assumeMilliseconds = false,
  }) {
    if (raw == null) return null;
    if (raw is Duration) return raw.isNegative ? null : raw;
    double? seconds;
    var explicitMilliseconds = assumeMilliseconds;
    if (raw is num) {
      seconds = raw.toDouble();
    } else {
      var s = raw.toString().trim();
      if (s.isEmpty) return null;
      var milliseconds = assumeMilliseconds;
      final lower = s.toLowerCase();
      if (lower.endsWith('ms')) {
        milliseconds = true;
        explicitMilliseconds = true;
        s = s.substring(0, s.length - 2).trim();
      } else if (lower.endsWith('s')) {
        s = s.substring(0, s.length - 1).trim();
      }
      if (s.contains(':')) {
        final parts = s.split(':');
        if (parts.length > 3) return null;
        var total = 0.0;
        for (final part in parts) {
          final value = double.tryParse(part.trim());
          if (value == null || value < 0) return null;
          total = total * 60 + value;
        }
        seconds = total;
        milliseconds = false;
      } else {
        seconds = double.tryParse(s);
        if (seconds == null) return null;
      }
      if (milliseconds) seconds = seconds / 1000;
    }
    if (!seconds.isFinite || seconds < 0) return null;
    if (assumeMilliseconds && raw is num) seconds = seconds / 1000;
    if (!explicitMilliseconds &&
        seconds > 6 * 3600 &&
        seconds <= 6 * 3600 * 1000) {
      // Almost certainly milliseconds mislabeled as seconds.
      seconds = seconds / 1000;
    }
    if (seconds > 24 * 3600) return null;
    return Duration(microseconds: (seconds * 1000000).round());
  }

  /// Parses decimal RGB (`16777215`), hex (`#FF0000`, `0xFF0000`,
  /// `FF0000`), ARGB and `rgb(r,g,b)` colors into an ARGB int.
  static int? parseColorValue(Object? raw) {
    if (raw == null) return null;
    if (raw is num) {
      final value = raw.toInt();
      if (value < 0) return null;
      if (value <= 0xFFFFFF) return 0xFF000000 | value;
      if (value <= 0xFFFFFFFF) return value | 0xFF000000;
      return null;
    }
    var s = raw.toString().trim();
    if (s.isEmpty) return null;
    final rgb = RegExp(r'rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)')
        .firstMatch(s.toLowerCase());
    if (rgb != null) {
      int channel(String v) => int.parse(v).clamp(0, 255);
      return 0xFF000000 |
          (channel(rgb.group(1)!) << 16) |
          (channel(rgb.group(2)!) << 8) |
          channel(rgb.group(3)!);
    }
    const named = {
      'white': 0xFFFFFF,
      'black': 0x000000,
      'red': 0xFF0000,
      'green': 0x00FF00,
      'blue': 0x0000FF,
      'yellow': 0xFFFF00,
      'cyan': 0x00FFFF,
      'magenta': 0xFF00FF,
      'orange': 0xFFA500,
      'pink': 0xFFC0CB,
    };
    final namedValue = named[s.toLowerCase()];
    if (namedValue != null) return 0xFF000000 | namedValue;

    var prefixed = false;
    if (s.startsWith('#')) {
      s = s.substring(1);
      prefixed = true;
    }
    if (s.toLowerCase().startsWith('0x')) {
      s = s.substring(2);
      prefixed = true;
    }
    // Pure-digit strings are decimal RGB (Bilibili XML `p` color,
    // e.g. "16711680"), never hex — hex needs a prefix or a-f letters.
    if (!prefixed && RegExp(r'^\d+$').hasMatch(s)) {
      final decimal = int.tryParse(s);
      return decimal == null ? null : parseColorValue(decimal);
    }
    if (RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(s) ||
        RegExp(r'^[0-9a-fA-F]{8}$').hasMatch(s)) {
      final value = int.parse(s, radix: 16);
      return value <= 0xFFFFFF ? 0xFF000000 | value : value | 0xFF000000;
    }
    if (RegExp(r'^[0-9a-fA-F]{3}$').hasMatch(s)) {
      final r = s[0], g = s[1], b = s[2];
      return 0xFF000000 | int.parse('$r$r$g$g$b$b', radix: 16);
    }
    final decimal = int.tryParse(s);
    if (decimal != null) return parseColorValue(decimal);
    return null;
  }

  /// Bilibili size 25 = 1.0. Values ≤ 3 are already a scale; typical
  /// px sizes (12–36) are normalized against 25.
  static double fontScaleFromSize(double? size) {
    if (size == null || !size.isFinite || size <= 0) return 1.0;
    if (size <= 3) return size.clamp(0.85, 1.15).toDouble();
    return (size / 25).clamp(0.85, 1.15).toDouble();
  }

  static double? _asDouble(Object? raw) =>
      raw is num ? raw.toDouble() : double.tryParse('${raw ?? ''}'.trim());

  static String _decodeXmlEntities(String raw) {
    return raw
        .replaceAllMapped(
          RegExp(r'&#x([0-9a-fA-F]+);'),
          (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)),
        )
        .replaceAllMapped(
          RegExp(r'&#(\d+);'),
          (m) => String.fromCharCode(int.parse(m.group(1)!)),
        )
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&amp;', '&');
  }

  static String? _unwrapJsonp(String text) {
    final trimmed = text.trim();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) return trimmed;
    final match = RegExp(
      r'^[A-Za-z_$][\w$.]*\s*\((.*)\)\s*;?$',
      dotAll: true,
    ).firstMatch(trimmed);
    return match?.group(1)?.trim();
  }

  static String? _sliceJson(String text) {
    final obj = text.indexOf('{');
    final arr = text.indexOf('[');
    if (obj < 0 && arr < 0) return null;
    final start = obj >= 0 && (arr < 0 || obj < arr) ? obj : arr;
    final close = text[start] == '{' ? '}' : ']';
    final end = text.lastIndexOf(close);
    if (end <= start) return null;
    return text.substring(start, end + 1);
  }
}

/// Accumulates items with dedupe + cap, then sorts by time.
class _Collector {
  _Collector(this.maxItems);

  final int maxItems;
  final List<DanmakuItem> _items = [];
  final Set<String> _seen = {};
  int skipped = 0;

  bool get isFull => _items.length >= maxItems;
  int get remaining => math.max(0, maxItems - _items.length);

  void add(DanmakuItem? item) {
    if (item == null) {
      skipped++;
      return;
    }
    if (isFull) {
      skipped++;
      return;
    }
    final key = '${item.time.inMilliseconds}|${item.mode.name}|${item.text}';
    if (!_seen.add(key)) {
      skipped++;
      return;
    }
    _items.add(item);
  }

  DanmakuParseResult finish(DanmakuPayloadFormat format) {
    _items.sort((a, b) {
      final byTime = a.time.compareTo(b.time);
      return byTime != 0 ? byTime : a.text.compareTo(b.text);
    });
    return DanmakuParseResult(
      items: List.unmodifiable(_items),
      format: format,
      skipped: skipped,
    );
  }
}

// ---------------------------------------------------------------------------
// Playback context & title/episode matching
// ---------------------------------------------------------------------------

/// What is playing, for template substitution and search matching.
class DanmakuRequestContext {
  const DanmakuRequestContext({
    this.title = '',
    this.episodeName = '',
    this.episodeNumber,
    this.episodeIndex,
    this.id = '',
    this.siteKey = '',
    this.flag = '',
  });

  /// Convenience for the player's 0-based episode index.
  factory DanmakuRequestContext.fromEpisodeIndex({
    String title = '',
    String episodeName = '',
    int? episodeIndex,
    String id = '',
    String siteKey = '',
    String flag = '',
  }) {
    return DanmakuRequestContext(
      title: DanmakuCandidate.cleanCandidateTitle(title),
      episodeName: episodeName,
      episodeIndex: episodeIndex,
      episodeNumber:
          DanmakuMatcher.extractEpisodeNumber(episodeName) ??
          (episodeIndex == null ? null : episodeIndex + 1),
      id: id,
      siteKey: siteKey,
      flag: flag,
    );
  }

  final String title;
  final String episodeName;

  /// 1-based episode number when known. Falls back to parsing
  /// [episodeName] (`第3集`, `EP03`, `S01E03`, `03`, …).
  final int? episodeNumber;

  /// 0-based episode index when known (only for `{episodeIndex}`).
  final int? episodeIndex;

  /// Vod id / episode id, for `{id}`.
  final String id;
  final String siteKey;
  final String flag;

  int? get effectiveEpisodeNumber =>
      DanmakuMatcher.extractEpisodeNumber(episodeName) ??
      episodeNumber ??
      (episodeIndex == null ? null : episodeIndex! + 1);

  int? get effectiveEpisodeIndex =>
      episodeIndex ??
      (effectiveEpisodeNumber == null ? null : effectiveEpisodeNumber! - 1);

  @override
  String toString() =>
      'DanmakuRequestContext(title: $title, episode: $episodeName/'
      '${effectiveEpisodeNumber ?? '-'}, id: $id)';
}

/// Title normalization + episode-number extraction + match scoring.
abstract final class DanmakuMatcher {
  static final RegExp _seasonEpisode = RegExp(r'[Ss](\d{1,2})\s*[Ee](\d{1,4})');
  static final RegExp _episodePatterns = RegExp(
    r'(?:第\s*([0-9一二三四五六七八九十百零〇两]+)\s*[集话話期回]|'
    r'[Ee][Pp]?\s*\.?\s*(\d{1,4})(?!\d)|'
    r'episode\s*(\d{1,4})|'
    r'[\[【]\s*(\d{1,4})\s*[\]】]|'
    r'(\d{1,3})\s*[集话話期回]|'
    r'^\s*(\d{1,4})\s*$)',
    caseSensitive: false,
  );

  /// Extracts a 1-based episode number from names like `第十二集`,
  /// `EP03`, `S01E03`, `第3话`, `03`. Returns null for movies/unknown.
  static int? extractEpisodeNumber(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final se = _seasonEpisode.firstMatch(text);
    if (se != null) return int.tryParse(se.group(2)!);
    final match = _episodePatterns.firstMatch(text);
    if (match == null) return null;
    // 「更新至12集 / 全12集 / 共12集」is a total, not this episode.
    final before = text.substring(0, match.start);
    if (RegExp(r'(更新至|更新到|全|共)\s*$').hasMatch(before)) return null;
    for (var i = 1; i <= 6; i++) {
      final group = match.group(i);
      if (group == null) continue;
      final value = int.tryParse(group) ?? parseChineseNumber(group);
      if (value != null && value > 0) return value;
    }
    return null;
  }

  static int? extractSeasonNumber(String raw) {
    final se = _seasonEpisode.firstMatch(raw);
    if (se != null) return int.tryParse(se.group(1)!);
    final m = RegExp(
      r'第\s*([0-9一二三四五六七八九十两]+)\s*季|season\s*(\d{1,2})',
      caseSensitive: false,
    ).firstMatch(raw);
    if (m == null) return null;
    final g = m.group(1) ?? m.group(2);
    if (g == null) return null;
    return int.tryParse(g) ?? parseChineseNumber(g);
  }

  /// Parses Chinese numerals up to hundreds (`十二`, `一百零三`, `两`).
  static int? parseChineseNumber(String raw) {
    const digits = {
      '零': 0,
      '〇': 0,
      '一': 1,
      '二': 2,
      '两': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
    };
    var result = 0;
    var current = 0;
    var seen = false;
    for (final char in raw.split('')) {
      if (digits.containsKey(char)) {
        current = digits[char]!;
        seen = true;
      } else if (char == '十') {
        result += (current == 0 ? 1 : current) * 10;
        current = 0;
        seen = true;
      } else if (char == '百') {
        result += (current == 0 ? 1 : current) * 100;
        current = 0;
        seen = true;
      } else {
        return null;
      }
    }
    return seen ? result + current : null;
  }

  /// Normalizes a title for comparison: strips quality/bracket noise
  /// (via [TitleCleaner]), season/episode suffixes and punctuation.
  static String normalizeTitle(String raw) {
    var title = TitleCleaner.cleanTitle(raw);
    title = title
        .replaceAll(_seasonEpisode, ' ')
        .replaceAll(RegExp(r'第[一二三四五六七八九十百零〇两\d]+[季集话話期回]'), ' ')
        .replaceAll(RegExp(r'[Ss]eason\s*\d+', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'\b(19|20)\d{2}\b'), ' ');
    return TitleCleaner.normalizeKey(title).toLowerCase();
  }

  /// Scores a search candidate against the playing title/episode.
  /// Higher is better; negative means "do not use" (episode mismatch
  /// or unrelated title). Exact title + exact episode ≈ 160.
  static double score({
    required String candidateTitle,
    String candidateEpisodeName = '',
    int? candidateEpisodeNumber,
    required DanmakuRequestContext context,
  }) {
    // Same show, different season must not match (normalize strips
    // season, so without this S2 danmaku could land on S1 playback
    // or be rejected only by episode luck — intermittent by title).
    final wantSeason = extractSeasonNumber(context.title);
    final gotSeason = extractSeasonNumber(candidateTitle);
    if (wantSeason != null && gotSeason != null && wantSeason != gotSeason) {
      return -1;
    }
    final want = normalizeTitle(context.title);
    final got = normalizeTitle(candidateTitle);
    double titleScore;
    if (want.isEmpty || got.isEmpty) {
      titleScore = 10; // No title to compare; rely on episode only.
    } else if (want == got) {
      titleScore = 100;
    } else if (got.startsWith(want) || want.startsWith(got)) {
      titleScore = 80;
    } else if (got.contains(want) || want.contains(got)) {
      titleScore = 65;
    } else {
      // Character-overlap (Jaccard over bigrams) for fuzzy titles.
      final similarity = _bigramSimilarity(want, got);
      if (similarity < 0.35) return -1;
      titleScore = similarity * 60;
    }

    final wantEpisode = context.effectiveEpisodeNumber;
    final gotEpisode =
        candidateEpisodeNumber ??
        extractEpisodeNumber(candidateEpisodeName) ??
        extractEpisodeNumber(candidateTitle);
    if (wantEpisode == null) {
      // Movie / unknown episode: prefer candidates without an episode
      // marker, but do not reject episodic ones outright.
      return titleScore + (gotEpisode == null ? 20 : 0);
    }
    if (gotEpisode == null) return titleScore; // Unmarked: usable.
    if (gotEpisode != wantEpisode) return -1; // Wrong episode: never.
    return titleScore + 60;
  }

  static double _bigramSimilarity(String a, String b) {
    Set<String> bigrams(String s) => {
      for (var i = 0; i + 1 < s.length; i++) s.substring(i, i + 2),
    };
    if (a.length < 2 || b.length < 2) return a == b ? 1 : 0;
    final setA = bigrams(a);
    final setB = bigrams(b);
    final intersection = setA.intersection(setB).length;
    final union = setA.union(setB).length;
    return union == 0 ? 0 : intersection / union;
  }
}

// ---------------------------------------------------------------------------
// Source candidates
// ---------------------------------------------------------------------------

enum DanmakuSourceKind {
  /// play result `extra.danmaku` (exact episode, highest priority).
  playExtra,

  /// `danmuPush` action URL (`PlaybackRegistry.pendingDanmuUrl`).
  danmuPush,

  /// User-configured custom API template/endpoint.
  customApi,

  /// config `danmuSearchUrl` treated as a JSON search API.
  configSearch,

  /// config `danmuSearchUrl` as an HTML search page (open in WebView;
  /// the page answers via `danmuPush`). Not fetched by the loader.
  configSearchPage,

  /// Bundle built-in danmaku API behind the search page
  /// (`/website/danmu/setting|search|comment`, measured on the
  /// 9280-family CatPaw bundle): auto-searched by the loader so
  /// built-in danmaku appears without opening the page — the page
  /// itself loads React/antd from a CDN and can render blank.
  bundleDanmuApi,

  /// A result chosen from a search response.
  searchResult,

  /// Caller-supplied direct URL.
  direct,
}

/// One place danmaku might come from, in priority order.
class DanmakuCandidate {
  static String normalizePlatformName(String raw) {
    final v = raw.trim().toLowerCase();
    if (v.isEmpty) return '';
    final head = RegExp(r'^[a-z0-9]+').firstMatch(v)?.group(0) ?? '';
    const exact = {
      '360': '360影视',
      'iqiyi': '爱奇艺',
      'qiyi': '爱奇艺',
      'migu': '咪咕视频',
      'tencent': '腾讯视频',
      'vqq': '腾讯视频',
      'youku': '优酷',
      'bilibili': '哔哩哔哩',
      'bili': '哔哩哔哩',
      'mango': '芒果TV',
      'mgtv': '芒果TV',
      'sohu': '搜狐视频',
      'letv': '乐视',
      'pptv': 'PPTV',
    };
    if (exact.containsKey(head)) return exact[head]!;
    if (v.contains('iqiyi') || v.contains('qiyi') || v.contains('爱奇艺')) {
      return '爱奇艺';
    }
    if (v.contains('migu') || v.contains('咪咕视频')) return '咪咕视频';
    if (v.contains('tencent') || v.contains('qq') || v.contains('腾讯')) {
      return '腾讯视频';
    }
    if (v.contains('youku') || v.contains('优酷')) return '优酷';
    if (v.contains('bilibili') ||
        v.contains('bili') ||
        v.contains('哔哩') ||
        v.contains('哔站')) {
      return '哔哩哔哩';
    }
    if (v.contains('mango') || v.contains('mgtv') || v.contains('芒果')) {
      return '芒果TV';
    }
    if (v.contains('sohu') || v.contains('搜狐')) return '搜狐视频';
    if (v.contains('pptv')) return 'PP视频';
    if (v.contains('le.com') || v == 'le' || v.contains('乐视')) return '乐视视频';
    if (v.contains('renren') || v.contains('人人')) return '人人视频';
    if (v.contains('acfun') || v.contains('a站')) return 'AcFun';
    if (v.contains('netflix')) return 'Netflix';
    if (v.contains('disney')) return 'Disney+';
    if (v.contains('360')) return '360影视';
    var g = v.replaceAll(RegExp(r'https?://|www\.'), '');
    g = g.split('/').first.split('.').first;
    g = g.replaceAll(RegExp(r'(视频|影视|影院|电视台|tv|video|com|cn)+$'), '');
    g = g.replaceAll(RegExp(r'[\s\-_·|/\\]+'), '');
    return g.isEmpty ? raw.trim() : g;
  }

  static String cleanCandidateTitle(String title) {
    var t = title.trim();
    // 来源标记可出现在任意位置："剧名 from iqiyi 第10集" / "剧名 第10集 from migu"
    t = t.replaceAll(
      RegExp(r'\s*\b(from|来源|平台)\s*[:：]?\s*[^\s\]】)）|]+', caseSensitive: false),
      ' ',
    );
    // 通用剥离尾部平台括号/分隔后缀，不写死平台名单（归一后非空且非年份）
    for (var i = 0; i < 3; i++) {
      final m = RegExp(r'\s*[\[【(（]([^\]】)）]{1,24})[\]】)）]\s*$').firstMatch(t);
      if (m == null) break;
      final inner = m.group(1)!.trim();
      if (RegExp(r'^\d{4}$').hasMatch(inner)) break;
      final norm = normalizePlatformName(inner);
      const known = {
        '爱奇艺',
        '腾讯视频',
        '优酷',
        '哔哩哔哩',
        '芒果TV',
        '咪咕视频',
        '搜狐视频',
        '360影视',
        'Netflix',
        'Disney+',
      };
      if (norm.isEmpty ||
          (norm == inner.toLowerCase() &&
              !known.contains(norm) &&
              !RegExp(
                r'(视频|影视|影院|tv|360)',
                caseSensitive: false,
              ).hasMatch(inner))) {
        break;
      }
      t = t.substring(0, m.start).trim();
    }
    final sep = RegExp(r'\s*[-|·/]\s*([^\s-|·/]{1,16})\s*$').firstMatch(t);
    if (sep != null) {
      final inner = sep.group(1)!.trim();
      final norm = normalizePlatformName(inner);
      if (norm.isNotEmpty && norm != inner.toLowerCase()) {
        t = t.substring(0, sep.start).trim();
      }
    }
    return t.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static String platformFromRawTitle(String title, String episodeName) {
    final p = candidatePlatformOf(
      DanmakuCandidate(
        url: '',
        kind: DanmakuSourceKind.searchResult,
        title: title,
        episodeName: episodeName,
      ),
    );
    return p == '其他' ? '' : p;
  }

  static String candidatePlatformOf(DanmakuCandidate c) {
    final rawHay = '${c.title} ${c.episodeName}'.toLowerCase();
    if (RegExp(r'【qq】|\[qq\]').hasMatch(rawHay)) return 'qq';
    if (RegExp(r'【qiyi】|\[qiyi\]').hasMatch(rawHay)) return '爱奇艺';
    String? norm(String raw) {
      final v = raw.trim().toLowerCase();
      if (v.isEmpty) return null;
      const map = <String, String>{
        'iqiyi': '爱奇艺',
        'qiyi': '爱奇艺',
        '爱奇艺': '爱奇艺',
        'migu': '咪咕视频',
        'miguvideo': '咪咕视频',
        '咪咕视频': '咪咕视频',
        'youku': '优酷',
        '优酷': '优酷',
        'tencent': '腾讯视频',
        'qq': '腾讯视频',
        '腾讯': '腾讯视频',
        'bilibili': '哔哩哔哩',
        'bili': '哔哩哔哩',
        '哔站': '哔哩哔哩',
        'mangguo': '芒果TV',
        'mgtv': '芒果TV',
        '芒果': '芒果TV',
        'leshi': '乐视',
        'le': '乐视',
        '乐视': '乐视',
        'sohu': '搜狐',
        '搜狐': '搜狐',
        'pptv': 'PPTV',
        'xigua': '西瓜视频',
        '西瓜': '西瓜视频',
        'douyin': '抖音',
        '抖音': '抖音',
        '360': '360影视',
      };
      for (final e in map.entries) {
        if (v == e.key || v.contains(e.key)) return e.value;
      }
      final n = normalizePlatformName(raw).toLowerCase().replaceAll('视频', '');
      return n.isEmpty ? null : n;
    }

    final explicit = norm(c.platform);
    if (explicit != null && explicit != '其他') return explicit;
    for (final text in [c.title, c.episodeName]) {
      final f = RegExp(
        r'from\s*([A-Za-z0-9]+)',
        caseSensitive: false,
      ).firstMatch(text);
      final rf = f == null ? null : norm(f.group(1)!);
      if (rf != null && rf != '360影视') return rf;
    }
    for (final text in [c.episodeName, c.title]) {
      final b = RegExp(r'^\s*[\[【]([^\]】]{1,24})[\]】]').firstMatch(text);
      final r = b == null ? null : norm(b.group(1)!);
      if (r != null) return r;
      final f = RegExp(
        r'from\s*([A-Za-z0-9]+)',
        caseSensitive: false,
      ).firstMatch(text);
      final rf = f == null ? null : norm(f.group(1)!);
      if (rf != null) return rf;
    }
    final hay = '${c.episodeName} ${c.title} ${c.url}'.toLowerCase();
    for (final token in [
      'iqiyi',
      'qiyi',
      'qq',
      'migu',
      'youku',
      'tencent',
      'bilibili',
      'mangguo',
      'mgtv',
      'leshi',
      'sohu',
      'pptv',
      'xigua',
      'douyin',
      '爱奇艺',
      '咪咕视频',
      '优酷',
      '腾讯',
      '哔站',
      '芒果',
      '乐视',
      '搜狐',
      '西瓜',
      '抖音',
    ]) {
      if (hay.contains(token)) return norm(token)!;
    }
    if (RegExp(r'(^|[^0-9])360([^0-9]|$)')
            .hasMatch('${c.episodeName} ${c.title}') ||
        c.url.contains('/360/') ||
        c.url.contains('360kan')) {
      return '360影视';
    }
    return explicit ?? '其他';
  }

  const DanmakuCandidate({
    required this.url,
    required this.kind,
    this.headers = const {},
    this.title = '',
    this.platform = '',
    this.episodeName = '',
    this.episodeNumber,
    this.score,
  });

  final String url;
  final DanmakuSourceKind kind;
  final Map<String, String> headers;
  final String title;
  final String platform;
  final String episodeName;
  final int? episodeNumber;

  /// Match score for search results (see [DanmakuMatcher.score]).
  final double? score;

  bool get isFetchable => kind != DanmakuSourceKind.configSearchPage;

  DanmakuCandidate copyWith({String? url, double? score}) {
    return DanmakuCandidate(
      url: url ?? this.url,
      kind: kind,
      headers: headers,
      title: DanmakuCandidate.cleanCandidateTitle(title),
      episodeName: episodeName,
      episodeNumber: episodeNumber,
      score: score ?? this.score,
      platform: platform,
    );
  }

  @override
  String toString() => 'DanmakuCandidate(${kind.name}, $url)';
}

/// Extraction + URL building for every danmaku protocol entry point.
abstract final class DanmakuSources {
  static const _danmakuKeys = [
    'danmaku',
    'danmu',
    'danmakuUrl',
    'danmuUrl',
    'danmaku_url',
    'danmu_url',
  ];

  /// Extracts `extra.danmaku` (and tolerant variants) from a raw play
  /// payload. The value may be a URL string, `{url, headers}` object,
  /// a list of either, or inline XML/JSON. [baseUrl] resolves relative
  /// URLs (bundle-local `/proxy/...` links).
  static List<DanmakuCandidate> fromPlayPayload(
    Object? playPayload, {
    String? baseUrl,
    Map<String, String> headers = const {},
  }) {
    final payload = _decodeMaybeJson(playPayload);
    if (payload is! Map) return const [];
    final map = _stringKeyMap(payload);
    final candidates = <DanmakuCandidate>[];

    void collect(Object? value) {
      if (value == null) return;
      if (value is List) {
        for (final entry in value) {
          collect(entry);
        }
        return;
      }
      if (value is Map) {
        final entry = _stringKeyMap(value);
        final url = _firstString(entry, const ['url', 'link', 'href']);
        if (url != null) {
          candidates.add(
            DanmakuCandidate(
              url: resolveUrl(url, baseUrl: baseUrl),
              kind: DanmakuSourceKind.playExtra,
              headers: {...headers, ..._headersFrom(entry)},
            ),
          );
        }
        return;
      }
      final text = value.toString().trim();
      if (text.isEmpty) return;
      candidates.add(
        DanmakuCandidate(
          url: _looksLikeUrl(text) ? resolveUrl(text, baseUrl: baseUrl) : text,
          kind: DanmakuSourceKind.playExtra,
          headers: headers,
        ),
      );
    }

    final extra = _decodeMaybeJson(map['extra']);
    if (extra is Map) {
      final extraMap = _stringKeyMap(extra);
      for (final key in _danmakuKeys) {
        collect(extraMap[key]);
      }
    }
    if (candidates.isEmpty) {
      for (final key in _danmakuKeys) {
        collect(map[key]);
      }
    }
    return _dedupe(candidates);
  }

  /// Finds `danmuSearchUrl` anywhere in a config payload
  /// (`{video:{danmuSearchUrl}}`, top-level, or nested).
  static String danmuSearchUrlFromConfig(Object? config) {
    final decoded = _decodeMaybeJson(config);
    String? search(Object? node, int depth) {
      if (node == null || depth > 5) return null;
      if (node is Map) {
        final map = _stringKeyMap(node);
        for (final key in const [
          'danmuSearchUrl',
          'danmakuSearchUrl',
          'danmu_search_url',
          'danmaku_search_url',
        ]) {
          final value = map[key]?.toString().trim() ?? '';
          if (value.isNotEmpty) return value;
        }
        for (final child in map.values) {
          final found = search(child, depth + 1);
          if (found != null) return found;
        }
      } else if (node is List) {
        for (final child in node) {
          final found = search(child, depth + 1);
          if (found != null) return found;
        }
      }
      return null;
    }

    return search(decoded, 0) ?? '';
  }

  /// True when [url] looks like an HTML search page (CatPaw
  /// `/website/danmu/fe`, `*.html`) rather than a JSON API.
  /// LogVar (danmu_api) has no deep-link route for search: the
  /// token root opens the management panel and search lives under
  /// 接口调试 -> 弹幕测试 -> 手动匹配测试 (upstream ui/js:
  /// manual-search-keyword / manualSearchAnime). Drive that real
  /// path, prefill [keyword] and start the search so the user
  /// lands on episode selection; tapping an episode fetches its
  /// danmaku, which the page bridge captures.
  static String logVarManualMatchScript(String keyword) {
    final kw = jsonEncode(keyword.trim());
    return '(function(){if(window.__onlyLogVarManual)return;'
        'window.__onlyLogVarManual=1;var kw=$kw,tries=0;'
        "function clickText(t){var els=document.querySelectorAll('button,a,[onclick]');"
        "for(var i=0;i<els.length;i++){if((els[i].textContent||'').indexOf(t)>=0)"
        '{els[i].click();return true;}}return false;}'
        'function step(){tries++;'
        "try{if(typeof switchSection==='function')switchSection('api');}catch(e){}"
        "clickText('接口调试');"
        "try{if(typeof switchApiTopTab==='function')switchApiTopTab('debug');}catch(e){}"
        "try{if(typeof switchDanmuTestTab==='function')switchDanmuTestTab('manual');}catch(e){}"
        "var els=document.querySelectorAll('[onclick]');"
        "for(var i=0;i<els.length;i++){var oc=els[i].getAttribute('onclick')||'';"
        "if(oc.indexOf('switchDanmuTestTab')>=0&&oc.indexOf('manual')>=0)"
        '{els[i].click();break;}}'
        "var input=document.getElementById('manual-search-keyword');"
        'if(input){if(kw){input.value=kw;'
        "input.dispatchEvent(new Event('input',{bubbles:true}));"
        "input.dispatchEvent(new Event('change',{bubbles:true}));"
        "if(typeof manualSearchAnime==='function'){manualSearchAnime();}"
        "else{clickText('搜索');}}return;}"
        'if(tries<40)setTimeout(step,300);}'
        'step();})();';
  }

  static bool looksLikeSearchPage(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    final path = uri.path.toLowerCase();
    return path.contains('/website/') ||
        path.endsWith('.html') ||
        path.endsWith('.htm') ||
        path.endsWith('/fe') ||
        path.contains('/danmu/fe');
  }

  /// Builds the URL to open for a `danmuSearchUrl` search page, with
  /// title/episode query parameters the page can prefill from. The
  /// page answers through the `danmuPush` action.
  static String buildSearchPageUrl(
    String danmuSearchUrl,
    DanmakuRequestContext context,
  ) {
    return buildTemplateUrl(
      danmuSearchUrl,
      context,
      queryParameters: {
        // The bundle danmu page reads ?keyword= (measured in its
        // bundle.js); name/title alone left the search box empty.
        'keyword': context.title,
        'name': context.title,
        'title': context.title,
        if (context.effectiveEpisodeNumber != null)
          'episode': '${context.effectiveEpisodeNumber}',
        if (context.episodeName.isNotEmpty) 'episodeName': context.episodeName,
      },
    );
  }

  /// API base for a bundle danmu search page:
  /// `http://127.0.0.1:port/website/danmu/fe` ->
  /// `http://127.0.0.1:port/website/danmu`. Null for other pages.
  /// 自部署弹幕源自带搜索页：取 customApis 地址的根路径并保留令牌段。
  /// 例：https://host/TOKEN/api/v2/search/episodes?anime={name} -> https://host/TOKEN/
  ///     https://host:9321/{token} -> https://host:9321/
  static String? customApiHomePageUrl(String apiUrl) {
    var raw = apiUrl.trim();
    if (raw.isEmpty) return null;
    raw = raw.replaceAll(RegExp(r'\{[^}]*\}'), '');
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    const apiSegments = {'api', 'v2', 'search', 'comment', 'match', 'bangumi'};
    final segments = <String>[];
    for (final seg in uri.pathSegments) {
      if (seg.isEmpty) continue;
      if (apiSegments.contains(seg.toLowerCase())) break;
      segments.add(seg);
    }
    final path = segments.isEmpty ? '/' : '/${segments.join('/')}/';
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: path,
    ).toString();
  }

  /// 源自带页点一集时发出的弹幕请求（拦截后回播放加载）。
  static bool isCommentUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    final path = uri.path.toLowerCase();
    return path.contains('/comment/') || path.endsWith('/comment');
  }

  static DanmakuCandidate candidateFromCommentUrl({
    required String url,
    required String sourceName,
    String title = '',
  }) {
    return DanmakuCandidate(
      url: url,
      kind: DanmakuSourceKind.direct,
      platform: sourceName,
      title: title,
    );
  }

  static String? bundleDanmuApiBase(String searchPageUrl) {
    final uri = Uri.tryParse(searchPageUrl.trim());
    if (uri == null || !uri.hasScheme) return null;
    final idx = uri.path.indexOf('/website/danmu');
    if (idx < 0) return null;
    return uri
        .replace(path: '${uri.path.substring(0, idx)}/website/danmu', query: '')
        .toString()
        .replaceAll(RegExp(r'\?$'), '');
  }

  /// Builds a custom-API URL from a template or bare endpoint.
  ///
  /// * Placeholders `{title} {name} {episode} {episodeIndex}
  ///   {episodeName} {id} {vodId} {siteKey} {flag}` (also `${...}`
  ///   and `{{...}}`) are replaced with URI-encoded values.
  /// * Without placeholders, `name/title/episode/episodeName/id`
  ///   query parameters are appended (FongMi/LogVar endpoints read
  ///   `name` + `episode`; generic APIs read `title`/`id`). Existing
  ///   query parameters are preserved; empty `name=`/`episode=` style
  ///   parameters are filled in.
  static String buildCustomApiUrl(
    String template,
    DanmakuRequestContext context,
  ) {
    return buildTemplateUrl(
      template,
      context,
      queryParameters: {
        'name': context.title,
        'title': context.title,
        if (context.effectiveEpisodeNumber != null)
          'episode': '${context.effectiveEpisodeNumber}',
        if (context.episodeName.isNotEmpty) 'episodeName': context.episodeName,
        if (context.id.isNotEmpty) 'id': context.id,
      },
    );
  }

  /// Shared template/query builder. [queryParameters] are only added
  /// when the template has no placeholders.
  static String buildTemplateUrl(
    String template,
    DanmakuRequestContext context, {
    Map<String, String> queryParameters = const {},
  }) {
    var url = template.trim();
    if (url.isEmpty) return '';
    final values = <String, String>{
      'title': context.title,
      'name': context.title,
      'vodName': context.title,
      'keyword': context.title,
      'episode': context.effectiveEpisodeNumber?.toString() ?? '',
      'episodeNumber': context.effectiveEpisodeNumber?.toString() ?? '',
      'episodeIndex': context.effectiveEpisodeIndex?.toString() ?? '',
      'episodeName': context.episodeName,
      'id': context.id,
      'vodId': context.id,
      'siteKey': context.siteKey,
      'flag': context.flag,
    };
    var replaced = false;
    url = url.replaceAllMapped(RegExp(r'\$\{(\w+)\}|\{\{(\w+)\}\}|\{(\w+)\}'), (
      match,
    ) {
      final key = match.group(1) ?? match.group(2) ?? match.group(3)!;
      final value = values[key];
      if (value == null) return match.group(0)!;
      replaced = true;
      return Uri.encodeComponent(value);
    });
    if (replaced) return url;

    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return url;
    final params = Map<String, String>.from(uri.queryParameters);
    queryParameters.forEach((key, value) {
      if (value.isEmpty) return;
      // Fill empty placeholders (name=&episode=), never overwrite a
      // value the user/config already pinned.
      if ((params[key] ?? '').isEmpty) params[key] = value;
    });
    return uri.replace(queryParameters: params).toString();
  }

  /// Ordered candidates for one playback:
  /// play `extra.danmaku` → `danmuPush` → custom API →
  /// config `danmuSearchUrl` (API or page).
  ///
  /// A bare LogVar/FongMi root (`http://host:9321`) also yields a
  /// `/danmaku?name=..&episode=..` fallback candidate.
  static List<DanmakuCandidate> resolveCandidates({
    required DanmakuRequestContext context,
    DanmakuSettings settings = DanmakuSettings.defaults,
    Object? playPayload,
    Object? config,
    String danmuSearchUrl = '',
    String pendingDanmuUrl = '',
    String? customApiUrl,
    String? baseUrl,
    Map<String, String> headers = const {},

    /// Explicit user-triggered load; bypasses [DanmakuSettings.autoLoad].
    bool manual = false,
  }) {
    final s = settings.normalized();
    if (!s.enabled) return const [];
    // v1.3.5 user directive: danmaku enabled => auto-load on entry,
    // never require manual search first (autoLoad flag no longer gates).
    final useCat = s.sourceMode != DanmakuSourceMode.custom;
    final useCustom = s.sourceMode != DanmakuSourceMode.cat;
    final candidates = <DanmakuCandidate>[];

    if (useCat) {
      candidates.addAll(
        fromPlayPayload(playPayload, baseUrl: baseUrl, headers: headers),
      );
    }

    final pushed = pendingDanmuUrl.trim();
    if (useCat && pushed.isNotEmpty) {
      candidates.add(
        DanmakuCandidate(
          url: _looksLikeUrl(pushed)
              ? resolveUrl(pushed, baseUrl: baseUrl)
              : pushed,
          kind: DanmakuSourceKind.danmuPush,
          headers: headers,
        ),
      );
    }

    // v1.4.13: cat-source bundled danmaku BEFORE custom APIs
    // (sourceMode auto = 猫源优先). Custom APIs used to race first
    // and could eat the whole request budget/time, so the bundle's
    // own danmaku source was never reached and manual search
    // reported 未搜到 even though the bundle had it.
    final searchUrl = danmuSearchUrl.trim().isNotEmpty
        ? danmuSearchUrl.trim()
        : danmuSearchUrlFromConfig(config);
    if (useCat && searchUrl.isNotEmpty) {
      final resolved = resolveUrl(searchUrl, baseUrl: baseUrl);
      if (looksLikeSearchPage(resolved)) {
        final apiBase = bundleDanmuApiBase(resolved);
        if (apiBase != null) {
          candidates.add(
            DanmakuCandidate(
              url: apiBase,
              kind: DanmakuSourceKind.bundleDanmuApi,
              headers: headers,
            ),
          );
        }
        candidates.add(
          DanmakuCandidate(
            url: buildSearchPageUrl(resolved, context),
            kind: DanmakuSourceKind.configSearchPage,
            headers: headers,
          ),
        );
      } else {
        candidates.add(
          DanmakuCandidate(
            url: buildCustomApiUrl(resolved, context),
            kind: DanmakuSourceKind.configSearch,
            headers: headers,
          ),
        );
      }
    }

    if (useCustom) {
      final apis = customApiUrl != null && customApiUrl.trim().isNotEmpty
          ? [DanmakuApiSource(url: customApiUrl.trim())]
          : s.enabledCustomApis;
      for (final api in apis) {
        candidates.add(
          DanmakuCandidate(
            url: buildCustomApiUrl(api.url, context),
            kind: DanmakuSourceKind.customApi,
            headers: headers,
          ),
        );
        final fongmi = _fongmiFallbackUrl(api.url, context);
        if (fongmi != null) {
          candidates.add(
            DanmakuCandidate(
              url: fongmi,
              kind: DanmakuSourceKind.customApi,
              headers: headers,
            ),
          );
        }
      }
    }

    return _dedupe(candidates);
  }

  /// `http://host:9321` → `http://host:9321/danmaku?name=..&episode=..`
  /// for LogVar deployments whose root does not answer directly.
  static String? _fongmiFallbackUrl(
    String custom,
    DanmakuRequestContext context,
  ) {
    if (custom.contains('{')) return null;
    final uri = Uri.tryParse(custom.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    final path = uri.path.replaceAll(RegExp(r'/+$'), '');
    if (path.isNotEmpty) return null;
    return buildCustomApiUrl(uri.replace(path: '/danmaku').toString(), context);
  }

  /// Resolves [url] against [baseUrl]; leaves absolute/data URLs alone.
  static String resolveUrl(String url, {String? baseUrl}) {
    // Bundle advertises nominal loopback port; running bundle may
    // listen elsewhere — rewrite to the live base port or the
    // danmaku search hits connection refused.
    final u = Uri.tryParse(url.trim());
    final b = Uri.tryParse(baseUrl ?? '');
    if (u != null &&
        b != null &&
        (u.host == '127.0.0.1' || u.host == 'localhost') &&
        (b.host == '127.0.0.1' || b.host == 'localhost') &&
        b.hasPort &&
        u.port != b.port) {
      return u.replace(host: b.host, port: b.port).toString();
    }
    final trimmed = url.trim();
    if (trimmed.isEmpty) return trimmed;
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.hasScheme) return trimmed;
    if (baseUrl == null || baseUrl.trim().isEmpty) return trimmed;
    final base = Uri.tryParse(baseUrl.trim());
    if (base == null || !base.hasScheme) return trimmed;
    try {
      return base.resolve(trimmed).toString();
    } catch (_) {
      return trimmed;
    }
  }

  static bool _looksLikeUrl(String text) {
    final uri = Uri.tryParse(text.trim());
    return uri != null &&
        (uri.hasScheme || text.startsWith('/') || text.startsWith('./'));
  }

  static Object? _decodeMaybeJson(Object? value) {
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
        try {
          return jsonDecode(trimmed);
        } catch (_) {
          return value;
        }
      }
    }
    return value;
  }

  static Map<String, dynamic> _stringKeyMap(Map<dynamic, dynamic> map) {
    return map.map((k, v) => MapEntry(k.toString(), v));
  }

  static String? _firstString(Map<String, dynamic> map, List<String> keys) {
    for (final key in keys) {
      final value = map[key]?.toString().trim() ?? '';
      if (value.isNotEmpty) return value;
    }
    return null;
  }

  static Map<String, String> _headersFrom(Map<String, dynamic> map) {
    final raw = map['headers'] ?? map['header'];
    if (raw is! Map) return const {};
    final headers = <String, String>{};
    raw.forEach((k, v) {
      final key = k.toString().trim();
      final value = (v ?? '').toString().trim();
      if (key.isNotEmpty && value.isNotEmpty) headers[key] = value;
    });
    return headers;
  }

  static List<DanmakuCandidate> _dedupe(List<DanmakuCandidate> candidates) {
    final seen = <String>{};
    return [
      for (final candidate in candidates)
        if (candidate.url.isNotEmpty && seen.add(candidate.url)) candidate,
    ];
  }

  // -- Search responses -----------------------------------------------------

  /// Parses a search-API response into candidates, flattening
  /// `{animeTitle, episodes:[{episodeTitle, episodeId}]}` (DanDanPlay),
  /// `{title, list:[...]}`, plain `{title, url}` rows, etc. Each
  /// candidate carries its [DanmakuMatcher.score] for [context];
  /// wrong-episode/unrelated rows are dropped. Sorted best-first.
  static String platformOf(Map<dynamic, dynamic> map) {
    for (final k in const [
      'platform',
      'platformName',
      'sourceName',
      'siteName',
      'provider',
      'channel',
      'source',
      'site',
      'from',
    ]) {
      final v = map[k];
      if ((v is String || v is num) && '$v'.trim().isNotEmpty) {
        return '$v'.trim();
      }
    }
    return '';
  }

  static List<DanmakuCandidate> parseSearchResults(
    Object? payload, {
    required DanmakuRequestContext context,
    String? baseUrl,
    Map<String, String> headers = const {},
  }) {
    final decoded = _decodeMaybeJson(payload);
    final out = <DanmakuCandidate>[];

    void addCandidate({
      required String title,
      String episodeName = '',
      int? episodeNumber,
      required String url,
      String platform = '',
    }) {
      if (url.trim().isEmpty) return;
      final score = DanmakuMatcher.score(
        candidateTitle: title,
        candidateEpisodeName: episodeName,
        candidateEpisodeNumber: episodeNumber,
        context: context,
      );
      if (score < 0) return;
      out.add(
        DanmakuCandidate(
          url: resolveUrl(url, baseUrl: baseUrl),
          kind: DanmakuSourceKind.searchResult,
          headers: headers,
          title: DanmakuCandidate.cleanCandidateTitle(title),
          episodeName: episodeName,
          episodeNumber:
              episodeNumber ??
              DanmakuMatcher.extractEpisodeNumber(episodeName) ??
              (episodeName.trim().isEmpty
                  ? null
                  : out
                            .where(
                              (e) =>
                                  danmakuSeriesTitle(e.title) ==
                                  danmakuSeriesTitle(title),
                            )
                            .length +
                        1),
          score: score,
          platform: platform.isNotEmpty
              ? platform
              : DanmakuCandidate.platformFromRawTitle(title, episodeName),
        ),
      );
    }

    void visit(
      Object? node,
      String parentTitle,
      int depth, [
      String parentPlatform = '',
    ]) {
      if (node == null || depth > 6) return;
      if (node is List) {
        for (final entry in node) {
          visit(entry, parentTitle, depth + 1, parentPlatform);
        }
        return;
      }
      if (node is! Map) return;
      final map = _stringKeyMap(node);
      final title =
          _firstString(map, const [
            'animeTitle',
            'title',
            'name',
            'vod_name',
            'vodName',
            'seriesTitle',
          ]) ??
          parentTitle;
      final platformRaw = platformOf(map);
      final platform = platformRaw.isNotEmpty ? platformRaw : parentPlatform;
      final episodeName =
          _firstString(map, const [
            'episodeTitle',
            'episodeName',
            'epName',
            'remark',
            'vod_remarks',
          ]) ??
          '';
      final episodeNumberRaw = map['episodeNumber'] ?? map['episode'];
      final episodeNumber =
          (episodeNumberRaw is num
              ? episodeNumberRaw.toInt()
              : int.tryParse('${episodeNumberRaw ?? ''}'.trim())) ??
          DanmakuMatcher.extractEpisodeNumber(episodeName);

      final directUrl = _firstString(map, const [
        'danmakuUrl',
        'danmuUrl',
        'commentUrl',
        'url',
        'link',
        'href',
      ]);
      final episodeId = _firstString(map, const [
        'episodeId',
        'commentId',
        'cid',
      ]);
      final animeId = _firstString(map, const ['animeId', 'bangumiId']);

      // Nested episode lists first: they carry the exact episode.
      var hasNested = false;
      for (final key in const [
        'episodes',
        'episodeList',
        'list',
        'items',
        'data',
        'animes',
        'results',
        'result',
      ]) {
        final child = map[key];
        if (child is List && child.isNotEmpty) {
          // A `list` of danmaku comments is not a search result; the
          // loader tries danmaku parsing before search parsing, and
          // comment rows have no title/url so they add nothing here.
          hasNested = true;
          visit(child, title, depth + 1, platform);
        } else if (child is Map) {
          hasNested = true;
          visit(child, title, depth + 1, platform);
        }
      }
      if (hasNested && episodeId == null && directUrl == null) return;

      if (directUrl != null) {
        addCandidate(
          title: DanmakuCandidate.cleanCandidateTitle(title),
          episodeName: episodeName,
          episodeNumber: episodeNumber,
          url: directUrl,
          platform: (platform.isNotEmpty && platform != '其他')
              ? platform
              : DanmakuCandidate.platformFromRawTitle(title, episodeName),
        );
      } else if (episodeId != null) {
        addCandidate(
          title: DanmakuCandidate.cleanCandidateTitle(title),
          episodeName: episodeName,
          episodeNumber: episodeNumber,
          url: _commentUrlForId(episodeId, baseUrl),
          platform: (platform.isNotEmpty && platform != '其他')
              ? platform
              : DanmakuCandidate.platformFromRawTitle(title, episodeName),
        );
      } else if (animeId != null && !hasNested) {
        // Title-level hit: fetch its episode list next round.
        addCandidate(
          title: DanmakuCandidate.cleanCandidateTitle(title),
          episodeName: episodeName,
          episodeNumber: episodeNumber,
          url: _bangumiUrlForId(animeId, baseUrl),
          platform: (platform.isNotEmpty && platform != '其他')
              ? platform
              : DanmakuCandidate.platformFromRawTitle(title, episodeName),
        );
      }
    }

    visit(decoded, '', 0);
    out.sort((a, b) => (b.score ?? 0).compareTo(a.score ?? 0));
    return _dedupe(out);
  }

  /// DanDanPlay comment endpoint for an episode/comment id, derived
  /// from the search URL's `/api/v2/...` prefix when present.
  static String _commentUrlForId(String id, String? baseUrl) {
    final base = baseUrl == null ? null : Uri.tryParse(baseUrl);
    if (base != null && base.hasScheme) {
      final apiIndex = base.path.indexOf('/api/v2');
      if (apiIndex >= 0) {
        return base
            .replace(
              path: '${base.path.substring(0, apiIndex)}/api/v2/comment/$id',
              queryParameters: {'format': 'json'},
            )
            .toString();
      }
      if (base.path.contains('search')) {
        return base
            .replace(
              path: '/api/v2/comment/$id',
              queryParameters: {'format': 'json'},
            )
            .toString();
      }
      final params = Map<String, String>.from(base.queryParameters)
        ..['id'] = id;
      return base.replace(queryParameters: params).toString();
    }
    return id;
  }

  static String _bangumiUrlForId(String id, String? baseUrl) {
    final base = baseUrl == null ? null : Uri.tryParse(baseUrl);
    if (base != null && base.hasScheme) {
      final apiIndex = base.path.indexOf('/api/v2');
      if (apiIndex >= 0) {
        return base
            .replace(
              path: '${base.path.substring(0, apiIndex)}/api/v2/bangumi/$id',
              query: '',
            )
            .toString()
            .replaceAll(RegExp(r'\?$'), '');
      }
      return base
          .replace(path: '/api/v2/bangumi/$id', query: '')
          .toString()
          .replaceAll(RegExp(r'\?$'), '');
    }
    return id;
  }
}

// ---------------------------------------------------------------------------
// Loading
// ---------------------------------------------------------------------------

/// Fetches a danmaku/search URL as text. Injectable for tests.
typedef DanmakuTextFetcher = Future<String> Function(
  Uri url,
  Map<String, String> headers,
);

class DanmakuLoadResult {
  const DanmakuLoadResult({
    required this.items,
    this.sourceUrl = '',
    this.kind,
    this.attemptedUrls = const [],
    this.errors = const [],
    this.searchPageUrl = '',
  });

  /// Blocked-word filtered, sorted items (empty when nothing loaded).
  final List<DanmakuItem> items;

  /// URL that produced [items].
  final String sourceUrl;
  final DanmakuSourceKind? kind;

  /// Every URL fetched, in order (diagnostics).
  final List<String> attemptedUrls;

  /// Human-readable per-attempt failures (diagnostics; never throws).
  final List<String> errors;

  /// When the only remaining avenue is the config search *page*, its
  /// prefilled URL for the caller to open in a WebView. The page then
  /// answers via `danmuPush`.
  final String searchPageUrl;

  bool get isEmpty => items.isEmpty;
  bool get hasSearchPage => searchPageUrl.isNotEmpty;
}

/// Fetches danmaku from the ordered protocol candidates, following
/// search responses (title/episode matched) up to a small depth.
class DanmakuLoader {
  DanmakuLoader({
    this._fetcher,
    cupo_http.HttpClient? httpClient,
    this.requestTimeout = const Duration(seconds: 10),
    this.maxAttempts = 32,
    this.maxSearchDepth = 3,
    this.maxItems = DanmakuParser.defaultMaxItems,
  }) : _http = httpClient;

  final DanmakuTextFetcher? _fetcher;
  final cupo_http.HttpClient? _http;
  final Duration requestTimeout;

  /// Total HTTP fetches per load (all candidates + search hops).
  final int maxAttempts;

  /// Search-response hops (search → bangumi → comment = 2).
  final int maxSearchDepth;
  final int maxItems;

  Future<String> _fetch(
    Uri url,
    Map<String, String> headers, {
    Duration? timeout,
  }) async {
    Future<String> once() {
      final fetcher = _fetcher;
      if (fetcher != null) {
        return fetcher(url, headers).timeout(timeout ?? requestTimeout);
      }
      final http = _http ?? cupo_http.HttpClient();
      return http.getTextSmartEncoding(
        url.toString(),
        headers: headers.isEmpty ? null : headers,
        receiveTimeout: timeout ?? requestTimeout,
      );
    }

    try {
      return await once();
    } catch (e) {
      // Bundle/API may still be waking: one retry on transient
      // network failures (refused/reset/timeout/handshake).
      final msg = '$e'.toLowerCase();
      if (msg.contains('connection refused') ||
          msg.contains('connection reset') ||
          msg.contains('connection closed') ||
          msg.contains('socket') ||
          msg.contains('handshake') ||
          msg.contains('timed out') ||
          msg.contains('timeout')) {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        return once();
      }
      rethrow;
    }
  }

  /// Bundle built-in danmaku API (9280-family): setting -> search
  /// each enabled source -> best title/episode match -> comment XML.
  /// Measured live: setting returns urls[{name,address,enabled}] +
  /// format; search?source=&anime= returns animes[{animeTitle,
  /// episodes[{episodeId,episodeTitle}]}]; comment?source=&
  /// episodeId=&format=xml returns Bilibili XML.
  Future<DanmakuLoadResult?> _attemptBundleDanmuApi(
    DanmakuCandidate candidate, {
    required DanmakuRequestContext context,
    required DanmakuSettings settings,
    required List<String> attempted,
    required List<String> errors,
    required String searchPageUrl,
    required bool Function() consumeBudget,
  }) async {
    final base = candidate.url.replaceAll(RegExp(r'/+$'), '');
    Future<String?> fetch(String url, {Duration? timeout}) async {
      if (!consumeBudget()) return null;
      if (attempted.contains(url)) return null;
      attempted.add(url);
      try {
        return await _fetch(
          Uri.parse(url),
          candidate.headers,
          timeout: timeout ?? const Duration(seconds: 20),
        );
      } catch (e) {
        errors.add('bundleDanmuApi $url: $e');
        return null;
      }
    }

    final settingBody = await fetch('$base/setting');
    if (settingBody == null) return null;
    var format = 'xml';
    final sources = <String>[];
    bool isEnabled(Object? v) =>
        v == null ||
        v == true ||
        v == 1 ||
        v.toString() == 'true' ||
        v.toString() == '1';
    try {
      final decoded = jsonDecode(settingBody);
      // Tolerant shapes: {data:{format,urls[]}} (9280 measured),
      // {urls[]}, {data:[...]}, {data:{danmuUrls[]}} across forks.
      final data = decoded is Map ? decoded['data'] : null;
      final holder = data is Map ? data : (decoded is Map ? decoded : null);
      if (holder != null) {
        format = (holder['format'] ?? 'xml').toString();
      }
      final urls =
          holder?['urls'] ??
          holder?['danmuUrls'] ??
          holder?['sources'] ??
          (data is List ? data : null);
      if (urls is List) {
        for (final u in urls) {
          if (u is Map && isEnabled(u['enabled'])) {
            final address = (u['address'] ?? u['url'] ?? u['api'] ?? '')
                .toString()
                .trim();
            if (address.isNotEmpty && !sources.contains(address)) {
              sources.add(address);
            }
          } else if (u is String && u.trim().isNotEmpty) {
            if (!sources.contains(u.trim())) sources.add(u.trim());
          }
        }
      }
    } catch (e) {
      errors.add('bundleDanmuApi setting parse: $e');
      return null;
    }
    if (sources.isEmpty) {
      errors.add('bundleDanmuApi: no enabled danmaku source in setting');
      return null;
    }

    // (score, commentUrl). v1.4.13: search EVERY enabled source
    // (was take(4): a working source listed 5th+ was never tried
    // and search reported 未搜到), concurrently so dead sources
    // cannot serially eat the timeout budget.
    final matches = <(double, String)>[];
    var sawAnyAnime = false;
    Future<void> searchSource(String source, String title, String param) async {
      final searchUrl = Uri.parse('$base/search')
          .replace(queryParameters: {'source': source, param: title})
          .toString();
      final body = await fetch(searchUrl);
      if (body == null) return;
      try {
        final decoded = jsonDecode(body);
        // Tolerant: {animes[]} measured; forks wrap {data:{animes[]}},
        // {data:[]}, {results:[]}.
        final data = decoded is Map ? decoded['data'] : null;
        final animes = decoded is Map
            ? (decoded['animes'] ??
                  decoded['results'] ??
                  (data is Map ? (data['animes'] ?? data['results']) : data))
            : decoded;
        if (animes is! List) return;
        if (animes.isNotEmpty) sawAnyAnime = true;
        for (final anime in animes) {
          if (anime is! Map) continue;
          final animeTitle =
              (anime['animeTitle'] ?? anime['title'] ?? anime['name'] ?? '')
                  .toString();
          final episodes =
              anime['episodes'] ?? anime['episode'] ?? anime['list'];
          if (episodes is! List) continue;
          for (final ep in episodes) {
            if (ep is! Map) continue;
            final episodeId = (ep['episodeId'] ?? ep['id'] ?? '').toString();
            if (episodeId.isEmpty) continue;
            final score = DanmakuMatcher.score(
              candidateTitle: animeTitle,
              candidateEpisodeName:
                  (ep['episodeTitle'] ?? ep['title'] ?? ep['name'] ?? '')
                      .toString(),
              context: context,
            );
            if (score < 0) continue;
            final commentUrl = Uri.parse('$base/comment')
                .replace(
                  queryParameters: {
                    'source': source,
                    'episodeId': episodeId,
                    'format': format,
                  },
                )
                .toString();
            matches.add((score, commentUrl));
          }
        }
      } catch (e) {
        errors.add('bundleDanmuApi search parse: $e');
      }
    }

    final capped = sources.take(12).toList();
    await Future.wait([
      for (final source in capped) searchSource(source, context.title, 'anime'),
    ]);
    if (matches.isEmpty) {
      // Title-form / param-name variants: some forks index the
      // cleaned title only, some read keyword= instead of anime=.
      final cleaned = TitleCleaner.cleanTitle(context.title);
      final variants = <(String, String)>[
        if (cleaned.isNotEmpty && cleaned != context.title) (cleaned, 'anime'),
        if (!sawAnyAnime) (context.title, 'keyword'),
      ];
      for (final (title, param) in variants) {
        await Future.wait([
          for (final source in capped) searchSource(source, title, param),
        ]);
        if (matches.isNotEmpty) break;
      }
    }
    if (matches.isEmpty) {
      errors.add('bundleDanmuApi: no title/episode match for ${context.title}');
      return null;
    }
    matches.sort((a, b) => b.$1.compareTo(a.$1));
    for (final (_, commentUrl) in matches.take(3)) {
      final body = await fetch(commentUrl);
      if (body == null) continue;
      final parsed = DanmakuParser.parse(body, maxItems: maxItems);
      if (parsed.isNotEmpty) {
        return DanmakuLoadResult(
          items: settings.filterItems(parsed),
          sourceUrl: commentUrl,
          kind: DanmakuSourceKind.bundleDanmuApi,
          attemptedUrls: attempted,
          errors: errors,
          searchPageUrl: searchPageUrl,
        );
      }
      errors.add('bundleDanmuApi $commentUrl: empty danmaku');
    }
    return null;
  }

  /// Loads danmaku for one playback. Never throws: failures are
  /// collected in [DanmakuLoadResult.errors] and the next candidate
  /// is tried. Returns empty when disabled or nothing matched.
  Future<List<DanmakuCandidate>> searchCandidates({
    required DanmakuRequestContext context,
    DanmakuSettings settings = DanmakuSettings.defaults,
    String danmuSearchUrl = '',
    String? baseUrl,
    Map<String, String> headers = const {},
  }) async {
    final out = <DanmakuCandidate>[];
    final seen = <String>{};
    void addAll(Iterable<DanmakuCandidate> list) {
      for (final c in list) {
        final key = '${c.url}|${c.platform}|${c.episodeName}';
        if (c.url.isNotEmpty && seen.add(key)) out.add(c);
      }
    }

    final candidates = DanmakuSources.resolveCandidates(
      context: context,
      settings: settings,
      danmuSearchUrl: danmuSearchUrl,
      baseUrl: baseUrl,
      headers: headers,
      manual: true,
    );
    for (final candidate in candidates) {
      if (candidate.kind == DanmakuSourceKind.bundleDanmuApi) {
        addAll(await _bundleCandidates(candidate, context));
      } else if (candidate.kind == DanmakuSourceKind.configSearch ||
          candidate.kind == DanmakuSourceKind.customApi) {
        try {
          final body = await _fetch(
            Uri.parse(candidate.url),
            candidate.headers,
          );
          addAll(
            DanmakuSources.parseSearchResults(
              body,
              context: context,
              baseUrl: candidate.url,
              headers: candidate.headers,
            ),
          );
        } catch (_) {}
      }
    }
    out.sort((a, b) {
      final p = a.platform.compareTo(b.platform);
      if (p != 0) return p;
      final t = a.title.compareTo(b.title);
      if (t != 0) return t;
      return (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0);
    });
    return out.take(300).toList();
  }

  Future<List<DanmakuCandidate>> _bundleCandidates(
    DanmakuCandidate candidate,
    DanmakuRequestContext context,
  ) async {
    final base = candidate.url.replaceAll(RegExp(r'/+$'), '');
    final out = <DanmakuCandidate>[];
    try {
      final settingBody = await _fetch(
        Uri.parse('$base/setting'),
        candidate.headers,
        timeout: const Duration(seconds: 20),
      );
      final decoded = jsonDecode(settingBody);
      final data = decoded is Map ? decoded['data'] : null;
      final holder = data is Map ? data : (decoded is Map ? decoded : null);
      final format = (holder?['format'] ?? 'xml').toString();
      final urls =
          holder?['urls'] ??
          holder?['danmuUrls'] ??
          holder?['sources'] ??
          (data is List ? data : null);
      final sources = <(String, String)>[];
      bool isEnabled(Object? v) =>
          v == null ||
          v == true ||
          v == 1 ||
          v.toString() == 'true' ||
          v.toString() == '1';
      if (urls is List) {
        for (final u in urls) {
          if (u is Map && isEnabled(u['enabled'])) {
            final address = (u['address'] ?? u['url'] ?? u['api'] ?? '')
                .toString()
                .trim();
            // platform = setting entry name only when the interface provides it; never invented
            final name = (u['name'] ?? '').toString().trim();
            if (address.isNotEmpty) sources.add((name, address));
          } else if (u is String && u.trim().isNotEmpty) {
            sources.add(('', u.trim()));
          }
        }
      }
      Future<void> searchSource((String, String) src) async {
        final (name, address) = src;
        try {
          final searchUrl = Uri.parse('$base/search')
              .replace(
                queryParameters: {'source': address, 'anime': context.title},
              )
              .toString();
          final body = await _fetch(
            Uri.parse(searchUrl),
            candidate.headers,
            timeout: const Duration(seconds: 20),
          );
          final dec = jsonDecode(body);
          final d2 = dec is Map ? dec['data'] : null;
          final animes = dec is Map
              ? (dec['animes'] ??
                    dec['results'] ??
                    (d2 is Map ? (d2['animes'] ?? d2['results']) : d2))
              : dec;
          if (animes is! List) return;
          for (final anime in animes) {
            if (anime is! Map) continue;
            final animeTitle =
                (anime['animeTitle'] ?? anime['title'] ?? anime['name'] ?? '')
                    .toString();
            // platform field on anime/episode only if present, else setting name, else empty
            var platform = DanmakuSources.platformOf(anime);
            if (platform.isEmpty) platform = name;
            final episodes =
                anime['episodes'] ?? anime['episode'] ?? anime['list'];
            if (episodes is! List) continue;
            for (final ep in episodes) {
              if (ep is! Map) continue;
              final episodeId = (ep['episodeId'] ?? ep['id'] ?? '').toString();
              if (episodeId.isEmpty) continue;
              final epName =
                  (ep['episodeTitle'] ?? ep['title'] ?? ep['name'] ?? '')
                      .toString();
              var epPlatform = DanmakuSources.platformOf(ep);
              if (epPlatform.isEmpty) epPlatform = platform;
              final score = DanmakuMatcher.score(
                candidateTitle: animeTitle,
                candidateEpisodeName: epName,
                context: context,
              );
              if (score < 0) continue;
              final commentUrl = Uri.parse('$base/comment')
                  .replace(
                    queryParameters: {
                      'source': address,
                      'episodeId': episodeId,
                      'format': format,
                    },
                  )
                  .toString();
              out.add(
                DanmakuCandidate(
                  url: commentUrl,
                  kind: DanmakuSourceKind.searchResult,
                  headers: candidate.headers,
                  title: animeTitle,
                  episodeName: epName,
                  episodeNumber: DanmakuMatcher.extractEpisodeNumber(epName),
                  score: score,
                  platform: epPlatform,
                ),
              );
            }
          }
        } catch (_) {}
      }

      await Future.wait([
        for (final src in sources.take(12)) searchSource(src),
      ]);
    } catch (_) {}
    return out;
  }

  Future<DanmakuLoadResult> loadCandidate(
    DanmakuCandidate candidate, {
    required DanmakuRequestContext context,
    DanmakuSettings settings = DanmakuSettings.defaults,
  }) => loadFromCandidates([candidate], context: context, settings: settings);
  Future<DanmakuLoadResult> loadForPlayback({
    required DanmakuRequestContext context,
    DanmakuSettings settings = DanmakuSettings.defaults,
    Object? playPayload,
    Object? config,
    String danmuSearchUrl = '',
    String pendingDanmuUrl = '',
    String? customApiUrl,
    String? baseUrl,
    Map<String, String> headers = const {},
    bool manual = false,
  }) {
    final candidates = DanmakuSources.resolveCandidates(
      context: context,
      settings: settings,
      playPayload: playPayload,
      config: config,
      danmuSearchUrl: danmuSearchUrl,
      pendingDanmuUrl: pendingDanmuUrl,
      customApiUrl: customApiUrl,
      baseUrl: baseUrl,
      headers: headers,
      manual: manual,
    );
    return loadFromCandidates(candidates, context: context, settings: settings);
  }

  Future<DanmakuLoadResult> loadFromCandidates(
    List<DanmakuCandidate> candidates, {
    required DanmakuRequestContext context,
    DanmakuSettings settings = DanmakuSettings.defaults,
  }) async {
    if (!settings.enabled) return const DanmakuLoadResult(items: []);
    candidates = danmakuSortBySourcePriority(candidates);
    final attempted = <String>[];
    final errors = <String>[];
    var searchPageUrl = '';
    var budget = maxAttempts;

    Future<DanmakuLoadResult?> attempt(
      DanmakuCandidate candidate,
      int searchDepth,
    ) async {
      if (budget <= 0) return null;
      final raw = candidate.url.trim();
      if (raw.isEmpty) return null;

      // Inline payload (extra.danmaku sometimes embeds XML/JSON).
      if (!DanmakuSources._looksLikeUrl(raw)) {
        final parsed = DanmakuParser.parse(raw, maxItems: maxItems);
        if (parsed.isNotEmpty) {
          return DanmakuLoadResult(
            items: settings.filterItems(parsed),
            sourceUrl: '',
            kind: candidate.kind,
            attemptedUrls: attempted,
            errors: errors,
            searchPageUrl: searchPageUrl,
          );
        }
        errors.add('${candidate.kind.name}: inline payload unparseable');
        return null;
      }

      final uri = Uri.tryParse(raw);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
        errors.add('${candidate.kind.name}: unsupported URL $raw');
        return null;
      }
      if (attempted.contains(raw)) return null;
      attempted.add(raw);
      budget--;

      final String body;
      try {
        body = await _fetch(uri, candidate.headers);
      } catch (e) {
        errors.add('${candidate.kind.name} $raw: $e');
        return null;
      }

      final parsed = DanmakuParser.parse(body, maxItems: maxItems);
      if (parsed.isNotEmpty) {
        return DanmakuLoadResult(
          items: settings.filterItems(parsed),
          sourceUrl: raw,
          kind: candidate.kind,
          attemptedUrls: attempted,
          errors: errors,
          searchPageUrl: searchPageUrl,
        );
      }

      // Not danmaku: maybe a search response. Match title/episode and
      // follow the best result (comment URL or episode list).
      if (searchDepth < maxSearchDepth) {
        final results = DanmakuSources.parseSearchResults(
          body,
          context: context,
          baseUrl: raw,
          headers: candidate.headers,
        );
        // Cap search hops per candidate: a long result list must not
        // eat the whole budget and starve later candidates (config
        // search / next custom API) — that made auto-danmaku depend
        // on how many rows the first API happened to return.
        for (final result in results.take(8)) {
          if (budget <= 0) break;
          final loaded = await attempt(result, searchDepth + 1);
          if (loaded != null && loaded.items.isNotEmpty) return loaded;
        }
        if (results.isEmpty) {
          errors.add('${candidate.kind.name} $raw: no danmaku / no match');
        }
      } else {
        errors.add('${candidate.kind.name} $raw: no danmaku');
      }
      return null;
    }

    // Custom APIs race concurrently (first non-empty wins); cat/search
    // candidates keep priority order around them.
    final customCandidates = [
      for (final c in candidates)
        if (c.kind == DanmakuSourceKind.customApi && c.isFetchable) c,
    ];
    var customRaced = false;
    for (final candidate in candidates) {
      if (!candidate.isFetchable) {
        searchPageUrl = candidate.url;
        continue;
      }
      if (budget <= 0) break;
      if (candidate.kind == DanmakuSourceKind.bundleDanmuApi) {
        final loaded = await _attemptBundleDanmuApi(
          candidate,
          context: context,
          settings: settings,
          attempted: attempted,
          errors: errors,
          searchPageUrl: searchPageUrl,
          consumeBudget: () {
            if (budget <= 0) return false;
            budget--;
            return true;
          },
        );
        if (loaded != null && loaded.items.isNotEmpty) return loaded;
        continue;
      }
      if (candidate.kind == DanmakuSourceKind.customApi) {
        if (customRaced) continue;
        customRaced = true;
        final results = await Future.wait([
          for (final c in customCandidates) attempt(c, 0),
        ]);
        for (final loaded in results) {
          if (loaded != null && loaded.items.isNotEmpty) return loaded;
        }
        continue;
      }
      final loaded = await attempt(candidate, 0);
      if (loaded != null && loaded.items.isNotEmpty) return loaded;
    }

    // v1.4.13: a derived/guessed bundle danmu page whose setting
    // endpoint failed does not exist on this bundle — do not
    // advertise a dead 打开弹幕搜索页 button for it.
    final bundleSettingFailed = errors.any(
      (e) => e.startsWith('bundleDanmuApi ') && e.contains('/setting'),
    );
    return DanmakuLoadResult(
      items: const [],
      attemptedUrls: attempted,
      errors: errors,
      searchPageUrl: bundleSettingFailed ? '' : searchPageUrl,
    );
  }
}

// ---------------------------------------------------------------------------
// Timeline & lane layout (pure; the overlay paints these placements)
// ---------------------------------------------------------------------------

/// Sorted items with binary-search window queries.
class DanmakuTimeline {
  DanmakuTimeline(Iterable<DanmakuItem> items)
    : items = List.unmodifiable(
        List.of(items)..sort((a, b) => a.time.compareTo(b.time)),
      );

  final List<DanmakuItem> items;

  bool get isEmpty => items.isEmpty;
  int get length => items.length;

  /// Index of the first item at or after [time].
  int lowerBound(Duration time) {
    var lo = 0;
    var hi = items.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (items[mid].time < time) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  /// Items whose appearance time lies in `[start, end)`, with their
  /// stable indices in [items].
  List<(int, DanmakuItem)> window(Duration start, Duration end) {
    final from = lowerBound(start);
    final to = lowerBound(end);
    return [for (var i = from; i < to; i++) (i, items[i])];
  }
}

/// One item placed on screen for a given playback position.
class DanmakuPlacement {
  const DanmakuPlacement({
    required this.index,
    required this.item,
    required this.lane,
    required this.x,
    required this.y,
    required this.textWidth,
    required this.progress,
    this.fancy = false,
  });

  /// Stable index into the allocator's item list.
  final int index;
  final DanmakuItem item;
  final int lane;

  /// Top-left corner in logical pixels.
  final double x;
  final double y;
  final double textWidth;

  /// 0 at appearance, 1 when it leaves / expires.
  final double progress;

  /// Decorated as fancy （花样） danmaku; [item] text already carries
  /// any role-name prefix.
  final bool fancy;
}

/// Assigns danmaku to horizontal lanes without overlap, with a hard
/// on-screen cap. Stateful: an item keeps its lane until it expires,
/// so nothing jumps mid-flight. Seeks reset the assignment.
///
/// Scrolling and top items share the top lane pool (they would
/// otherwise paint over each other); bottom items use their own pool
/// anchored to the bottom of the display area.
class DanmakuLaneAllocator {
  DanmakuLaneAllocator({
    required List<DanmakuItem> items,
    this.settings = DanmakuSettings.defaults,
    this.baseScrollDuration = const Duration(seconds: 9),
    this.fixedDuration = const Duration(milliseconds: 4500),
    this.laneGap = 28.0,
  }) {
    final s = settings.normalized();
    final filtered = s.filterItems(items);
    _fancyIndices = {
      for (var i = 0; i < filtered.length; i++)
        if (s.isFancy(filtered[i])) i,
    };
    timeline = DanmakuTimeline([
      for (final item in filtered) s.displayItemFor(item),
    ]);
  }

  late final DanmakuTimeline timeline;
  final DanmakuSettings settings;

  /// Timeline indices decorated as fancy danmaku (verdict taken on the
  /// original item, before any role-name prefix was applied).
  late final Set<int> _fancyIndices;

  bool isFancyIndex(int index) => _fancyIndices.contains(index);

  /// Crossing time at speed 1.0; effective duration divides by
  /// [DanmakuSettings.speed].
  final Duration baseScrollDuration;
  final Duration fixedDuration;

  /// Minimum horizontal gap before a lane accepts the next scroller.
  final double laneGap;

  final Map<int, int> _laneByIndex = {};
  final Set<int> _dropped = {};
  Duration? _lastPosition;

  Duration get scrollDuration => Duration(
    microseconds:
        (baseScrollDuration.inMicroseconds / settings.normalized().speed)
            .round(),
  );

  void reset() {
    _laneByIndex.clear();
    _dropped.clear();
    _lastPosition = null;
  }

  /// Placements for [position] in a [viewportWidth]×[viewportHeight]
  /// box. [textWidthOf] measures an item at the current font size
  /// (the overlay passes a cached TextPainter measurement).
  List<DanmakuPlacement> layout({
    required Duration position,
    required double viewportWidth,
    required double viewportHeight,
    required double Function(DanmakuItem item) textWidthOf,
  }) {
    final s = settings.normalized();
    // Timing shift: positive delaySeconds shows danmaku later.
    position =
        position - Duration(microseconds: (s.delaySeconds * 1000000).round());
    if (!s.enabled ||
        timeline.isEmpty ||
        viewportWidth <= 0 ||
        viewportHeight <= 0 ||
        s.maxOnScreen <= 0) {
      return const [];
    }

    // Seek detection: jumping backwards, or forwards past everything
    // on screen, invalidates lane assignments.
    final last = _lastPosition;
    if (last != null &&
        (position < last - const Duration(seconds: 1) ||
            position > last + scrollDuration + const Duration(seconds: 2))) {
      _laneByIndex.clear();
      _dropped.clear();
    }
    _lastPosition = position;

    final laneHeight = s.laneHeight;
    final areaHeight = math.max(
      0.0,
      viewportHeight * s.effectiveAreaFraction - s.topMargin,
    );
    var laneCount = math.max(
      1,
      math.min(40, (areaHeight / laneHeight).floor()),
    );
    if (s.maxLines > 0) laneCount = math.min(laneCount, s.maxLines);

    final scroll = scrollDuration;
    final windowStart =
        position - (scroll > fixedDuration ? scroll : fixedDuration);
    final active = timeline
        .window(windowStart, position + const Duration(milliseconds: 1))
        .where((entry) {
          final item = entry.$2;
          final age = position - item.time;
          if (age.isNegative) return false;
          return age < (item.mode.isScrolling ? scroll : fixedDuration);
        })
        .toList();

    final activeIndices = active.map((e) => e.$1).toSet();
    _laneByIndex.removeWhere((index, _) => !activeIndices.contains(index));
    _dropped.removeWhere((index) => !activeIndices.contains(index));

    double progressOf(DanmakuItem item) {
      final total = item.mode.isScrolling ? scroll : fixedDuration;
      return (position - item.time).inMicroseconds / total.inMicroseconds;
    }

    double xOf(DanmakuItem item, double width) {
      final progress = progressOf(item);
      return switch (item.mode) {
        DanmakuMode.scroll =>
          viewportWidth - progress * (viewportWidth + width),
        DanmakuMode.reverse => -width + progress * (viewportWidth + width),
        DanmakuMode.top || DanmakuMode.bottom => (viewportWidth - width) / 2,
      };
    }

    // Occupancy per pool: lane -> active entries already placed.
    final topPool = <int, List<(DanmakuItem, double)>>{};
    final bottomPool = <int, List<(DanmakuItem, double)>>{};
    Map<int, List<(DanmakuItem, double)>> poolFor(DanmakuItem item) =>
        item.mode == DanmakuMode.bottom ? bottomPool : topPool;

    final widths = <int, double>{};
    double widthOf(int index, DanmakuItem item) =>
        widths.putIfAbsent(index, () => math.max(1.0, textWidthOf(item)));

    // Keep existing assignments first (stability), in time order.
    final placed = <int>{};
    for (final (index, item) in active) {
      final lane = _laneByIndex[index];
      if (lane == null || lane >= laneCount) continue;
      if (placed.length >= s.maxOnScreen) break;
      poolFor(item)
          .putIfAbsent(lane, () => [])
          .add((item, widthOf(index, item)));
      placed.add(index);
    }

    bool laneAccepts(
      Map<int, List<(DanmakuItem, double)>> pool,
      int lane,
      DanmakuItem item,
      double width,
    ) {
      final occupants = pool[lane];
      if (occupants == null || occupants.isEmpty) return true;
      if (item.mode.isFixed) {
        // Fixed items never share a lane with anything still showing.
        return false;
      }
      for (final (other, otherWidth) in occupants) {
        if (other.mode.isFixed) return false;
        if (other.mode != item.mode) return false;
        final otherX = xOf(other, otherWidth);
        // No overlap right now (matters when layout starts mid-flight,
        // e.g. seeking into a dense moment: same-time items share x).
        final myX = xOf(item, width);
        if (myX < otherX + otherWidth + laneGap &&
            otherX < myX + width + laneGap) {
          return false;
        }
        if (item.mode == DanmakuMode.scroll) {
          // Previous tail must have fully entered with a gap.
          if (otherX + otherWidth > viewportWidth - laneGap) return false;
          // Faster newcomer must not catch the previous before it exits.
          final mySpeed = (viewportWidth + width) / scroll.inMilliseconds;
          final otherSpeed =
              (viewportWidth + otherWidth) / scroll.inMilliseconds;
          if (mySpeed > otherSpeed) {
            final gap = viewportWidth - (otherX + otherWidth);
            final catchUpMs = gap / (mySpeed - otherSpeed);
            final otherExitMs = (otherX + otherWidth) / otherSpeed;
            if (catchUpMs < otherExitMs) return false;
          }
        } else {
          if (otherX < laneGap) return false;
          final mySpeed = (viewportWidth + width) / scroll.inMilliseconds;
          final otherSpeed =
              (viewportWidth + otherWidth) / scroll.inMilliseconds;
          if (mySpeed > otherSpeed) {
            final gap = otherX;
            final catchUpMs = gap / (mySpeed - otherSpeed);
            final otherExitMs = (viewportWidth - otherX) / otherSpeed;
            if (catchUpMs < otherExitMs) return false;
          }
        }
      }
      return true;
    }

    // Assign newcomers in time order; drop (until expiry) when every
    // lane is busy or the cap is hit — density control, not queueing.
    for (final (index, item) in active) {
      if (placed.contains(index) || _dropped.contains(index)) continue;
      if (placed.length >= s.maxOnScreen) {
        _dropped.add(index);
        continue;
      }
      final width = widthOf(index, item);
      final pool = poolFor(item);
      var assigned = -1;
      for (var lane = 0; lane < laneCount; lane++) {
        if (laneAccepts(pool, lane, item, width)) {
          assigned = lane;
          break;
        }
      }
      if (assigned < 0) {
        _dropped.add(index);
        continue;
      }
      _laneByIndex[index] = assigned;
      pool.putIfAbsent(assigned, () => []).add((item, width));
      placed.add(index);
    }

    final placements = <DanmakuPlacement>[];
    for (final (index, item) in active) {
      if (!placed.contains(index)) continue;
      final lane = _laneByIndex[index]!;
      final width = widthOf(index, item);
      final y = item.mode == DanmakuMode.bottom
          ? viewportHeight - (lane + 1) * laneHeight
          : s.topMargin + lane * laneHeight;
      placements.add(
        DanmakuPlacement(
          index: index,
          item: item,
          lane: lane,
          x: xOf(item, width),
          y: y,
          textWidth: width,
          progress: progressOf(item).clamp(0.0, 1.0).toDouble(),
          fancy: isFancyIndex(index),
        ),
      );
    }
    return placements;
  }
}

/// Series title used to truly merge episode candidates into one card.
/// Strips platform markers ("from iqiyi") and episode / variety suffixes
/// while keeping year and category, e.g.
/// "心诉(2026)国产剧 from iqiyi 第10集" -> "心诉(2026)国产剧".
String danmakuDisplayTitleOf(DanmakuCandidate c) {
  final series = DanmakuCandidate.cleanCandidateTitle(c.title)
      .replaceAll(RegExp(r'[\[\]\u3010\u3011]'), '');
  final base = series.split('(').first.trim();
  var ep = c.episodeName.trim();
  ep = ep.replaceFirst(RegExp(r'^\u3010[^\u3011]*\u3011'), '').trim();
  if (series.isNotEmpty) {
    ep = ep.replaceFirst('\u300a$base\u300b', '').trim();
    if (ep.startsWith(base)) ep = ep.substring(base.length).trim();
  }
  if (ep.isEmpty || ep == series) return series;
  return series.isEmpty ? ep : '$series $ep';
}

String danmakuSeriesTitle(String raw) {
  var t = raw.trim();
  final fromIdx = t.toLowerCase().indexOf('from');
  if (fromIdx > 0) {
    t = t.substring(0, fromIdx).trim();
  }
  for (final suf in [
    '[\u7231\u5947\u827a]',
    '[\u54aa\u5495]',
    '[\u54d4\u7ad9]',
    '[360]',
    '-\u7231\u5947\u827a\u89c6\u9891',
    '-\u54aa\u5495\u89c6\u9891',
  ]) {
    if (t.endsWith(suf)) {
      t = t.substring(0, t.length - suf.length).trim();
    }
  }
  t = t
      .replaceAll(
        RegExp(
          r'(\s*[\[\u3010(\uff08][^\]\u3011)\uff09]*[\]\u3011)\uff09]\s*)+$',
        ),
        '',
      )
      .trim();
  final datePart = RegExp(r'[0-9]{4}-[0-9]{2}-[0-9]{2}').firstMatch(t);
  if (datePart != null && datePart.start > 0) {
    t = t.substring(0, datePart.start).trim();
  }
  final dateEp = RegExp(r'[0-9]{6,8}\u671f').firstMatch(t);
  if (dateEp != null && dateEp.start > 0) {
    t = t.substring(0, dateEp.start).trim();
  }
  t = t.replaceFirst(RegExp(r'^\s*[\[【][^\]】]{1,24}[\]】]\s*'), '');
  t = t.replaceAll(
    RegExp(r'\s*from\s*[A-Za-z0-9]+\s*$', caseSensitive: false),
    '',
  );
  final ep = RegExp(r'第\s*[0-9０-９一二三四五六七八九十百]+\s*[集话期]').firstMatch(t);
  if (ep != null && ep.start > 0) t = t.substring(0, ep.start);
  t = t.replaceAll('《', '').replaceAll('》', '').trim();
  t = t.replaceAll(RegExp(r'[\s·・:：\-—_]+$'), '').trim();
  t = t.replaceAll(RegExp(r'\(\d{4}\)'), '');
  t = t.replaceAll(RegExp(r'\u3010[^\u3011]*\u3011'), '');
  t = t.replaceAll(RegExp(r'\s+\d{1,4}\s*[:\uff1a].*$'), '');
  t = t.replaceAll(RegExp(r'\s*[-\u2013\u2014]\s*$'), '').trim();
  t = t.replaceAll(RegExp(r'(国产剧|电视剧|动漫|综艺|电影)\s*$'), '').trim();
  return t.isEmpty ? raw.trim() : t;
}

int? danmakuEpisodeNumberOf(DanmakuCandidate c) {
  final colon = RegExp(r'^0*(\d{1,4})\s*[:\uff1a]')
      .firstMatch(c.episodeName.trim());
  if (colon != null) return int.parse(colon.group(1)!);
  if (c.episodeNumber != null && c.episodeNumber! > 0) return c.episodeNumber;
  if (c.episodeNumber != null) return c.episodeNumber;
  for (final text in [c.episodeName, c.title]) {
    final m =
        RegExp(r'第\s*(\d+)\s*[集期话回]').firstMatch(text) ??
        RegExp(r'(?:EP|E)\s*(\d+)', caseSensitive: false).firstMatch(text);
    if (m != null) return int.tryParse(m.group(1)!);
  }
  return null;
}

String danmakuEpisodeLabelOf(DanmakuCandidate c) {
  final n = danmakuEpisodeNumberOf(c);
  if (n != null) return '$n';
  final text = '${c.title} ${c.episodeName}';
  final date = RegExp(r'(\d{4})[-./年]?(\d{2})[-./月]?(\d{2})').firstMatch(text);
  if (date != null) {
    final rest = text.substring(date.end);
    final part = RegExp(r'^\s*期?\s*([上中下])').firstMatch(rest)?.group(1) ?? '';
    return '${date.group(1)}-${date.group(2)}-${date.group(3)}$part';
  }
  final name = DanmakuCandidate.cleanCandidateTitle(c.episodeName);
  if (name.isNotEmpty &&
      name.length <= 12 &&
      name != danmakuSeriesTitle(c.title)) {
    return name;
  }
  return '正片';
}

Map<String, List<DanmakuCandidate>> groupDanmakuCandidates(
  List<DanmakuCandidate> candidates,
) {
  final groups = <String, List<DanmakuCandidate>>{};
  final displayKeys = <String, String>{};
  final seen = <String, int>{};
  for (final c in danmakuSortBySourcePriority(candidates)) {
    var series = danmakuSeriesTitle(c.title);
    if (series.isEmpty) series = danmakuSeriesTitle(c.episodeName);
    final platform = DanmakuCandidate.candidatePlatformOf(c);
    var platKey = platform;
    final ep = danmakuEpisodeNumberOf(c);
    if (platform == '其他' && ep != null && ep > 0) {
      final occKey = '${series.replaceAll(' ', '')}|$ep';
      final occ = seen[occKey] ?? 0;
      seen[occKey] = occ + 1;
      if (occ > 0) platKey = '其他${occ + 1}';
    }
    final key = '$platKey|${series.replaceAll(' ', '')}';
    var display = displayKeys[key];
    if (display == null) {
      display = series;
      if (groups.containsKey(display)) display = '$series ($platKey)';
      displayKeys[key] = display;
      groups[display] = [];
    }
    final list = groups[display]!;
    final label = danmakuEpisodeLabelOf(c);
    if (!list.any((e) => danmakuEpisodeLabelOf(e) == label)) list.add(c);
  }
  for (final list in groups.values) {
    list.sort((a, b) {
      final ea = danmakuEpisodeNumberOf(a) ?? 1 << 30;
      final eb = danmakuEpisodeNumberOf(b) ?? 1 << 30;
      if (ea != eb) return ea.compareTo(eb);

      final pa = _danmakuPartOrder(danmakuEpisodeLabelOf(a));
      final pb = _danmakuPartOrder(danmakuEpisodeLabelOf(b));
      if (pa != pb) return pa.compareTo(pb);
      return danmakuEpisodeLabelOf(a).compareTo(danmakuEpisodeLabelOf(b));
    });
  }
  return groups;
}

int danmakuGridCrossAxisCount(double width, double height) {
  if (height >= width) return width < 600 ? 5 : 8;
  return 10;
}

int _danmakuPartOrder(String label) => label.endsWith('上')
    ? 0
    : label.endsWith('中')
    ? 1
    : label.endsWith('下')
    ? 2
    : 0;

/// v1.4.34 多源顺序：猫源自带第一，自己部署其后，同级保持原序。
/// 选剧标签与自动匹配共用此序。
int danmakuSourceRankOf(DanmakuCandidate c) => switch (c.kind) {
  DanmakuSourceKind.bundleDanmuApi => 0,
  DanmakuSourceKind.customApi => 1,
  _ => 2,
};

String danmakuSourceLabelOf(DanmakuCandidate c) => switch (c.kind) {
  DanmakuSourceKind.bundleDanmuApi => '猫源自带',
  DanmakuSourceKind.customApi => '自己部署',
  _ => '\u5f39\u5e55\u63a5\u53e3',
};

List<DanmakuCandidate> danmakuSortBySourcePriority(
  List<DanmakuCandidate> list,
) {
  final indexed = <(int, DanmakuCandidate)>[
    for (var i = 0; i < list.length; i++) (i, list[i]),
  ];
  indexed.sort((a, b) {
    final r = danmakuSourceRankOf(a.$2).compareTo(danmakuSourceRankOf(b.$2));
    return r != 0 ? r : a.$1.compareTo(b.$1);
  });
  return [for (final e in indexed) e.$2];
}

/// 分集列表行：集号升序、同集去重（保留优先源首条），无集号排最后。
List<DanmakuCandidate> danmakuEpisodeRowsOf(List<DanmakuCandidate> list) {
  final seen = <int>{};
  final rows = <DanmakuCandidate>[];
  for (final c in danmakuSortBySourcePriority(list)) {
    final n = c.episodeNumber ?? 0;
    if (n > 0 && !seen.add(n)) continue;
    rows.add(c);
  }
  rows.sort((a, b) {
    final x = a.episodeNumber ?? 0, y = b.episodeNumber ?? 0;
    if (x == 0) return y == 0 ? 0 : 1;
    if (y == 0) return -1;
    return x.compareTo(y);
  });
  return rows;
}

String danmakuEpisodeNumberLabelOf(DanmakuCandidate c) {
  final n = c.episodeNumber ?? 0;
  return n > 0 ? n.toString().padLeft(2, '0') : '--';
}

/// 集名：剥 [平台]、《剧名》/剧名、第N集前缀；剥空回落 第N集。
String danmakuEpisodeNameOf(DanmakuCandidate c) {
  var name = c.episodeName.trim();
  name = name.replaceFirst(RegExp(r'^\[[^\]]*\]\s*'), '');
  final series = danmakuSeriesTitle(c.title)
      .replaceAll(RegExp(r'\(\d{4}\)'), '')
      .replaceAll(RegExp(r'【[^】]*】'), '')
      .replaceAll(RegExp(r'(国产剧|电视剧|电影|动漫|综艺)$'), '')
      .trim();
  if (series.isNotEmpty) {
    name = name.replaceAll('《$series》', '').replaceAll(series, '');
  }
  name = name.replaceFirst(RegExp(r'^0*\d{1,4}\s*[:：]\s*'), '');
  name = name.replaceFirst(RegExp(r'^第\s*0*\d+\s*[集话期]\s*[:：、\-—]?\s*'), '');
  name = name.trim().replaceAll(RegExp(r'^[：:、\-—\s]+'), '').trim();
  if (name.isEmpty) return '第${c.episodeNumber ?? 0}集';
  return name;
}
