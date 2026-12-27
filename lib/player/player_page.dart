/// Player page (media_kit / libmpv).
///
/// Header pass-through: play payload headers (User-Agent/Referer/Cookie)
/// are forwarded via Media(httpHeaders:). Whether they apply to every
/// m3u8 segment/redirect on every platform is a stage-0 open item and
/// must be verified with a real playback chain per platform.
/// TV hwdec is configurable in settings (auto-safe / mediacodec / no)
/// because some Amlogic boxes green-screen with auto-safe.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

class PlayRequest {
  const PlayRequest({
    required this.title,
    required this.url,
    this.headers = const {},
    this.resumeMs = 0,
    this.qualities = const [],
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
  bool _resumed = false;

  @override
  void initState() {
    super.initState();
    _open();
    _posSub = _player.stream.position.listen((pos) {
      final dur = _player.state.duration;
      if (!_resumed && widget.request.resumeMs > 0 && dur.inMilliseconds > 0) {
        _resumed = true;
        _player.seek(Duration(milliseconds: widget.request.resumeMs));
      }
      widget.onProgress?.call(pos.inMilliseconds, dur.inMilliseconds);
    });
  }

  String? _qualityUrl;

  Future<void> _open([String? url]) async {
    _qualityUrl = url ?? widget.request.url;
    await _player.open(
      Media(_qualityUrl!, httpHeaders: widget.request.headers),
    );
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          widget.request.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: Video(controller: _controller),
              ),
            ),
          ),
          if (widget.request.qualities.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final q in widget.request.qualities)
                    ChoiceChip(
                      label: Text(q.name),
                      selected: (_qualityUrl ?? widget.request.url) == q.url,
                      onSelected: (_) => setState(() => _open(q.url)),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Extract a PlayRequest from a raw cat-source play payload.
/// Expected shape (tolerant): {parse:0, url:"...", header:{...}}.
/// parse!=0 means the URL still needs external parsing - not supported in
/// batch 1 and reported as such instead of faking playback.
PlayRequest? playRequestFromPayload(
  String title,
  Map<String, dynamic> payload, {
  int resumeMs = 0,
}) {
  final qualities = <({String name, String url})>[];
  final rawUrl = payload['url'];
  if (rawUrl is List) {
    // Alternating [qualityName, address, ...] array.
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
  final url = qualities.first.url;
  final rawHeaders = payload['header'] ?? payload['headers'];
  final headers = <String, String>{};
  if (rawHeaders is Map) {
    rawHeaders.forEach((k, v) => headers['$k'] = '$v');
  }
  return PlayRequest(
    title: title,
    url: url,
    headers: headers,
    resumeMs: resumeMs,
    qualities: qualities,
  );
}
