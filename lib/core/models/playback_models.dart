import 'vod_item.dart';

class SubtitleTrack {
  const SubtitleTrack({
    required this.title,
    required this.url,
    this.language = '',
    this.headers = const {},
  });

  final String title;
  final String url;
  final String language;
  final Map<String, String> headers;

  Map<String, dynamic> toJson() => {
    'title': title,
    'url': url,
    'language': language,
    if (headers.isNotEmpty) 'headers': headers,
  };

  factory SubtitleTrack.fromJson(Map<String, dynamic> json) {
    final headers = <String, String>{};
    if (json['headers'] is Map) {
      (json['headers'] as Map).forEach((key, value) {
        headers[key.toString()] = (value ?? '').toString();
      });
    }
    return SubtitleTrack(
      title: (json['title'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      language: (json['language'] ?? '').toString(),
      headers: headers,
    );
  }
}

class StreamVariant {
  const StreamVariant({
    required this.label,
    required this.url,
    this.headers = const {},
    this.useLocalProxy = false,
    this.mirrorUrls = const [],
    this.isVip,
    this.isTranscoded = false,
    this.isOriginalDownload = false,
  });

  final String label;
  final String url;
  final Map<String, String> headers;
  final bool useLocalProxy;
  final List<String> mirrorUrls;
  final bool? isVip;
  final bool isTranscoded;
  final bool isOriginalDownload;

  StreamVariant copyWith({
    String? label,
    String? url,
    Map<String, String>? headers,
    bool? useLocalProxy,
    List<String>? mirrorUrls,
    bool? isVip,
    bool? isTranscoded,
    bool? isOriginalDownload,
  }) {
    return StreamVariant(
      label: label ?? this.label,
      url: url ?? this.url,
      headers: headers ?? this.headers,
      useLocalProxy: useLocalProxy ?? this.useLocalProxy,
      mirrorUrls: mirrorUrls ?? this.mirrorUrls,
      isVip: isVip ?? this.isVip,
      isTranscoded: isTranscoded ?? this.isTranscoded,
      isOriginalDownload: isOriginalDownload ?? this.isOriginalDownload,
    );
  }

  Map<String, dynamic> toJson() => {
    'label': label,
    'url': url,
    'headers': headers,
    'useLocalProxy': useLocalProxy,
    if (mirrorUrls.isNotEmpty) 'mirrorUrls': mirrorUrls,
    if (isVip != null) 'isVip': isVip,
    if (isTranscoded) 'isTranscoded': true,
    if (isOriginalDownload) 'isOriginalDownload': true,
  };

  factory StreamVariant.fromJson(Map<String, dynamic> json) {
    final headers = <String, String>{};
    if (json['headers'] is Map) {
      (json['headers'] as Map).forEach((k, v) {
        headers[k.toString()] = (v ?? '').toString();
      });
    }
    final mirrors = json['mirrorUrls'] is List
        ? (json['mirrorUrls'] as List).map((e) => e.toString()).toList()
        : const <String>[];
    return StreamVariant(
      label: (json['label'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      headers: headers,
      useLocalProxy: json['useLocalProxy'] is bool
          ? json['useLocalProxy'] as bool
          : false,
      mirrorUrls: mirrors,
      isVip: json['isVip'] is bool ? json['isVip'] as bool : null,
      isTranscoded: json['isTranscoded'] is bool
          ? json['isTranscoded'] as bool
          : false,
      isOriginalDownload: json['isOriginalDownload'] is bool
          ? json['isOriginalDownload'] as bool
          : false,
    );
  }
}

class PlayableStream {
  const PlayableStream({
    required this.url,
    this.headers = const {},
    this.title = '',
    this.qualityLabel = '',
    this.subtitles = const [],
    this.variants = const [],
    this.useLocalProxy = false,
    this.mirrorUrls = const [],
    this.isVip,
    this.danmakuUrl = '',
    this.danmakuHeaders = const {},
  });

  final String url;
  final Map<String, String> headers;
  final String title;
  final String qualityLabel;
  final List<SubtitleTrack> subtitles;
  final List<StreamVariant> variants;
  final bool useLocalProxy;
  final List<String> mirrorUrls;
  final bool? isVip;
  final String danmakuUrl;
  final Map<String, String> danmakuHeaders;

  PlayableStream copyWith({
    String? url,
    Map<String, String>? headers,
    String? title,
    String? qualityLabel,
    List<SubtitleTrack>? subtitles,
    List<StreamVariant>? variants,
    bool? useLocalProxy,
    List<String>? mirrorUrls,
    bool? isVip,
    String? danmakuUrl,
    Map<String, String>? danmakuHeaders,
  }) {
    return PlayableStream(
      url: url ?? this.url,
      headers: headers ?? this.headers,
      title: title ?? this.title,
      qualityLabel: qualityLabel ?? this.qualityLabel,
      subtitles: subtitles ?? this.subtitles,
      variants: variants ?? this.variants,
      useLocalProxy: useLocalProxy ?? this.useLocalProxy,
      mirrorUrls: mirrorUrls ?? this.mirrorUrls,
      isVip: isVip ?? this.isVip,
      danmakuUrl: danmakuUrl ?? this.danmakuUrl,
      danmakuHeaders: danmakuHeaders ?? this.danmakuHeaders,
    );
  }

  Map<String, dynamic> toJson() => {
    'url': url,
    'headers': headers,
    'title': title,
    'qualityLabel': qualityLabel,
    'subtitles': subtitles.map((s) => s.toJson()).toList(),
    'variants': variants.map((v) => v.toJson()).toList(),
    'useLocalProxy': useLocalProxy,
    if (mirrorUrls.isNotEmpty) 'mirrorUrls': mirrorUrls,
    if (isVip != null) 'isVip': isVip,
    if (danmakuUrl.isNotEmpty) 'danmakuUrl': danmakuUrl,
    if (danmakuHeaders.isNotEmpty) 'danmakuHeaders': danmakuHeaders,
  };

  factory PlayableStream.fromJson(Map<String, dynamic> json) {
    final headers = <String, String>{};
    if (json['headers'] is Map) {
      (json['headers'] as Map).forEach((k, v) {
        headers[k.toString()] = (v ?? '').toString();
      });
    }
    final subtitles = <SubtitleTrack>[];
    if (json['subtitles'] is List) {
      for (final item in json['subtitles'] as List) {
        if (item is Map) {
          subtitles.add(
            SubtitleTrack.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final variants = <StreamVariant>[];
    if (json['variants'] is List) {
      for (final item in json['variants'] as List) {
        if (item is Map) {
          variants.add(StreamVariant.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final mirrors = json['mirrorUrls'] is List
        ? (json['mirrorUrls'] as List).map((e) => e.toString()).toList()
        : const <String>[];
    final danmakuHeaders = <String, String>{};
    if (json['danmakuHeaders'] is Map) {
      (json['danmakuHeaders'] as Map).forEach((k, v) {
        danmakuHeaders[k.toString()] = (v ?? '').toString();
      });
    }
    return PlayableStream(
      url: (json['url'] ?? '').toString(),
      headers: headers,
      title: (json['title'] ?? '').toString(),
      qualityLabel: (json['qualityLabel'] ?? '').toString(),
      subtitles: subtitles,
      variants: variants,
      useLocalProxy: json['useLocalProxy'] is bool
          ? json['useLocalProxy'] as bool
          : false,
      mirrorUrls: mirrors,
      isVip: json['isVip'] is bool ? json['isVip'] as bool : null,
      danmakuUrl: (json['danmakuUrl'] ?? '').toString(),
      danmakuHeaders: danmakuHeaders,
    );
  }
}

class WatchHistoryItem {
  const WatchHistoryItem({
    required this.vodKey,
    required this.siteKey,
    required this.siteName,
    required this.vodId,
    required this.title,
    this.posterUrl = '',
    this.episodeName = '',
    this.episodeIndex = 0,
    this.routeIndex = 0,
    this.positionMs = 0,
    this.durationMs = 0,
    required this.updatedAt,
  });

  final String vodKey;
  final String siteKey;
  final String siteName;
  final String vodId;
  final String title;
  final String posterUrl;
  final String episodeName;
  final int episodeIndex;
  final int routeIndex;
  final int positionMs;
  final int durationMs;
  final int updatedAt;

  double get progress {
    if (durationMs <= 0) return 0.0;
    return (positionMs / durationMs).clamp(0.0, 1.0);
  }

  WatchHistoryItem copyWith({
    String? vodKey,
    String? siteKey,
    String? siteName,
    String? vodId,
    String? title,
    String? posterUrl,
    String? episodeName,
    int? episodeIndex,
    int? routeIndex,
    int? positionMs,
    int? durationMs,
    int? updatedAt,
  }) {
    return WatchHistoryItem(
      vodKey: vodKey ?? this.vodKey,
      siteKey: siteKey ?? this.siteKey,
      siteName: siteName ?? this.siteName,
      vodId: vodId ?? this.vodId,
      title: title ?? this.title,
      posterUrl: posterUrl ?? this.posterUrl,
      episodeName: episodeName ?? this.episodeName,
      episodeIndex: episodeIndex ?? this.episodeIndex,
      routeIndex: routeIndex ?? this.routeIndex,
      positionMs: positionMs ?? this.positionMs,
      durationMs: durationMs ?? this.durationMs,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'vodKey': vodKey,
    'siteKey': siteKey,
    'siteName': siteName,
    'vodId': vodId,
    'title': title,
    'posterUrl': posterUrl,
    'episodeName': episodeName,
    'episodeIndex': episodeIndex,
    'routeIndex': routeIndex,
    'positionMs': positionMs,
    'durationMs': durationMs,
    'updatedAt': updatedAt,
  };

  // IDs are opaque, including URL-shaped Pan and CatVod identifiers.
  static final _inlineHeader = RegExp(
    r'[?&#]?@(?:Cookie|Referer|User-Agent|Headers|Authorization)=.*',
    caseSensitive: false,
    dotAll: true,
  );
  static final _credential = RegExp(
    r'^(?:cookie|authorization|auth|password|pass(?:wd)?|api[-_]?key|'
    r'(?:access[-_]?|refresh[-_]?|security[-_]?)?token|session(?:id)?|'
    r'sign(?:ature)?|x-(?:oss|amz)-(?:security-token|signature|credential))=',
    caseSensitive: false,
  );

  WatchHistoryItem? forLan(String subscription) {
    if (siteKey.isEmpty ||
        vodId.isEmpty ||
        vodKey != '$siteKey::$vodId' ||
        vodId == subscription) {
      return null;
    }
    if (posterUrl.isEmpty) return this;
    var clean = posterUrl.replaceFirst(_inlineHeader, '').trim();
    final uri = Uri.tryParse(clean);
    if (uri == null || clean == subscription) return copyWith(posterUrl: '');
    if (uri.userInfo.isNotEmpty) clean = uri.replace(userInfo: '').toString();
    if (uri.hasQuery) {
      // Keep the raw CDN parameter order, repeated keys and imageView2 paths.
      final parts = uri.query.split('&');
      final count = parts.length;
      parts.removeWhere(_credential.hasMatch);
      if (parts.length != count) {
        final start = clean.indexOf('?');
        final end = clean.indexOf('#', start);
        clean = clean.replaceRange(
          start,
          end < 0 ? clean.length : end,
          parts.isEmpty ? '' : '?${parts.join('&')}',
        );
      }
    }
    if (clean == posterUrl) return this;
    return copyWith(posterUrl: clean == subscription ? '' : clean);
  }

  factory WatchHistoryItem.fromLan(Map<String, dynamic> row) {
    if (row
        case {
          'vodKey': String key,
          'siteKey': String site,
          'siteName': String name,
          'vodId': String id,
          'title': String title,
          'posterUrl': String poster,
          'episodeName': String episode,
          'episodeIndex': int index && >= 0,
          'routeIndex': int route && >= 0,
          'positionMs': int position && >= 0,
          'durationMs': int duration && >= 0,
          'updatedAt': int updated && >= 0,
        }
        when site.isNotEmpty && id.isNotEmpty && key == '$site::$id') {
      return WatchHistoryItem(
        vodKey: key,
        siteKey: site,
        siteName: name,
        vodId: id,
        title: title,
        posterUrl: poster,
        episodeName: episode,
        episodeIndex: index,
        routeIndex: route,
        positionMs: position,
        durationMs: duration,
        updatedAt: updated,
      );
    }
    throw const FormatException();
  }

  factory WatchHistoryItem.fromJson(Map<String, dynamic> json) {
    final siteKey = (json['siteKey'] ?? '').toString();
    final vodId = (json['vodId'] ?? '').toString();
    final rawKey = (json['vodKey'] ?? '').toString();
    return WatchHistoryItem(
      vodKey: rawKey.isNotEmpty ? rawKey : '$siteKey::$vodId',
      siteKey: siteKey,
      siteName: (json['siteName'] ?? '').toString(),
      vodId: vodId,
      title: (json['title'] ?? '').toString(),
      posterUrl: (json['posterUrl'] ?? '').toString(),
      episodeName: (json['episodeName'] ?? '').toString(),
      episodeIndex: json['episodeIndex'] is num
          ? (json['episodeIndex'] as num).toInt()
          : 0,
      routeIndex: json['routeIndex'] is num
          ? (json['routeIndex'] as num).toInt()
          : 0,
      positionMs: json['positionMs'] is num
          ? (json['positionMs'] as num).toInt()
          : 0,
      durationMs: json['durationMs'] is num
          ? (json['durationMs'] as num).toInt()
          : 0,
      updatedAt: json['updatedAt'] is num
          ? (json['updatedAt'] as num).toInt()
          : 0,
    );
  }
}

class FavoriteItem {
  const FavoriteItem({
    required this.vodKey,
    required this.siteKey,
    required this.siteName,
    required this.vodId,
    required this.title,
    this.posterUrl = '',
    this.remarks = '',
    this.year = '',
    required this.addedAt,
    this.episodeCount = 0,
    this.episodeCheckedAt = 0,
    this.updateLog = const [],
  });

  final String vodKey;
  final String siteKey;
  final String siteName;
  final String vodId;
  final String title;
  final String posterUrl;
  final String remarks;
  final String year;
  final int addedAt;

  /// v1.4.8 追剧日历: last known episode count snapshot for this
  /// FAVORITED show (0 = no baseline yet). Update dates are detected,
  /// never guessed: when a later check sees a larger count, that day
  /// is recorded in [updateLog].
  final int episodeCount;
  final int episodeCheckedAt;

  /// Detected updates, newest last: (atMs, episodeCountAfterUpdate).
  final List<({int at, int count})> updateLog;

  FavoriteItem copyWith({
    String? remarks,
    int? episodeCount,
    int? episodeCheckedAt,
    List<({int at, int count})>? updateLog,
  }) => FavoriteItem(
    vodKey: vodKey, siteKey: siteKey, siteName: siteName, vodId: vodId,
    title: title, posterUrl: posterUrl, remarks: remarks ?? this.remarks,
    year: year, addedAt: addedAt,
    episodeCount: episodeCount ?? this.episodeCount,
    episodeCheckedAt: episodeCheckedAt ?? this.episodeCheckedAt,
    updateLog: updateLog ?? this.updateLog,
  );

  /// Episode count of a detail payload: max episodes across routes,
  /// falling back to remarks like 更新至第12集 / 第12集.
  static int episodeCountOf(VodItem vod) {
    var best = 0;
    for (final s in vod.playSources) {
      if (s.episodes.length > best) best = s.episodes.length;
    }
    final m = RegExp(r'第\s*(\d+)\s*集').firstMatch(vod.remarks);
    final fromRemarks = m == null ? 0 : int.parse(m.group(1)!);
    return best > fromRemarks ? best : fromRemarks;
  }

  /// Apply a fresh count check. Baseline (known 0) records no fake
  /// update; an increase appends today's detected update; a decrease
  /// (route/source change) only re-baselines.
  FavoriteItem withEpisodeCheck(int count, int nowMs) {
    if (count <= 0) return copyWith(episodeCheckedAt: nowMs);
    if (episodeCount > 0 && count > episodeCount) {
      final day = DateTime.fromMillisecondsSinceEpoch(nowMs);
      final sameDay = updateLog.isNotEmpty &&
          () { final d = DateTime.fromMillisecondsSinceEpoch(updateLog.last.at);
               return d.year == day.year && d.month == day.month && d.day == day.day; }();
      final log = [...updateLog];
      if (sameDay) { log[log.length - 1] = (at: nowMs, count: count); }
      else { log.add((at: nowMs, count: count)); }
      return copyWith(episodeCount: count, episodeCheckedAt: nowMs,
          updateLog: log.length > 90 ? log.sublist(log.length - 90) : log);
    }
    return copyWith(episodeCount: count, episodeCheckedAt: nowMs);
  }

  Map<String, dynamic> toJson() => {
    'vodKey': vodKey,
    'siteKey': siteKey,
    'siteName': siteName,
    'vodId': vodId,
    'title': title,
    'posterUrl': posterUrl,
    'remarks': remarks,
    'year': year,
    'addedAt': addedAt,
    'episodeCount': episodeCount,
    'episodeCheckedAt': episodeCheckedAt,
    'updateLog': [for (final e in updateLog) {'at': e.at, 'count': e.count}],
  };

  factory FavoriteItem.fromJson(Map<String, dynamic> json) {
    final siteKey = (json['siteKey'] ?? '').toString();
    final vodId = (json['vodId'] ?? '').toString();
    final rawKey = (json['vodKey'] ?? '').toString();
    return FavoriteItem(
      vodKey: rawKey.isNotEmpty ? rawKey : '$siteKey::$vodId',
      siteKey: siteKey,
      siteName: (json['siteName'] ?? '').toString(),
      vodId: vodId,
      title: (json['title'] ?? '').toString(),
      posterUrl: (json['posterUrl'] ?? '').toString(),
      remarks: (json['remarks'] ?? '').toString(),
      year: (json['year'] ?? '').toString(),
      addedAt: json['addedAt'] is num
          ? (json['addedAt'] as num).toInt()
          : DateTime.now().millisecondsSinceEpoch,
      episodeCount: json['episodeCount'] is num
          ? (json['episodeCount'] as num).toInt() : 0,
      episodeCheckedAt: json['episodeCheckedAt'] is num
          ? (json['episodeCheckedAt'] as num).toInt() : 0,
      updateLog: json['updateLog'] is List
          ? [for (final e in json['updateLog'] as List)
              if (e is Map && e['at'] is num && e['count'] is num)
                (at: (e['at'] as num).toInt(), count: (e['count'] as num).toInt())]
          : const [],
    );
  }
}

class SearchChunk {
  const SearchChunk({
    required this.siteKey,
    required this.siteName,
    required this.isPanSite,
    this.siteOrder = 0,
    this.items = const [],
    this.completed = false,
    this.error = '',
  });

  final String siteKey;
  final String siteName;
  final bool isPanSite;

  /// User drag order of the producing site （站源管理排序）; tiebreaker
  /// inside a priority group so reordering sites reorders results.
  final int siteOrder;
  final List<VodItem> items;
  final bool completed;
  final String error;

  Map<String, dynamic> toJson() => {
    'siteKey': siteKey,
    'siteName': siteName,
    'isPanSite': isPanSite,
    'siteOrder': siteOrder,
    'items': items.map((e) => e.toJson()).toList(),
    'completed': completed,
    'error': error,
  };

  factory SearchChunk.fromJson(Map<String, dynamic> json) {
    final items = <VodItem>[];
    if (json['items'] is List) {
      for (final item in json['items'] as List) {
        if (item is Map) {
          items.add(VodItem.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return SearchChunk(
      siteKey: (json['siteKey'] ?? '').toString(),
      siteName: (json['siteName'] ?? '').toString(),
      isPanSite: json['isPanSite'] is bool ? json['isPanSite'] as bool : false,
      siteOrder: json['siteOrder'] is num
          ? (json['siteOrder'] as num).toInt()
          : 0,
      items: items,
      completed: json['completed'] is bool ? json['completed'] as bool : false,
      error: (json['error'] ?? '').toString(),
    );
  }
}
