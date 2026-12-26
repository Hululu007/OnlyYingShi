/// Source manager: import (download + md5 verify), per-source data dirs,
/// config persistence, history/favorites persistence.
///
/// Layout under the app support directory:
///   sources.json            configs (display URLs only, no credentials)
///   history.json            watch history + favorites
///   `sources/<id>/index.js`   downloaded bundle (user-imported, never shipped)
///   `sources/<id>/data/`      bundle working dir (its own storage)
/// Raw entry URLs live in [CredentialStore] keyed by source id.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../models.dart';
import 'credential_store.dart';
import 'md5.dart';
import 'source_import.dart';

class ImportResult {
  ImportResult(this.config, {required this.downloaded, this.warning});
  final SourceConfig config;
  final bool downloaded;
  final String? warning;
}

class SourceManager {
  SourceManager({CredentialStore? credentials, this._rootOverride})
      : _credentials = credentials ?? SecureCredentialStore();

  final CredentialStore _credentials;
  final Directory? _rootOverride;
  Directory? _root;

  List<SourceConfig> sources = [];
  List<HistoryEntry> history = [];
  Set<String> favorites = {};

  Future<Directory> root() async {
    if (_root != null) return _root!;
    final base = _rootOverride ?? await getApplicationSupportDirectory();
    _root = Directory('${base.path}/only_yingshi');
    await _root!.create(recursive: true);
    return _root!;
  }

  Future<Directory> sourceDir(String id) async {
    final d = Directory('${(await root()).path}/sources/$id');
    await d.create(recursive: true);
    return d;
  }

  Future<String> bundlePath(String id) async =>
      '${(await sourceDir(id)).path}/index.js';

  Future<String> dataDir(String id) async {
    final d = Directory('${(await sourceDir(id)).path}/data');
    await d.create(recursive: true);
    return d.path;
  }

  Future<void> load() async {
    final r = await root();
    final sf = File('${r.path}/sources.json');
    if (await sf.exists()) {
      try {
        final j = jsonDecode(await sf.readAsString()) as Map;
        sources = ((j['sources'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => SourceConfig.fromJson(e.cast<String, dynamic>()))
            .toList();
      } catch (_) {
        sources = [];
      }
    }
    final hf = File('${r.path}/history.json');
    if (await hf.exists()) {
      try {
        final j = jsonDecode(await hf.readAsString()) as Map;
        history = ((j['history'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => HistoryEntry.fromJson(e.cast<String, dynamic>()))
            .toList();
        favorites =
            ((j['favorites'] as List?) ?? const []).map((e) => '$e').toSet();
      } catch (_) {
        history = [];
        favorites = {};
      }
    }
  }

  Future<void> _saveSources() async {
    final r = await root();
    await File('${r.path}/sources.json').writeAsString(jsonEncode(
        {'sources': sources.map((s) => s.toJson()).toList()}));
  }

  Future<void> _saveHistory() async {
    final r = await root();
    await File('${r.path}/history.json').writeAsString(jsonEncode({
      'history': history.map((h) => h.toJson()).toList(),
      'favorites': favorites.toList(),
    }));
  }

  Future<List<int>> _fetchBytes(String url) async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, 'OnlyYingShi/1.0.1');
      final res = await req.close();
      if (res.statusCode != 200) {
        throw HttpException('下载失败 HTTP ${res.statusCode}');
      }
      final chunks = <int>[];
      await for (final c in res) {
        chunks.addAll(c);
      }
      return chunks;
    } finally {
      client.close(force: true);
    }
  }

  /// Import or refresh a source from a user-pasted entry URL.
  /// .md5 entries: fetch checksum, reuse cache when unchanged, otherwise
  /// download the bundle and verify it against the declared checksum.
  /// Direct .js entries: download as-is (no checksum to verify; warned).
  Future<ImportResult> importSource(String rawUrl, {String? name}) async {
    final entry = SourceEntry(rawUrl.trim());
    if (!entry.uri.hasScheme ||
        !(entry.uri.scheme == 'http' || entry.uri.scheme == 'https')) {
      throw const FormatException('请输入 http/https 开头的猫源地址');
    }
    final id = md5Hex(utf8.encode(entry.displayUrl)).substring(0, 16);
    final existing =
        sources.where((s) => s.id == id).firstOrNull;
    final config = existing ??
        SourceConfig(
          id: id,
          name: name?.trim().isNotEmpty == true
              ? name!.trim()
              : entry.uri.host,
          displayUrl: entry.displayUrl,
          addedAt: DateTime.now(),
        );
    final bundleFile = File(await bundlePath(id));
    var downloaded = false;
    String? warning;

    if (entry.isMd5Entry) {
      final checksum =
          utf8.decode(await _fetchBytes(entry.rawUrl.trim())).trim();
      final local = await bundleFile.exists()
          ? await bundleFile.readAsBytes()
          : null;
      final decision =
          decideImport(remoteChecksum: checksum, localBundleBytes: local);
      if (decision == ImportDecision.invalidChecksum) {
        throw const FormatException('校验文件内容无效，不是标准猫源 .md5 入口');
      }
      if (decision == ImportDecision.download) {
        final bytes = await _fetchBytes(entry.bundleUrl);
        if (!verifyBundle(bytes, checksum)) {
          throw const FormatException(
              '下载内容与校验值不一致，已拒绝保存（源可能被篡改或地址错误）');
        }
        await bundleFile.writeAsBytes(bytes, flush: true);
        downloaded = true;
      }
      config.checksum = checksum.toLowerCase();
      warning = '校验只保证与入口声明一致；引导壳类源的真身可被作者更换，'
          '请只导入你信任的源。';
    } else {
      final bytes = await _fetchBytes(entry.bundleUrl);
      await bundleFile.writeAsBytes(bytes, flush: true);
      config.checksum = md5Hex(bytes);
      downloaded = true;
      warning = '该地址不是 .md5 入口，无校验可验，请确认来源可信。';
    }

    await _credentials.save('source_url_$id', entry.rawUrl.trim());
    if (existing == null) sources.add(config);
    await _saveSources();
    return ImportResult(config, downloaded: downloaded, warning: warning);
  }

  Future<void> removeSource(String id) async {
    sources.removeWhere((s) => s.id == id);
    await _credentials.delete('source_url_$id');
    final d = await sourceDir(id);
    if (await d.exists()) await d.delete(recursive: true);
    await _saveSources();
  }

  Future<void> setSourceEnabled(String id, bool enabled) async {
    for (final s in sources) {
      if (s.id == id) s.enabled = enabled;
    }
    await _saveSources();
  }

  Future<void> setSiteEnabled(
      String sourceId, String siteKey, bool enabled) async {
    for (final s in sources) {
      if (s.id == sourceId) {
        s.siteToggles = {...s.siteToggles, siteKey: enabled};
      }
    }
    await _saveSources();
  }

  Future<void> recordHistory(HistoryEntry entry) async {
    history.removeWhere((h) => h.key == entry.key);
    history.insert(0, entry);
    if (history.length > 200) history = history.sublist(0, 200);
    await _saveHistory();
  }

  Future<void> toggleFavorite(String key) async {
    favorites.contains(key) ? favorites.remove(key) : favorites.add(key);
    await _saveHistory();
  }
}

extension<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
