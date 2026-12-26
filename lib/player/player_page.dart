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
  });
  final String title;
  final String url;
  final Map<String, String> headers;
  final int resumeMs;
}

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.request,
    this.onProgress,
  });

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

  Future<void> _open() async {
    await _player.open(
      Media(widget.request.url, httpHeaders: widget.request.headers),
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
        title: Text(widget.request.title,
            maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: Center(
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Video(controller: _controller),
        ),
      ),
    );
  }
}

/// Extract a PlayRequest from a raw cat-source play payload.
/// Expected shape (tolerant): {parse:0, url:"...", header:{...}}.
/// parse!=0 means the URL still needs external parsing - not supported in
/// batch 1 and reported as such instead of faking playback.
PlayRequest? playRequestFromPayload(
    String title, Map<String, dynamic> payload, {int resumeMs = 0}) {
  final url = '${payload['url'] ?? ''}';
  if (url.isEmpty) return null;
  final rawHeaders = payload['header'] ?? payload['headers'];
  final headers = <String, String>{};
  if (rawHeaders is Map) {
    rawHeaders.forEach((k, v) => headers['$k'] = '$v');
  }
  return PlayRequest(
      title: title, url: url, headers: headers, resumeMs: resumeMs);
}
