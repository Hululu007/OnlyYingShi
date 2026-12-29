import 'dart:convert';

import '../cloud/pan_resolver.dart';
import '../utils/http_client.dart';

/// TVBox/CatVod `parses` entry from subscription/bundle config.
/// type 0=sniff page, 1=JSON parse API, 2=JSON ext, 3=aggregate.
/// `ext.flag` declares which play flags it serves.
class ParseConfig {
  const ParseConfig({required this.name, required this.type, required this.url, this.flags = const []});
  final String name;
  final int type;
  final String url;
  final List<String> flags;

  static ParseConfig? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final url = (raw['url'] ?? '').toString().trim();
    if (url.isEmpty || url == 'SuperParse') return null;
    if (!url.startsWith('http://') && !url.startsWith('https://')) return null;
    final flags = <String>[];
    final ext = raw['ext'];
    Object? flagRaw = ext is Map ? ext['flag'] : raw['flag'];
    if (flagRaw is List) flags.addAll(flagRaw.map((e) => e.toString().trim()).where((e) => e.isNotEmpty));
    if (flagRaw is String && flagRaw.trim().isNotEmpty) flags.add(flagRaw.trim());
    return ParseConfig(
      name: (raw['name'] ?? '解析').toString().trim(),
      type: raw['type'] is num ? (raw['type'] as num).toInt() : int.tryParse('${raw['type']}') ?? 0,
      url: url,
      flags: flags,
    );
  }

  Map<String, dynamic> toJson() => {'name': name, 'type': type, 'url': url, if (flags.isNotEmpty) 'ext': {'flag': flags}};

  static List<ParseConfig> fromConfig(Object? root, Object? video) {
    final out = <ParseConfig>[];
    final seen = <String>{};
    for (final list in [
      if (root is Map && root['parses'] is List) root['parses'] as List,
      if (video is Map && video['parses'] is List) video['parses'] as List,
    ]) {
      for (final e in list) {
        final p = fromJson(e);
        if (p != null && seen.add(p.url)) out.add(p);
      }
    }
    return out;
  }

  bool matchesFlag(String flag, String siteKey, String siteName) {
    if (flags.isEmpty) return true;
    final f = flag.trim().toLowerCase();
    return flags.any((e) {
      final x = e.trim().toLowerCase();
      return x == f || x == siteKey.toLowerCase() || x == siteName.toLowerCase() || (f.isNotEmpty && f.contains(x));
    });
  }
}

class ParsedStream {
  const ParsedStream(this.url, [this.headers = const {}]);
  final String url;
  final Map<String, String> headers;
}

/// Resolves parse=1/jx=1 play results to a direct stream:
/// 1) webpage sniff (m3u8/mp4/... in page / player json),
/// 2) config `parses` APIs (JSON or sniff, flag-matched first),
/// 3) bundle-local proxy candidates for bare pan tokens
///    (网盘免登录线路: token must go through the bundle's own proxy).
class ParseResolver {
  ParseResolver(this._http);
  final HttpClient _http;

  static final _mediaRe = RegExp(
    r'''https?://[^\s"'<>\\]+?\.(?:m3u8|mp4|mkv|mov|webm|flv|mpd|ts|m4v)(?:\?[^\s"'<>\\]*)?''',
    caseSensitive: false,
  );

  static String unescape(String s) => s
      .replaceAll(r'\/', '/')
      .replaceAll(r'\u0026', '&')
      .replaceAll(r'\u002F', '/')
      .replaceAll(r'\u002f', '/')
      .replaceAll('&amp;', '&');

  /// Extract first direct media URL from page/JSON text (pure, testable).
  static String? sniffMediaUrl(String body, {String? baseUrl}) {
    if (body.isEmpty) return null;
    final text = unescape(body);
    // JSON {"url":"https://..."} first if playable.
    try {
      final decoded = jsonDecode(text.trim());
      final fromJson = _urlFromJson(decoded);
      if (fromJson != null) return fromJson;
    } catch (_) {}
    for (final m in _mediaRe.allMatches(text)) {
      final u = m.group(0)!;
      if (u.contains('.js') || u.contains('ads')) continue;
      return u;
    }
    // player_aaaa / var url = "..." (may be relative or extensionless)
    final assign = RegExp(
      r'''(?:player_aaaa|var\s+url|url\s*[:=])[^\n]{0,200}?["']([^"']+\.(?:m3u8|mp4|mkv|mov|webm|flv|mpd)[^"']*)["']''',
      caseSensitive: false,
    ).firstMatch(text);
    final rel = assign?.group(1)?.trim() ?? '';
    if (rel.isNotEmpty) {
      if (rel.startsWith('http://') || rel.startsWith('https://')) return rel;
      if (baseUrl != null && baseUrl.isNotEmpty) {
        return Uri.parse(baseUrl).resolve(rel).toString();
      }
    }
    // Relative media path in page.
    final relM = RegExp(
      r'''["']((?:/[^\s"'<>]+?|[^\s"'<>:]+?)\.(?:m3u8|mp4)(?:\?[^\s"'<>]*)?)["']''',
      caseSensitive: false,
    ).firstMatch(text);
    final rp = relM?.group(1)?.trim() ?? '';
    if (rp.isNotEmpty && baseUrl != null && baseUrl.isNotEmpty) {
      return Uri.parse(baseUrl).resolve(rp).toString();
    }
    return null;
  }

  static String? _urlFromJson(Object? v, [int depth = 0]) {
    if (depth > 4) return null;
    if (v is Map) {
      for (final k in ['url', 'playUrl', 'play_url', 'src', 'file']) {
        final u = (v[k] ?? '').toString().trim();
        if (PanResolver.isDirectlyPlayableUrl(u)) return PanResolver.normalizePlayableUrl(u);
      }
      for (final e in v.values) {
        final r = _urlFromJson(e, depth + 1);
        if (r != null) return r;
      }
    } else if (v is List) {
      for (final e in v) {
        final r = _urlFromJson(e, depth + 1);
        if (r != null) return r;
      }
    } else if (v is String) {
      return sniffMediaUrl(v);
    }
    return null;
  }

  static Map<String, String> headersFromJson(String body) {
    try {
      final d = jsonDecode(body.trim());
      if (d is Map) {
        final h = d['header'] ?? d['headers'];
        if (h is Map) {
          return {for (final e in h.entries) e.key.toString(): e.value.toString()};
        }
      }
    } catch (_) {}
    return const {};
  }

  static String buildParseUrl(String parseUrl, String raw) {
    final enc = Uri.encodeComponent(raw);
    if (parseUrl.endsWith('=') || parseUrl.endsWith('?') || parseUrl.endsWith('&')) return '$parseUrl$enc';
    if (parseUrl.contains('?')) return '$parseUrl&url=$enc';
    return '$parseUrl?url=$enc';
  }

  static List<String> bundleProxyCandidates(String base, String siteKey, String token) {
    final enc = Uri.encodeComponent(token);
    return [
      '$base/proxy/$enc',
      '$base/proxy?url=$enc',
      '$base/proxy?do=$enc',
      '$base/spider/$siteKey/proxy?url=$enc',
      '$base/spider/$siteKey/proxy/$enc',
      '$base/spider/$siteKey/3/proxy?url=$enc',
      '$base/website/proxy?url=$enc',
      if (token.startsWith('/')) '$base$token',
    ];
  }

  Future<ParsedStream?> resolve({
    required String rawUrl,
    required String flag,
    required String siteKey,
    required String siteName,
    Map<String, String> headers = const {},
    List<ParseConfig> parses = const [],
    String? bundleBase,
  }) async {
    final raw = rawUrl.trim();
    if (raw.isEmpty) return null;
    // 1) Webpage sniff.
    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      final r = await _fetchSniff(raw, headers);
      if (r != null) return r;
    }
    // 2) Config parses, flag-matched first.
    final ordered = [
      ...parses.where((p) => p.matchesFlag(flag, siteKey, siteName)),
      ...parses.where((p) => !p.matchesFlag(flag, siteKey, siteName)),
    ];
    for (final p in ordered.take(12)) {
      var r = await _fetchSniff(buildParseUrl(p.url, raw), headers);
      r ??= await _fetchSniff(p.url, headers, postUrl: raw);
      if (r != null) return r;
    }
    // 3) Bundle-local proxy for bare token.
    if (bundleBase != null && bundleBase.isNotEmpty) {
      for (final c in bundleProxyCandidates(bundleBase, siteKey, raw)) {
        final r = await _fetchSniff(c, headers, candidateItself: true);
        if (r != null) return r;
      }
    }
    return null;
  }

  Future<ParsedStream?> _fetchSniff(String url, Map<String, String> headers, {bool candidateItself = false, String? postUrl}) async {
    try {
      final resp = postUrl == null
          ? await _http.getResponse(url, headers: headers, receiveTimeout: const Duration(seconds: 12))
          : await _http.postResponse(url, data: {'url': postUrl}, headers: headers, receiveTimeout: const Duration(seconds: 12));
      final body = resp.data ?? '';
      final ct = (resp.headers.value('content-type') ?? '').toLowerCase();
      if ((candidateItself || postUrl == null) &&
          (ct.contains('video') || ct.contains('mpegurl'))) {
        return ParsedStream(url, headers);
      }
      final found = sniffMediaUrl(body, baseUrl: url);
      if (found == null) return null;
      final h = headersFromJson(body);
      return ParsedStream(found, h.isNotEmpty ? h : headers);
    } catch (_) {
      return null;
    }
  }
}
