/// Player page (media_kit / libmpv) with custom immersive controls.
///
/// Header pass-through: play payload headers (User-Agent/Referer/Cookie)
/// are forwarded via Media(httpHeaders:) for the pan local-proxy
/// address and every quality rendition. TV hwdec is configurable in
/// settings (auto-safe / mediacodec / no) because some Amlogic boxes
/// green-screen with auto-safe.
///
/// Controls: tap toggles the overlay, double-tap left/right seeks
/// ∓10s, horizontal drag scrubs with a time preview, vertical drag
/// on the left half adjusts an in-app brightness overlay (dimming;
/// cannot exceed system brightness without a platform plugin) and
/// on the right half the player volume. Speed, quality and episode
/// switching live in the bottom bar; a lock button freezes gestures.
/// Landscape hides the system bars (immersive); the fullscreen
/// button forces landscape and back.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

class PlayRequest {
  const PlayRequest({
    required this.title,
    required this.url,
    this.headers = const {},
    this.resumeMs = 0,
    this.qualities = const [],
    this.episodes = const [],
    this.episodeIndex = 0,
    this.onSelectEpisode,
  });
  final String title;
  final String url;
  final Map<String, String> headers;
  final int resumeMs;

  /// Alternate quality renditions from the bundle play payload
  /// (url is a [name, address, name, address...] array); the pan
  /// original/transcode entries are local proxy addresses and must
  /// keep the same headers.
  final List<({String name, String url})> qualities;

  /// Episode names of the current line, for the in-player picker.
  final List<String> episodes;
  final int episodeIndex;

  /// Resolve another episode to a fresh request (detail page owns
  /// the bundle play call). Null hides the episode picker.
  final Future<PlayRequest?> Function(int index)? onSelectEpisode;
}

String fmtDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// Seek target for a horizontal scrub of [dxFraction] of the width:
/// a full-width swipe moves at most 10 minutes, clamped to the media.
Duration scrubTarget(Duration from, double dxFraction, Duration total) {
  final deltaMs = (dxFraction * 600000).round();
  var ms = from.inMilliseconds + deltaMs;
  if (ms < 0) ms = 0;
  if (total.inMilliseconds > 0 && ms > total.inMilliseconds) {
    ms = total.inMilliseconds;
  }
  return Duration(milliseconds: ms);
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key, required this.request, this.onProgress});

  final PlayRequest request;

  /// Called with (positionMs, durationMs) for resume bookkeeping.
  final void Function(int positionMs, int durationMs)? onProgress;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  late final Player _player = Player();
  late final VideoController _controller = VideoController(_player);
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<bool>? _playingSub;
  Timer? _hideTimer;

  late PlayRequest _request = widget.request;
  String? _qualityUrl;
  bool _resumed = false;
  bool _showControls = true;
  bool _locked = false;
  bool _playing = false;
  bool _buffering = true;
  double _rate = 1.0;
  double _volume = 100; // media_kit volume 0..100
  double _dim = 0; // brightness overlay 0..0.85
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration? _scrubPreview;
  String? _gestureHint;
  Timer? _hintTimer;
  bool _forcedLandscape = false;

  @override
  void initState() {
    super.initState();
    _open();
    _posSub = _player.stream.position.listen((pos) {
      final dur = _player.state.duration;
      if (!_resumed && _request.resumeMs > 0 && dur.inMilliseconds > 0) {
        _resumed = true;
        // Only resume mid-episode, not at the very end.
        if (_request.resumeMs < dur.inMilliseconds - 15000) {
          _player.seek(Duration(milliseconds: _request.resumeMs));
        }
      }
      if (mounted) {
        setState(() {
          _position = pos;
          _duration = dur;
        });
      }
      widget.onProgress?.call(pos.inMilliseconds, dur.inMilliseconds);
    });
    _playingSub = _player.stream.playing.listen((v) {
      if (mounted) setState(() => _playing = v);
    });
    _player.stream.buffering.listen((v) {
      if (mounted) setState(() => _buffering = v);
    });
    _armHideTimer();
  }

  Future<void> _open([String? url]) async {
    _qualityUrl = url ?? _request.url;
    await _player.open(Media(_qualityUrl!, httpHeaders: _request.headers));
    if (_rate != 1.0) await _player.setRate(_rate);
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _hintTimer?.cancel();
    _posSub?.cancel();
    _playingSub?.cancel();
    _player.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    super.dispose();
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _playing) setState(() => _showControls = false);
    });
  }

  void _pokeControls() {
    setState(() => _showControls = true);
    _armHideTimer();
  }

  void _hint(String text) {
    _hintTimer?.cancel();
    setState(() => _gestureHint = text);
    _hintTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _gestureHint = null);
    });
  }

  Future<void> _toggleFullscreen(bool landscape) async {
    _forcedLandscape = !landscape;
    if (_forcedLandscape) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      // Restore free rotation shortly after returning to portrait.
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      });
    }
    _pokeControls();
  }

  Future<void> _pickEpisode(int index) async {
    final resolve = _request.onSelectEpisode;
    if (resolve == null || index == _request.episodeIndex) return;
    setState(() => _buffering = true);
    final next = await resolve(index);
    if (!mounted) return;
    if (next == null) {
      setState(() => _buffering = false);
      _hint('该集解析失败');
      return;
    }
    setState(() => _request = next);
    _resumed = next.resumeMs <= 0;
    await _open();
    _pokeControls();
  }

  void _showSheet(String title, List<Widget> children) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF14161C),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
              const SizedBox(height: 14),
              ...children,
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    // Landscape = immersive automatically.
    if (landscape && !_forcedLandscape) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    final progress = _duration.inMilliseconds == 0
        ? 0.0
        : (_scrubPreview ?? _position).inMilliseconds /
              _duration.inMilliseconds;

    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _locked
            ? _pokeControls
            : () {
                setState(() => _showControls = !_showControls);
                if (_showControls) _armHideTimer();
              },
        onDoubleTapDown: _locked
            ? null
            : (d) {
                final w = MediaQuery.sizeOf(context).width;
                final back = d.globalPosition.dx < w / 2;
                final target = _position + Duration(seconds: back ? -10 : 10);
                _player.seek(target < Duration.zero ? Duration.zero : target);
                _hint(back ? '后退 10 秒' : '快进 10 秒');
              },
        onHorizontalDragUpdate: _locked
            ? null
            : (d) {
                final w = MediaQuery.sizeOf(context).width;
                setState(() {
                  _scrubPreview = scrubTarget(
                    _scrubPreview ?? _position,
                    d.delta.dx / w,
                    _duration,
                  );
                });
              },
        onHorizontalDragEnd: _locked
            ? null
            : (_) {
                if (_scrubPreview != null) _player.seek(_scrubPreview!);
                setState(() => _scrubPreview = null);
                _pokeControls();
              },
        onVerticalDragUpdate: _locked
            ? null
            : (d) {
                final w = MediaQuery.sizeOf(context).width;
                final left = d.globalPosition.dx < w / 2;
                if (left) {
                  setState(() {
                    _dim = (_dim + d.delta.dy / 300).clamp(0, 0.85);
                  });
                  _hint('亮度 ${((1 - _dim) * 100).round()}%');
                } else {
                  setState(() {
                    _volume = (_volume - d.delta.dy / 2).clamp(0, 100);
                  });
                  _player.setVolume(_volume);
                  _hint('音量 ${_volume.round()}%');
                }
              },
        child: Stack(
          fit: StackFit.expand,
          children: [
            Center(
              child: Video(
                controller: _controller,
                controls: NoVideoControls,
                fit: BoxFit.contain,
              ),
            ),
            if (_dim > 0)
              IgnorePointer(
                child: Container(color: Colors.black.withValues(alpha: _dim)),
              ),
            if (_buffering)
              const Center(
                child: CircularProgressIndicator(color: Color(0xFFE50914)),
              ),
            if (_gestureHint != null || _scrubPreview != null)
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    _scrubPreview != null
                        ? '${fmtDuration(_scrubPreview!)} / ${fmtDuration(_duration)}'
                        : _gestureHint!,
                    style: const TextStyle(color: Colors.white, fontSize: 16),
                  ),
                ),
              ),
            if (_showControls) ...[
              // Top bar
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: EdgeInsets.fromLTRB(
                    8,
                    MediaQuery.paddingOf(context).top + 4,
                    8,
                    20,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.black87, Colors.transparent],
                    ),
                  ),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back, color: Colors.white),
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                      Expanded(
                        child: Text(
                          _request.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: Icon(
                          _locked ? Icons.lock : Icons.lock_open_outlined,
                          color: Colors.white,
                        ),
                        tooltip: _locked ? '解锁' : '锁屏',
                        onPressed: () {
                          setState(() => _locked = !_locked);
                          _hint(_locked ? '已锁屏' : '已解锁');
                          _pokeControls();
                        },
                      ),
                    ],
                  ),
                ),
              ),
              if (!_locked) ...[
                // Center play/pause
                Center(
                  child: IconButton(
                    iconSize: 64,
                    icon: Icon(
                      _playing
                          ? Icons.pause_circle_filled
                          : Icons.play_circle_filled,
                      color: Colors.white.withValues(alpha: 0.92),
                    ),
                    onPressed: () {
                      _playing ? _player.pause() : _player.play();
                      _pokeControls();
                    },
                  ),
                ),
                // Bottom bar
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: EdgeInsets.fromLTRB(
                      16,
                      24,
                      8,
                      MediaQuery.paddingOf(context).bottom + 8,
                    ),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [Colors.black87, Colors.transparent],
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Text(
                              fmtDuration(_scrubPreview ?? _position),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                              ),
                            ),
                            Expanded(
                              child: SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  activeTrackColor: const Color(0xFFE50914),
                                  thumbColor: const Color(0xFFE50914),
                                  inactiveTrackColor: Colors.white24,
                                  trackHeight: 3,
                                ),
                                child: Slider(
                                  value: progress.clamp(0, 1),
                                  onChanged: (v) => setState(() {
                                    _scrubPreview = Duration(
                                      milliseconds:
                                          (v * _duration.inMilliseconds)
                                              .round(),
                                    );
                                  }),
                                  onChangeEnd: (v) {
                                    _player.seek(
                                      Duration(
                                        milliseconds:
                                            (v * _duration.inMilliseconds)
                                                .round(),
                                      ),
                                    );
                                    setState(() => _scrubPreview = null);
                                    _pokeControls();
                                  },
                                ),
                              ),
                            ),
                            Text(
                              fmtDuration(_duration),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                        Row(
                          children: [
                            TextButton(
                              onPressed: () => _showSheet('倍速', [
                                Wrap(
                                  spacing: 8,
                                  children: [
                                    for (final r in [
                                      0.5,
                                      0.75,
                                      1.0,
                                      1.25,
                                      1.5,
                                      2.0,
                                      3.0,
                                    ])
                                      ChoiceChip(
                                        label: Text('${r}x'),
                                        selected: _rate == r,
                                        onSelected: (_) {
                                          setState(() => _rate = r);
                                          _player.setRate(r);
                                          Navigator.of(context).pop();
                                        },
                                      ),
                                  ],
                                ),
                              ]),
                              child: Text(
                                _rate == 1.0 ? '倍速' : '${_rate}x',
                                style: const TextStyle(color: Colors.white),
                              ),
                            ),
                            if (_request.qualities.length > 1)
                              TextButton(
                                onPressed: () => _showSheet('画质', [
                                  Wrap(
                                    spacing: 8,
                                    children: [
                                      for (final q in _request.qualities)
                                        ChoiceChip(
                                          label: Text(q.name),
                                          selected:
                                              (_qualityUrl ?? _request.url) ==
                                              q.url,
                                          onSelected: (_) {
                                            final pos = _position;
                                            _open(q.url).then((_) {
                                              _player.seek(pos);
                                            });
                                            Navigator.of(context).pop();
                                          },
                                        ),
                                    ],
                                  ),
                                ]),
                                child: const Text(
                                  '画质',
                                  style: TextStyle(color: Colors.white),
                                ),
                              ),
                            if (_request.episodes.length > 1 &&
                                _request.onSelectEpisode != null)
                              TextButton(
                                onPressed: () => _showSheet('选集', [
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxHeight: 320,
                                    ),
                                    child: GridView.builder(
                                      shrinkWrap: true,
                                      gridDelegate:
                                          const SliverGridDelegateWithMaxCrossAxisExtent(
                                            maxCrossAxisExtent: 110,
                                            mainAxisSpacing: 8,
                                            crossAxisSpacing: 8,
                                            childAspectRatio: 2.2,
                                          ),
                                      itemCount: _request.episodes.length,
                                      itemBuilder: (_, i) => ChoiceChip(
                                        label: Text(
                                          _request.episodes[i],
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        selected: i == _request.episodeIndex,
                                        onSelected: (_) {
                                          Navigator.of(context).pop();
                                          _pickEpisode(i);
                                        },
                                      ),
                                    ),
                                  ),
                                ]),
                                child: const Text(
                                  '选集',
                                  style: TextStyle(color: Colors.white),
                                ),
                              ),
                            const Spacer(),
                            IconButton(
                              icon: Icon(
                                landscape
                                    ? Icons.fullscreen_exit
                                    : Icons.fullscreen,
                                color: Colors.white,
                              ),
                              tooltip: landscape ? '退出全屏' : '全屏',
                              onPressed: () => _toggleFullscreen(landscape),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

/// Extract a PlayRequest from a raw cat-source play payload.
/// url may be a string or the alternating [quality, address...]
/// array; headers are forwarded for the local-proxy address.
PlayRequest? playRequestFromPayload(
  String title,
  Map<String, dynamic> payload, {
  int resumeMs = 0,
  List<String> episodes = const [],
  int episodeIndex = 0,
  Future<PlayRequest?> Function(int index)? onSelectEpisode,
}) {
  final qualities = <({String name, String url})>[];
  final rawUrl = payload['url'];
  if (rawUrl is List) {
    for (var i = 0; i + 1 < rawUrl.length; i += 2) {
      final addr = '${rawUrl[i + 1]}';
      if (addr.startsWith('http')) {
        qualities.add((name: '${rawUrl[i]}', url: addr));
      }
    }
    if (qualities.isEmpty && rawUrl.isNotEmpty) {
      final addr = '${rawUrl.last}';
      if (addr.startsWith('http')) {
        qualities.add((name: '播放', url: addr));
      }
    }
  } else if (rawUrl is String && rawUrl.isNotEmpty) {
    qualities.add((name: '播放', url: rawUrl));
  }
  if (qualities.isEmpty) return null;
  final rawHeaders = payload['header'] ?? payload['headers'];
  final headers = <String, String>{};
  if (rawHeaders is Map) {
    rawHeaders.forEach((k, v) => headers['$k'] = '$v');
  }
  return PlayRequest(
    title: title,
    url: qualities.first.url,
    headers: headers,
    resumeMs: resumeMs,
    qualities: qualities,
    episodes: episodes,
    episodeIndex: episodeIndex,
    onSelectEpisode: onSelectEpisode,
  );
}
