// Local-HTTP client for a running cat-source bundle (formalized from stage-0 POC).
// Contract verified in the previous round against a real bundle:
//   GET  /config            -> {video:{sites:[{key,name,api,...}]}, ...}
//   POST {site.api}/home    -> {class:[...], filters:{...}, list:[...]}
//   POST {site.api}/category|search|detail|play  (same POST-JSON shape;
//        search/detail/play shapes NOT yet verified against a real bundle,
//        parsing here is deliberately tolerant)
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'pan_providers.dart';

class CatSite {
  CatSite({
    required this.key,
    required this.name,
    required this.api,
    this.indexs = 0,
    this.type = 3,
    this.raw = const {},
  });
  final String key;
  final String name;
  final String api;

  /// Protocol flag: indexs=1 marks an index/info site (e.g. Douban);
  /// clicking its items jumps to aggregate search instead of detail.
  final int indexs;
  final int type;
  bool get isIndexSite => indexs == 1;
  final Map<String, dynamic> raw;

  factory CatSite.fromJson(Map<String, dynamic> j) => CatSite(
    key: '${j['key'] ?? ''}',
    name: '${j['name'] ?? j['key'] ?? ''}',
    api: '${j['api'] ?? ''}',
    indexs: j['indexs'] is num ? (j['indexs'] as num).toInt() : 0,
    type: j['type'] is num ? (j['type'] as num).toInt() : 3,
    raw: j,
  );
}

class VodItem {
  VodItem({
    required this.id,
    required this.name,
    this.pic,
    this.remarks,
    this.raw = const {},
  });
  final String id;
  final String name;
  final String? pic;
  final String? remarks;
  final Map<String, dynamic> raw;

  factory VodItem.fromJson(Map<String, dynamic> j) {
    var pic = '${j['vod_pic'] ?? j['pic'] ?? ''}'.trim();
    if (pic.startsWith('//')) pic = 'https:$pic';
    final name = '${j['vod_name'] ?? j['name'] ?? j['title'] ?? ''}'.trim();
    return VodItem(
      id: '${j['vod_id'] ?? j['id'] ?? ''}',
      name: name,
      pic: pic.isEmpty ? null : pic,
      remarks: (j['vod_remarks'] ?? j['remarks']) as String?,
      raw: j,
    );
  }
}

class CatClient {
  CatClient(this.port, {HttpClient? http, this.logFilePath})
    : _http = http ?? HttpClient();
  int port;

  /// Called once when the loopback service is dead (refused/reset):
  /// restarts the source and returns the NEW port. Fixes stale-port
  /// pages after the :node process restarted on another port.
  Future<int> Function()? onDead;

  /// `dataDir/node.log` on Android (stdout/stderr of the bundle).
  /// Appended to request errors so /config failures show the real
  /// cause instead of a bare "Connection reset by peer".
  final String? logFilePath;
  final HttpClient _http;

  String _abs(String api) => api.startsWith('http')
      ? api
      : 'http://127.0.0.1:$port${api.startsWith('/') ? '' : '/'}$api';

  Future<String> _logTail() async {
    final p = logFilePath;
    if (p == null) return '';
    try {
      // Give the :node process a moment to flush its stack to disk.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      var text = (await File(p).readAsString()).trim();
      if (text.isEmpty) return '';
      // Never surface credentials the bundle may have logged.
      text = text.replaceAll(
        RegExp(
          r'(cookie|token|BDUSS|STOKEN|__pus|password)(["\x27]?\s*[:=]\s*["\x27]?)[^\s",}\x27]+',
          caseSensitive: false,
        ),
        r'$1$2***',
      );
      return '\nnode.log:\n${text.substring(text.length > 2000 ? text.length - 2000 : 0)}';
    } catch (_) {
      return '';
    }
  }

  Future<dynamic> _getJson(
    String url, {
    Duration timeout = const Duration(seconds: 20),
    bool recovered = false,
  }) async {
    try {
      final req = await _http.getUrl(Uri.parse(url)).timeout(timeout);
      final res = await req.close().timeout(timeout);
      final body = await res.transform(utf8.decoder).join().timeout(timeout);
      if (res.statusCode != 200) {
        throw HttpException(
          'GET $url -> ${res.statusCode}: ${body.length > 2000 ? body.substring(0, 2000) : body}',
          uri: Uri.parse(url),
        );
      }
      return jsonDecode(body);
    } catch (e) {
      if (!recovered && onDead != null && _isDead(e)) {
        port = await onDead!();
        return _getJson(
          url.replaceFirst(RegExp(r'127\.0\.0\.1:\d+'), '127.0.0.1:$port'),
          timeout: timeout,
          recovered: true,
        );
      }
      throw HttpException(
        _friendly(e, timeout) + await _logTail(),
        uri: Uri.parse(url),
      );
    }
  }

  bool _isDead(Object e) {
    final s = '$e';
    return s.contains('Connection refused') ||
        s.contains('Connection reset') ||
        s.contains('Connection closed');
  }

  String _friendly(Object e, Duration timeout) => e is TimeoutException
      ? '请求超时（${timeout.inSeconds}秒），源站响应太慢，请重试或换站点。技术详情：$e'
      : '$e';

  Future<Map<String, dynamic>> _postJson(
    String url,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 15),
    bool recovered = false,
  }) async {
    try {
      final req = await _http.postUrl(Uri.parse(url)).timeout(timeout);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));
      final res = await req.close().timeout(timeout);
      final body = await res.transform(utf8.decoder).join().timeout(timeout);
      if (res.statusCode != 200) {
        throw HttpException(
          'POST $url -> ${res.statusCode}: ${body.length > 2000 ? body.substring(0, 2000) : body}',
          uri: Uri.parse(url),
        );
      }
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return decoded;
      return {'data': decoded};
    } catch (e) {
      if (!recovered && onDead != null && _isDead(e)) {
        port = await onDead!();
        return _postJson(
          url.replaceFirst(RegExp(r'127\.0\.0\.1:\d+'), '127.0.0.1:$port'),
          payload,
          timeout: timeout,
          recovered: true,
        );
      }
      throw HttpException(
        _friendly(e, timeout) + await _logTail(),
        uri: Uri.parse(url),
      );
    }
  }

  Future<List<CatSite>> sites() async {
    // Bounded retry: some bundles report the port while /config is
    // still lazy-initialising (first hit reset/refused, then fine).
    // A dead process still fails after the retries, with node.log.
    // Root cause of the intermittent /config 500 (TypeError reading
    // 'length', then success a minute later): the bundle reports its
    // port before its async init (remote config / site list fetch)
    // finishes, so early /config hits uninitialised state. Desktop
    // POC had warm cache; first Android run did not. Retry 500s as
    // well as connection errors until init completes (bounded).
    Object? lastError;
    dynamic j;
    final deadline = DateTime.now().add(const Duration(seconds: 45));
    for (var attempt = 0; ; attempt++) {
      try {
        j = await _getJson('http://127.0.0.1:$port/config');
        lastError = null;
        break;
      } catch (e) {
        lastError = e;
        final s = '$e';
        final retryable =
            s.contains('Connection reset') ||
            s.contains('Connection refused') ||
            s.contains('Connection closed') ||
            s.contains('-> 500') ||
            s.contains('-> 502') ||
            s.contains('-> 503');
        if (!retryable || DateTime.now().isAfter(deadline)) rethrow;
        final waitMs = attempt < 4 ? 600 * (attempt + 1) : 2500;
        await Future<void>.delayed(Duration(milliseconds: waitMs));
      }
    }
    if (lastError != null) throw lastError;
    final video = (j is Map ? j['video'] : null) as Map?;
    final list =
        (video?['sites'] ?? (j is Map ? j['sites'] : null) ?? []) as List;
    return list
        .whereType<Map>()
        .map((e) => CatSite.fromJson(e.cast<String, dynamic>()))
        .where((s) => s.api.isNotEmpty)
        .toList();
  }

  Future<Map<String, dynamic>> home(CatSite s) =>
      _postJson('${_abs(s.api)}/home', const {});

  Future<Map<String, dynamic>> category(
    CatSite s,
    String tid, {
    int page = 1,
    Map<String, dynamic> filters = const {},
  }) => _postJson('${_abs(s.api)}/category', {
    'tid': tid,
    'pg': page,
    'filter': true,
    'filters': filters,
  });

  Future<List<VodItem>> search(
    CatSite s,
    String keyword, {
    int page = 1,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final j = await _postJson('${_abs(s.api)}/search', {
      'wd': keyword,
      'pg': page,
      'quick': false,
    }, timeout: timeout);
    final list = (j['list'] ?? []) as List;
    return list
        .whereType<Map>()
        .map((e) => VodItem.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  Future<Map<String, dynamic>> detail(CatSite s, String id) =>
      _postJson('${_abs(s.api)}/detail', {'id': id});

  /// Returns raw play payload; expected to carry url + headers for the
  /// player. Header pass-through must be verified per platform (stage 0).
  Future<Map<String, dynamic>> play(CatSite s, String flag, String id) =>
      _postJson('${_abs(s.api)}/play', {'flag': flag, 'id': id});

  /// Tolerant JSON request for bundle config endpoints. Returns
  /// null on 404/405 (bundle does not implement it) instead of
  /// throwing, so the config page can mark it unsupported.
  Future<dynamic> _configRequest(
    String method,
    String path, [
    Map<String, dynamic>? payload,
  ]) async {
    final url = 'http://127.0.0.1:$port$path';
    const timeout = Duration(seconds: 10);
    final req = await _http.openUrl(method, Uri.parse(url)).timeout(timeout);
    if (payload != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));
    }
    final res = await req.close().timeout(timeout);
    final body = await res.transform(utf8.decoder).join().timeout(timeout);
    if (res.statusCode == 404 || res.statusCode == 405) return null;
    if (res.statusCode != 200) {
      throw HttpException(
        '$method $path -> ${res.statusCode}',
        uri: Uri.parse(url),
      );
    }
    if (body.trim().isEmpty) return const <String, dynamic>{};
    try {
      return jsonDecode(body);
    } catch (_) {
      return body;
    }
  }

  /// Current credential the bundle holds for [p], or null.
  /// The value is a secret: callers must not log or display it.
  Future<String?> panCredential(PanProvider p) async {
    final j = await _configRequest('GET', p.endpoint);
    return extractPanCredential(j, p.field);
  }

  /// Inject a credential into the running bundle. Tries PUT then
  /// POST (bundles differ); returns false when unsupported.
  Future<bool> setPanCredential(PanProvider p, String value) async {
    for (final method in ['PUT', 'POST']) {
      try {
        final j = await _configRequest(method, p.endpoint, {p.field: value});
        if (j != null) return true;
      } catch (_) {
        // fall through to the next verb
      }
    }
    return false;
  }

  /// QR-login image reference from the bundle, or null.
  Future<String?> panQrImage(PanProvider p) async {
    final path = p.qrEndpoint;
    if (path == null) return null;
    final j = await _configRequest('GET', path);
    return extractQrImage(j);
  }

  void close() => _http.close(force: true);
}
