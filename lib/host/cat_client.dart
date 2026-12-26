// Local-HTTP client for a running cat-source bundle (formalized from stage-0 POC).
// Contract verified in the previous round against a real bundle:
//   GET  /config            -> {video:{sites:[{key,name,api,...}]}, ...}
//   POST {site.api}/home    -> {class:[...], filters:{...}, list:[...]}
//   POST {site.api}/category|search|detail|play  (same POST-JSON shape;
//        search/detail/play shapes NOT yet verified against a real bundle,
//        parsing here is deliberately tolerant)
import 'dart:convert';
import 'dart:io';

class CatSite {
  CatSite({required this.key, required this.name, required this.api, this.raw = const {}});
  final String key;
  final String name;
  final String api;
  final Map<String, dynamic> raw;

  factory CatSite.fromJson(Map<String, dynamic> j) => CatSite(
        key: '${j['key'] ?? ''}',
        name: '${j['name'] ?? j['key'] ?? ''}',
        api: '${j['api'] ?? ''}',
        raw: j,
      );
}

class VodItem {
  VodItem({required this.id, required this.name, this.pic, this.remarks, this.raw = const {}});
  final String id;
  final String name;
  final String? pic;
  final String? remarks;
  final Map<String, dynamic> raw;

  factory VodItem.fromJson(Map<String, dynamic> j) => VodItem(
        id: '${j['vod_id'] ?? j['id'] ?? ''}',
        name: '${j['vod_name'] ?? j['name'] ?? ''}',
        pic: (j['vod_pic'] ?? j['pic']) as String?,
        remarks: (j['vod_remarks'] ?? j['remarks']) as String?,
        raw: j,
      );
}

class CatClient {
  CatClient(this.port, {HttpClient? http}) : _http = http ?? HttpClient();
  final int port;
  final HttpClient _http;

  String _abs(String api) =>
      api.startsWith('http') ? api : 'http://127.0.0.1:$port${api.startsWith('/') ? '' : '/'}$api';

  Future<dynamic> _getJson(String url) async {
    final req = await _http.getUrl(Uri.parse(url));
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) {
      throw HttpException('GET $url -> ${res.statusCode}', uri: Uri.parse(url));
    }
    return jsonDecode(body);
  }

  Future<Map<String, dynamic>> _postJson(String url, Map<String, dynamic> payload) async {
    final req = await _http.postUrl(Uri.parse(url));
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(payload));
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) {
      throw HttpException('POST $url -> ${res.statusCode}', uri: Uri.parse(url));
    }
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) return decoded;
    return {'data': decoded};
  }

  Future<List<CatSite>> sites() async {
    final j = await _getJson('http://127.0.0.1:$port/config');
    final video = (j is Map ? j['video'] : null) as Map?;
    final list = (video?['sites'] ?? (j is Map ? j['sites'] : null) ?? []) as List;
    return list
        .whereType<Map>()
        .map((e) => CatSite.fromJson(e.cast<String, dynamic>()))
        .where((s) => s.api.isNotEmpty)
        .toList();
  }

  Future<Map<String, dynamic>> home(CatSite s) =>
      _postJson('${_abs(s.api)}/home', const {});

  Future<Map<String, dynamic>> category(CatSite s, String tid, {int page = 1, Map<String, dynamic> filters = const {}}) =>
      _postJson('${_abs(s.api)}/category', {'tid': tid, 'pg': page, 'filter': true, 'filters': filters});

  Future<List<VodItem>> search(CatSite s, String keyword, {int page = 1}) async {
    final j = await _postJson('${_abs(s.api)}/search', {'wd': keyword, 'pg': page, 'quick': false});
    final list = (j['list'] ?? []) as List;
    return list.whereType<Map>().map((e) => VodItem.fromJson(e.cast<String, dynamic>())).toList();
  }

  Future<Map<String, dynamic>> detail(CatSite s, String id) =>
      _postJson('${_abs(s.api)}/detail', {'id': id});

  /// Returns raw play payload; expected to carry url + headers for the
  /// player. Header pass-through must be verified per platform (stage 0).
  Future<Map<String, dynamic>> play(CatSite s, String flag, String id) =>
      _postJson('${_abs(s.api)}/play', {'flag': flag, 'id': id});

  void close() => _http.close(force: true);
}
