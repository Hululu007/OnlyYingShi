/// Only影视 data models: source configs, site toggles, history/favorites,
/// episode lines and resume positions. No source is built in; every
/// [SourceConfig] is created by the user importing their own entry URL.
library;

class SourceConfig {
  SourceConfig({
    required this.id,
    required this.name,
    required this.displayUrl,
    required this.addedAt,
    this.checksum,
    this.enabled = true,
    this.siteToggles = const {},
  });

  final String id;
  String name;

  /// Credential-free form for display/logging. The raw entry URL (which may
  /// embed credentials) lives only in platform secure storage, keyed by id.
  final String displayUrl;
  final DateTime addedAt;
  String? checksum;
  bool enabled;

  /// siteKey -> enabled. Missing key means enabled.
  Map<String, bool> siteToggles;

  bool siteEnabled(String key) => siteToggles[key] ?? true;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'displayUrl': displayUrl,
    'addedAt': addedAt.toIso8601String(),
    'checksum': checksum,
    'enabled': enabled,
    'siteToggles': siteToggles,
  };

  factory SourceConfig.fromJson(Map<String, dynamic> j) => SourceConfig(
    id: '${j['id']}',
    name: '${j['name'] ?? '未命名源'}',
    displayUrl: '${j['displayUrl'] ?? ''}',
    addedAt: DateTime.tryParse('${j['addedAt']}') ?? DateTime.now(),
    checksum: j['checksum'] as String?,
    enabled: j['enabled'] != false,
    siteToggles: ((j['siteToggles'] as Map?) ?? const {}).map(
      (k, v) => MapEntry('$k', v == true),
    ),
  );
}

class Episode {
  const Episode({required this.name, required this.id});
  final String name;
  final String id;
}

class PlayLine {
  const PlayLine({required this.flag, required this.episodes});
  final String flag;
  final List<Episode> episodes;
}

/// Names some audio/info sites return instead of a real title.
const kGenericVodNames = {
  '专辑',
  '单集',
  '主播',
  '电台',
  '分类',
  '推荐',
  '热门',
  '最新',
  '全部',
  '未知',
  '无标题',
};
bool isGenericVodName(String n) => kGenericVodNames.contains(n.trim());

/// Domain-like default source names (old imports) display as a
/// friendly label, never as a bare domain on the home title.
String displaySourceName(String name) {
  final n = name.trim();
  final domainLike = RegExp(r'^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$').hasMatch(n);
  return (n.isEmpty || domainLike) ? '我的猫源' : n;
}

/// Search ranking: real title + poster first, generic/no-poster last.
int searchScore(String keyword, String name, String? pic) {
  var s = 0;
  if (name == keyword) s += 100;
  if (name.contains(keyword)) s += 50;
  if (pic != null && pic.isNotEmpty) s += 20;
  if (isGenericVodName(name)) s -= 80;
  return s;
}

String _playText(dynamic v) {
  if (v == null) return '';
  if (v is List) {
    return v.map(_playText).where((e) => e.isNotEmpty).join(r'$$$');
  }
  if (v is Map) {
    return v.values.map(_playText).where((e) => e.isNotEmpty).join(r'$$$');
  }
  return '$v';
}

/// Parse TVBox-style vod_play_from / vod_play_url, tolerant of the
/// shapes real bundles return: string or list, '$$$' or '$$' line
/// separators, '#' or newline episodes, 'name$id' or bare url.
List<PlayLine> parsePlayLines(dynamic fromRaw, dynamic urlRaw) {
  final from = _playText(fromRaw);
  final url = _playText(urlRaw);
  if (url.isEmpty) return [];
  final flags = from.isEmpty ? ['播放'] : from.split(RegExp(r'\$\$\$?'));
  final groups = url.split(RegExp(r'\$\$\$?'));
  final lines = <PlayLine>[];
  for (var i = 0; i < groups.length; i++) {
    final eps = <Episode>[];
    for (final part in groups[i].split(RegExp(r'[#\n]'))) {
      if (part.isEmpty) continue;
      final idx = part.indexOf(r'$');
      if (idx < 0) {
        eps.add(Episode(name: part, id: part));
      } else {
        eps.add(
          Episode(name: part.substring(0, idx), id: part.substring(idx + 1)),
        );
      }
    }
    if (eps.isNotEmpty) {
      lines.add(
        PlayLine(
          flag: i < flags.length && flags[i].isNotEmpty
              ? flags[i]
              : '线路${i + 1}',
          episodes: eps,
        ),
      );
    }
  }
  return lines;
}

class HistoryEntry {
  HistoryEntry({
    required this.sourceId,
    required this.siteKey,
    required this.vodId,
    required this.name,
    this.pic,
    this.flag,
    this.episodeName,
    this.positionMs = 0,
    this.durationMs = 0,
    required this.updatedAt,
  });

  final String sourceId;
  final String siteKey;
  final String vodId;
  final String name;
  final String? pic;
  String? flag;
  String? episodeName;
  int positionMs;
  int durationMs;
  DateTime updatedAt;

  String get key => '$sourceId|$siteKey|$vodId';
  double get progress =>
      durationMs > 0 ? (positionMs / durationMs).clamp(0, 1) : 0;

  Map<String, dynamic> toJson() => {
    'sourceId': sourceId,
    'siteKey': siteKey,
    'vodId': vodId,
    'name': name,
    'pic': pic,
    'flag': flag,
    'episodeName': episodeName,
    'positionMs': positionMs,
    'durationMs': durationMs,
    'updatedAt': updatedAt.toIso8601String(),
  };

  factory HistoryEntry.fromJson(Map<String, dynamic> j) => HistoryEntry(
    sourceId: '${j['sourceId']}',
    siteKey: '${j['siteKey']}',
    vodId: '${j['vodId']}',
    name: '${j['name'] ?? ''}',
    pic: j['pic'] as String?,
    flag: j['flag'] as String?,
    episodeName: j['episodeName'] as String?,
    positionMs: (j['positionMs'] as num?)?.toInt() ?? 0,
    durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
    updatedAt: DateTime.tryParse('${j['updatedAt']}') ?? DateTime.now(),
  );
}

/// Refined episode label: pan sites name episodes by raw file name,
/// e.g. `[5.8GB]Tantara.S01E01.2160p.H.265.SDR.mkv【梦响年代
/// Tantara (2026)/4K SDR 硬字幕】`. The button should read 第01集
/// with size/quality as small meta text, not the whole file name.
class EpisodeLabel {
  const EpisodeLabel(this.title, this.meta);
  final String title;
  final String meta;
}

EpisodeLabel episodeLabel(String rawName) {
  final name = rawName.trim();
  final meta = <String>[];
  final size = RegExp(
    r'\[(\d+(?:\.\d+)?\s*(?:GB|MB|TB))\]',
    caseSensitive: false,
  ).firstMatch(name);
  if (size != null) meta.add(size.group(1)!.replaceAll(' ', ''));
  final quality = RegExp(
    r'(2160p|1080p|720p|480p|4K|2K)',
    caseSensitive: false,
  ).firstMatch(name);
  if (quality != null) {
    final q = quality.group(1)!;
    meta.add(q == '2160p' ? '4K' : q);
  }
  if (RegExp(r'H\.?265|HEVC', caseSensitive: false).hasMatch(name)) {
    meta.add('H.265');
  } else if (RegExp(r'H\.?264|AVC', caseSensitive: false).hasMatch(name)) {
    meta.add('H.264');
  }
  if (name.contains('硬字幕')) meta.add('硬字幕');
  if (name.contains('臻彩')) meta.add('臻彩');
  if (name.contains('杜比') || RegExp(r'Dolby|DV\b').hasMatch(name)) {
    meta.add('杜比');
  }

  String? title;
  final se = RegExp(r'[Ss]\d{1,2}[Ee](\d{1,3})').firstMatch(name);
  final ep = RegExp(r'[Ee][Pp]?\.?\s*(\d{1,3})\b').firstMatch(name);
  final cn = RegExp(r'第\s*(\d{1,3})\s*[集话期]').firstMatch(name);
  final num = se?.group(1) ?? cn?.group(1) ?? ep?.group(1);
  if (num != null) {
    title = '第${num.padLeft(2, '0')}集';
  } else if (name.contains('正片')) {
    title = '正片';
  } else if (name.contains('预告')) {
    title = '预告';
  } else if (name.length <= 12 && !name.contains('.')) {
    title = name; // already a short human label
  } else {
    // Fall back to the bracketed human part, else a cleaned stem.
    final bracket = RegExp(r'【([^】]+)】').firstMatch(name)?.group(1);
    var stem = (bracket ?? name)
        .replaceAll(RegExp(r'\[[^\]]*\]'), '')
        .replaceAll(
          RegExp(r'\.(mkv|mp4|avi|mov|ts|m3u8)$', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'[._]+'), ' ')
        .trim();
    if (stem.length > 18) stem = '${stem.substring(0, 18)}…';
    title = stem.isEmpty ? name : stem;
  }
  return EpisodeLabel(title, meta.join(' · '));
}

/// De-duplicate an intro that the bundle repeats verbatim (whole
/// text twice, or the same sentence twice in a row).
String dedupeIntro(String raw) {
  var text = raw.replaceAll(RegExp(r'<[^>]*>'), '').trim();
  if (text.isEmpty) return text;
  // Whole text duplicated: A + A (allow a separator between).
  final half = text.length ~/ 2;
  if (text.length.isEven && text.substring(0, half) == text.substring(half)) {
    text = text.substring(0, half).trim();
  }
  // Consecutive duplicate sentences.
  final parts = text.split(RegExp(r'(?<=[。！？])'));
  final out = <String>[];
  for (final p in parts) {
    final s = p.trim();
    if (s.isEmpty) continue;
    if (out.isEmpty || out.last != s) out.add(s);
  }
  return out.join();
}

/// Pan-backed site heuristic for the aggregate filter rail icon:
/// cloud for drive sites, bolt for direct-link sites.
bool isPanSiteName(String name) {
  const marks = [
    '4K',
    '夸克',
    'UC',
    '百度',
    '阿里',
    '115',
    '天翼',
    '123',
    '网盘',
    '云盘',
    '盘',
  ];
  return marks.any(name.contains);
}
