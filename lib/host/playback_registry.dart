/// Process-wide playback snapshot shared between the player page and
/// the bundle action handler.
///
/// * `getPlayInfo` answers from [current] (the pre-graft handler
///   returned `{}` forever, so bundles could never see playback).
/// * `extData` snapshots: when a bundle opens a detail/player with an
///   `extData` payload, it is remembered per vodKey and echoed back
///   in queryHistory / getPlayInfo, so the bundle can correlate its
///   own state with shell navigation it did not initiate.
/// * `danmuPush` stores the pushed danmu URL; the player has no
///   danmu overlay yet, so the URL is kept for the current/next
///   playback instead of being dropped silently (documented gap).
library;

class PlaybackSnapshot {
  const PlaybackSnapshot({
    this.url = '',
    this.title = '',
    this.flag = '',
    this.episodeName = '',
    this.cover = '',
    this.siteKey = '',
    this.vodId = '',
    this.speed = 1.0,
    this.positionMs = 0,
    this.durationMs = 0,
    this.extData,
  });

  final String url;
  final String title;
  final String flag;
  final String episodeName;
  final String cover;
  final String siteKey;
  final String vodId;
  final double speed;
  final int positionMs;
  final int durationMs;
  final Object? extData;

  PlaybackSnapshot copyWith({
    String? url,
    String? title,
    String? flag,
    String? episodeName,
    String? cover,
    String? siteKey,
    String? vodId,
    double? speed,
    int? positionMs,
    int? durationMs,
    Object? extData,
  }) {
    return PlaybackSnapshot(
      url: url ?? this.url,
      title: title ?? this.title,
      flag: flag ?? this.flag,
      episodeName: episodeName ?? this.episodeName,
      cover: cover ?? this.cover,
      siteKey: siteKey ?? this.siteKey,
      vodId: vodId ?? this.vodId,
      speed: speed ?? this.speed,
      positionMs: positionMs ?? this.positionMs,
      durationMs: durationMs ?? this.durationMs,
      extData: extData ?? this.extData,
    );
  }

  /// Classic getPlayInfo shape; duration/position/progress_seconds
  /// are seconds (progress_seconds mirrors queryHistory semantics).
  Map<String, dynamic> toPlayInfoJson() => {
    'url': url,
    'speed': speed,
    'title': title,
    'flag': flag,
    'episodeName': episodeName,
    'cover': cover,
    'duration': durationMs / 1000,
    'position': positionMs / 1000,
    'progress_seconds': positionMs / 1000,
    if (extData != null) 'extData': extData,
  };
}

class PlaybackRegistry {
  PlaybackRegistry._();
  static final PlaybackRegistry instance = PlaybackRegistry._();

  PlaybackSnapshot? _current;
  final Map<String, Object?> _extDataByVodKey = {};
  String _pendingDanmuUrl = '';

  PlaybackSnapshot? get current => _current;
  String get pendingDanmuUrl => _pendingDanmuUrl;

  void update(PlaybackSnapshot snapshot) {
    final ext =
        snapshot.extData ??
        _extDataByVodKey['${snapshot.siteKey}::${snapshot.vodId}'];
    _current = ext == snapshot.extData
        ? snapshot
        : snapshot.copyWith(extData: ext);
  }

  void updateProgress({
    required int positionMs,
    required int durationMs,
    double? speed,
  }) {
    final cur = _current;
    if (cur == null) return;
    _current = cur.copyWith(
      positionMs: positionMs,
      durationMs: durationMs,
      speed: speed,
    );
  }

  void clear() {
    _current = null;
  }

  void rememberExtData(String siteKey, String vodId, Object? extData) {
    if (extData == null) return;
    _extDataByVodKey['$siteKey::$vodId'] = extData;
    // Bound the snapshot cache; bundles can re-send extData anytime.
    if (_extDataByVodKey.length > 200) {
      _extDataByVodKey.remove(_extDataByVodKey.keys.first);
    }
  }

  Object? extDataFor(String siteKey, String vodId) =>
      _extDataByVodKey['$siteKey::$vodId'];

  void pushDanmu(String url) {
    _pendingDanmuUrl = url.trim();
  }

  /// Test hook.
  void resetForTesting() {
    _current = null;
    _extDataByVodKey.clear();
    _pendingDanmuUrl = '';
  }
}
