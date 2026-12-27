/// Danmaku rendering overlay: paints scrolling / top / bottom bullet
/// comments synchronized to the playback position.
///
/// Wiring (player page): place it in the video `Stack` above the
/// `Video` surface and below the gesture/OSD layers:
///
/// ```dart
/// Positioned.fill(
///   child: DanmakuOverlay(
///     items: _danmakuItems,
///     settings: storage.danmakuSettings,
///     positionStream: player.stream.position,
///     playing: _isPlaying,
///     playbackRate: _speed,
///   ),
/// )
/// ```
///
/// Position may come from [position] (rebuilt by the parent),
/// [positionListenable], or [positionStream] — use whichever the
/// player already publishes; a stream is preferred because the OSD
/// timeline notifier typically stops updating when controls hide.
/// Between position ticks the overlay interpolates with a ticker
/// while [playing], so motion stays smooth at any tick rate, and
/// re-anchors on seeks (drift > 350ms).
///
/// Rendering is a single [CustomPaint] with cached [TextPainter]s and
/// a hard on-screen cap from [DanmakuSettings.maxOnScreen]; lane
/// assignment lives in [DanmakuLaneAllocator] (pure, unit-tested).
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';

import '../../core/player/danmaku.dart';

class DanmakuOverlay extends StatefulWidget {
  const DanmakuOverlay({
    super.key,
    required this.items,
    this.settings = DanmakuSettings.defaults,
    this.position = Duration.zero,
    this.positionListenable,
    this.positionStream,
    this.playing = true,
    this.playbackRate = 1.0,
    this.padding = const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
  });

  final List<DanmakuItem> items;
  final DanmakuSettings settings;

  /// Current playback position when the parent rebuilds on ticks.
  /// Ignored while [positionListenable]/[positionStream] is provided
  /// (they take precedence, in that order).
  final Duration position;
  final ValueListenable<Duration>? positionListenable;
  final Stream<Duration>? positionStream;

  /// Whether playback is advancing (drives interpolation).
  final bool playing;

  /// Playback speed multiplier for interpolation.
  final double playbackRate;

  /// Inset of the danmaku area inside the overlay box.
  final EdgeInsets padding;

  @override
  State<DanmakuOverlay> createState() => _DanmakuOverlayState();
}

class _DanmakuOverlayState extends State<DanmakuOverlay>
    with SingleTickerProviderStateMixin {
  late DanmakuLaneAllocator _allocator;
  late final Ticker _ticker;
  StreamSubscription<Duration>? _positionSub;

  /// Anchor for interpolation: playback position at [_anchorElapsed].
  Duration _anchorPosition = Duration.zero;
  Duration _anchorElapsed = Duration.zero;
  Duration _elapsed = Duration.zero;
  bool _hasAnchor = false;

  /// Interpolation state captured at anchor time, so a playing/rate
  /// change in [didUpdateWidget] freezes at the *current* interpolated
  /// position instead of snapping back to the last reported tick.
  bool _interpolating = false;
  double _activeRate = 1.0;

  @override
  void initState() {
    super.initState();
    _allocator = _buildAllocator();
    _ticker = createTicker(_onTick);
    _anchorTo(_initialPosition());
    _bindPositionSources();
    _syncTicker();
  }

  DanmakuLaneAllocator _buildAllocator() {
    return DanmakuLaneAllocator(items: widget.items, settings: widget.settings);
  }

  Duration _initialPosition() {
    return widget.positionListenable?.value ?? widget.position;
  }

  void _bindPositionSources() {
    widget.positionListenable?.addListener(_onListenablePosition);
    _positionSub = widget.positionStream?.listen(_onReportedPosition);
  }

  void _unbindPositionSources() {
    widget.positionListenable?.removeListener(_onListenablePosition);
    _positionSub?.cancel();
    _positionSub = null;
  }

  void _onListenablePosition() {
    final value = widget.positionListenable?.value;
    if (value != null) _onReportedPosition(value);
  }

  /// Interpolated position right now.
  Duration get _effectivePosition {
    if (!_hasAnchor) return widget.position;
    if (!_interpolating) return _anchorPosition;
    final advanced = _elapsed - _anchorElapsed;
    if (advanced.isNegative) return _anchorPosition;
    return _anchorPosition +
        Duration(microseconds: (advanced.inMicroseconds * _activeRate).round());
  }

  double get _widgetRate =>
      widget.playbackRate.isFinite && widget.playbackRate > 0
      ? widget.playbackRate
      : 1.0;

  void _anchorTo(Duration position) {
    _anchorPosition = position;
    _anchorElapsed = _elapsed;
    _hasAnchor = true;
  }

  void _onReportedPosition(Duration reported) {
    if (!mounted) return;
    final drift = (reported - _effectivePosition).abs();
    // Small drift: keep interpolating (smooth). Big drift: seek /
    // episode change / stall recovery — re-anchor immediately.
    if (!_hasAnchor ||
        !_interpolating ||
        drift > const Duration(milliseconds: 350)) {
      _anchorTo(reported);
      setState(() {});
    }
  }

  void _onTick(Duration elapsed) {
    _elapsed = elapsed;
    if (mounted && _interpolating && widget.settings.enabled) {
      setState(() {});
    }
  }

  void _syncTicker() {
    final shouldRun =
        widget.playing && widget.settings.enabled && widget.items.isNotEmpty;
    if (shouldRun && !_ticker.isActive) {
      // Ticker elapsed restarts from zero; re-anchor to now.
      final frozen = _effectivePosition;
      _elapsed = Duration.zero;
      _interpolating = true;
      _activeRate = _widgetRate;
      _anchorTo(frozen);
      _ticker.start();
    } else if (!shouldRun && _ticker.isActive) {
      // Freeze at the interpolated position before stopping.
      _anchorTo(_effectivePosition);
      _interpolating = false;
      _ticker.stop();
    } else if (shouldRun) {
      _interpolating = true;
      _activeRate = _widgetRate;
    }
  }

  @override
  void didUpdateWidget(DanmakuOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!identical(oldWidget.items, widget.items) ||
        oldWidget.settings != widget.settings) {
      _allocator = _buildAllocator();
    }

    if (oldWidget.positionListenable != widget.positionListenable ||
        oldWidget.positionStream != widget.positionStream) {
      oldWidget.positionListenable?.removeListener(_onListenablePosition);
      _positionSub?.cancel();
      _positionSub = null;
      _bindPositionSources();
      _anchorTo(_initialPosition());
    } else if (widget.positionListenable == null &&
        widget.positionStream == null &&
        oldWidget.position != widget.position) {
      _onReportedPosition(widget.position);
    }

    if (oldWidget.playing != widget.playing ||
        oldWidget.playbackRate != widget.playbackRate) {
      // Freeze/advance the anchor so rate changes don't jump.
      _anchorTo(_effectivePosition);
    }
    _syncTicker();
  }

  @override
  void dispose() {
    _unbindPositionSources();
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings.normalized();
    if (!settings.enabled || widget.items.isEmpty) {
      return const SizedBox.shrink();
    }
    return IgnorePointer(
      child: RepaintBoundary(
        child: Padding(
          padding: widget.padding,
          child: LayoutBuilder(
            builder: (context, constraints) {
              // Phone landscape is short: scale glyphs to the viewport so
              // the configured size never fills the screen.
              final factor = (constraints.maxHeight / 480).clamp(0.8, 1.1);
              final scaled = settings.copyWith(
                fontSize: settings.fontSize * factor,
              );
              if (_allocator.settings != scaled) {
                _allocator = DanmakuLaneAllocator(
                  items: widget.items,
                  settings: scaled,
                );
              }
              return CustomPaint(
                painter: _DanmakuPainter(
                  allocator: _allocator,
                  settings: scaled,
                  position: _effectivePosition,
                  textScaler: TextScaler.noScaling,
                ),
                size: Size.infinite,
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Paints allocator placements with cached text painters.
class _DanmakuPainter extends CustomPainter {
  _DanmakuPainter({
    required this.allocator,
    required this.settings,
    required this.position,
    required this.textScaler,
  });

  final DanmakuLaneAllocator allocator;
  final DanmakuSettings settings;
  final Duration position;
  final TextScaler textScaler;

  /// TextPainter cache shared across painter instances (painters are
  /// recreated per frame). Keyed by text+style signature; bounded.
  static final Map<String, TextPainter> _painterCache = {};
  static const int _maxCachedPainters = 256;

  /// Accent color for fancy decoration (hash hue, full saturation).
  Color _fancyAccent(DanmakuItem item) {
    final hue = (DanmakuSettings.itemHash(item) % 360).toDouble();
    return HSVColor.fromAHSV(1, hue, 0.8, 1).toColor();
  }

  List<Shadow> _shadowsFor(DanmakuItem item, bool fancy) {
    final opacity = settings.opacity;
    if (fancy && settings.fancyStyle == DanmakuFancyStyle.glow) {
      final accent = _fancyAccent(item);
      return [
        Shadow(color: accent.withValues(alpha: 0.9 * opacity), blurRadius: 6),
        Shadow(color: accent.withValues(alpha: 0.7 * opacity), blurRadius: 12),
        Shadow(
          color: Colors.black.withValues(alpha: 0.8 * opacity),
          blurRadius: 2,
          offset: const Offset(0.8, 0.8),
        ),
      ];
    }
    return switch (settings.strokeLevel) {
      DanmakuStrokeLevel.none => const [],
      DanmakuStrokeLevel.light => [
        Shadow(
          color: Colors.black.withValues(alpha: 0.85 * opacity),
          blurRadius: 2,
          offset: const Offset(0.8, 0.8),
        ),
      ],
      DanmakuStrokeLevel.strong => [
        Shadow(
          color: Colors.black.withValues(alpha: 0.95 * opacity),
          blurRadius: 1,
          offset: const Offset(1, 1),
        ),
        Shadow(
          color: Colors.black.withValues(alpha: 0.95 * opacity),
          blurRadius: 1,
          offset: const Offset(-1, -1),
        ),
        Shadow(
          color: Colors.black.withValues(alpha: 0.95 * opacity),
          blurRadius: 1,
          offset: const Offset(1, -1),
        ),
        Shadow(
          color: Colors.black.withValues(alpha: 0.95 * opacity),
          blurRadius: 1,
          offset: const Offset(-1, 1),
        ),
        Shadow(
          color: Colors.black.withValues(alpha: 0.6 * opacity),
          blurRadius: 4,
        ),
      ],
    };
  }

  TextStyle _styleFor(DanmakuItem item, {bool fancy = false}) {
    var color = Color(settings.colorArgbFor(item));
    if (fancy && settings.fancyStyle == DanmakuFancyStyle.rainbow) {
      color = _fancyAccent(item).withValues(alpha: settings.opacity);
    }
    return TextStyle(
      color: color,
      fontSize: settings.fontSize * item.fontScale,
      fontWeight: (settings.bold || fancy) ? FontWeight.w700 : FontWeight.w400,
      height: 1.2,
      shadows: _shadowsFor(item, fancy),
    );
  }

  TextPainter _painterFor(DanmakuItem item, {bool fancy = false}) {
    final style = _styleFor(item, fancy: fancy);
    final key =
        '${item.text}|${style.fontSize}|${style.color!.toARGB32()}|'
        '${style.fontWeight!.value}|${style.shadows?.length ?? 0}|'
        '${fancy ? settings.fancyStyle.name : '-'}|${textScaler.scale(1)}';
    final cached = _painterCache[key];
    if (cached != null) return cached;
    final painter = TextPainter(
      text: TextSpan(text: item.text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    if (_painterCache.length >= _maxCachedPainters) {
      // Evict oldest half; danmaku churn makes LRU bookkeeping moot.
      final keys = _painterCache.keys.take(_maxCachedPainters ~/ 2).toList();
      for (final k in keys) {
        _painterCache.remove(k)?.dispose();
      }
    }
    _painterCache[key] = painter;
    return painter;
  }

  /// Badge pill / outline frame behind fancy text.
  void _paintFancyBackdrop(
    Canvas canvas,
    DanmakuPlacement placement,
    TextPainter painter,
    double dy,
  ) {
    final style = settings.fancyStyle;
    if (style != DanmakuFancyStyle.badge && style != DanmakuFancyStyle.frame) {
      return;
    }
    final accent = _fancyAccent(placement.item);
    final rect = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        placement.x - 6,
        dy - 2,
        painter.width + 12,
        painter.height + 4,
      ),
      const Radius.circular(999),
    );
    if (style == DanmakuFancyStyle.badge) {
      canvas.drawRRect(
        rect,
        Paint()
          ..color = accent.withValues(alpha: 0.55 * settings.opacity)
          ..style = PaintingStyle.fill,
      );
      canvas.drawRRect(
        rect,
        Paint()
          ..color = accent.withValues(alpha: 0.9 * settings.opacity)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2,
      );
    } else {
      canvas.drawRRect(
        rect,
        Paint()
          ..color = accent.withValues(alpha: 0.95 * settings.opacity)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6,
      );
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final placements = allocator.layout(
      position: position,
      viewportWidth: size.width,
      viewportHeight: size.height,
      // Width must match the painted (possibly fancy/bold) glyphs;
      // fancy verdict is per timeline index, approximated here by the
      // same deterministic draw the allocator used.
      textWidthOf: (item) =>
          _painterFor(item, fancy: settings.fancyEnabled).width,
    );
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (final placement in placements) {
      final painter = _painterFor(placement.item, fancy: placement.fancy);
      // Vertically center the glyphs in the lane.
      final dy = placement.y + (settings.laneHeight - painter.height) / 2;
      if (placement.fancy) {
        _paintFancyBackdrop(canvas, placement, painter, dy);
      }
      painter.paint(canvas, Offset(placement.x, dy));
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DanmakuPainter oldDelegate) {
    return oldDelegate.position != position ||
        oldDelegate.settings != settings ||
        !identical(oldDelegate.allocator, allocator) ||
        oldDelegate.textScaler != textScaler;
  }
}
