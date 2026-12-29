import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import '../../host/host_runner_script.dart';
import '../../host/md5.dart' as host_md5;
import '../utils/http_client.dart' as cupo_http;
import 'catvod_dart_fallback.dart';

/// Thrown when a CatVodNode / CatPawOpen Node.js server aggregate bundle
/// (`index.js` / `index.js.md5` requiring Node core modules like `fs`/`net`/`http`)
/// cannot be started because no host `node` runtime is available on this platform.
class CatPawNodeRuntimeUnavailableException implements Exception {
  const CatPawNodeRuntimeUnavailableException([
    this.message = '该源为 CatVodNode / CatPawOpen Node.js 聚合服务包（index.js），当前设备缺少原生 Node.js 运行时；请在桌面端直接导入，或在服务器/NAS 部署该服务后导入其 HTTP /config 地址。',
  ]);

  final String message;

  @override
  String toString() => message;
}

typedef CatPawBundleStoppedCallback = void Function(
  String cacheKey,
  int instanceId,
);

/// Resolves the persistent per-bundle working directory (bundle JsonDB /
/// pan cookies live under cwd/root, so this must never be a temp dir).
typedef CatPawWorkDirResolver = Future<Directory> Function(
  String cacheKey,
  String bundleUrl,
);

/// Extra environment for the desktop Node process (action-channel port,
/// bundled CA certs, ...). Merged over the parent environment.
typedef CatPawEnvironmentResolver = Future<Map<String, String>> Function(
  String cacheKey,
  String bundleUrl,
  Directory workDir,
);

/// Restores the real (credential-bearing) bundle URL for a persisted,
/// userInfo-stripped [bundleUrl], or returns null to use it as-is.
/// The inverse direction (remembering a real URL into secure storage)
/// is [CatPawBundleUrlRememberer].
typedef CatPawBundleUrlResolver = Future<String?> Function(
  String cacheKey,
  String bundleUrl,
);

/// Persists a real credential-bearing bundle URL into secure storage,
/// keyed by [cacheKey] (which is computed from the stripped URL, so
/// stripped and real forms map to the same key).
typedef CatPawBundleUrlRememberer = Future<void> Function(
  String cacheKey,
  String realBundleUrl,
);

/// Called once per successfully booted bundle instance (pan credential
/// injection bridge). Errors are swallowed by the host: a bundle that
/// rejects injection must not fail the boot.
typedef CatPawBundleStartedCallback = Future<void> Function(
  String cacheKey,
  String bundleUrl,
  int port,
);

/// Everything an external launcher (Android :node process) needs to
/// boot a bundle the host has already downloaded and cached.
class CatPawExternalLaunchRequest {
  const CatPawExternalLaunchRequest({
    required this.bundleUrl,
    required this.cacheKey,
    required this.jsFile,
    required this.configFile,
    required this.workDir,
  });

  final String bundleUrl;
  final String cacheKey;
  final File jsFile;
  final File? configFile;

  /// Persistent data dir (cwd for the bundle; dart_port.txt /
  /// bundle_key.txt / CA certs are dropped here by the launcher).
  final Directory workDir;
}

/// Handle to a bundle running outside a Dart [Process] (Android).
class CatPawExternalBundleHandle {
  const CatPawExternalBundleHandle({
    required this.port,
    this.configJson,
    required this.onStop,
    this.isAliveCheck,
  });

  final int port;
  final String? configJson;
  final Future<void> Function() onStop;
  final bool Function()? isAliveCheck;

  bool get isAlive => isAliveCheck?.call() ?? true;

  Future<void> stop() => onStop();
}

/// Boots a bundle without a Dart [Process] (Android NodeService
/// channel). When set, it takes precedence over [nodeExecutableResolver]
/// style process spawning: Android has no `node` binary to spawn.
typedef CatPawExternalLauncher = Future<CatPawExternalBundleHandle> Function(
  CatPawExternalLaunchRequest request,
);

/// Manages persistent local CatVodNode / CatPawOpen `index.js` aggregate bundle
/// server processes (e.g. community `index.js.md5` + `index.js` + `index.config.js`
/// Fastify bundles), binding each bundle cleanly to an ephemeral loopback port
/// via injected `globalThis.catServerFactory` so multiple bundles never collide
/// on hardcoded ports (`8888` / `9988` / `9977`).
class CatPawBundleHost {
  CatPawBundleHost({
    cupo_http.HttpClient? httpClient,
    this.cacheRoot,
    this.startupTimeout = const Duration(seconds: 22),
    this.staleTempDirMaxAge = const Duration(hours: 2),
    this.nodeExecutableResolver,
    this.workDirResolver,
    this.externalLauncher,
    this.environmentResolver,
    this.bundleUrlResolver,
    this.bundleUrlRememberer,
    this.onBundleStarted,
  }) : _http = httpClient ?? cupo_http.HttpClient();

  /// Shared singleton used by default by [SubscriptionLoader] and
  /// [CatVodJsEngine] so importing a bundle and immediately browsing its sites
  /// reuses the exact same warm bundle server with zero double-booting.
  static final CatPawBundleHost shared = CatPawBundleHost();

  static const String kSiteApiFragmentPrefix = 'catpaw_api=';

  /// Dedicated prefix for ephemeral per-process runner working directories.
  /// Stale directory cleanup ONLY ever deletes directories with this prefix.
  static const String kTempDirPrefix = 'cupo_catpaw_';

  /// Active ephemeral temp directories across all [CatPawBundleHost] instances
  /// in the current Dart process, ensuring concurrent hosts never delete each
  /// other's live working directories.
  static final Set<String> _globalActiveTempDirs = <String>{};
  static int _tempDirSeq = 0;

  final cupo_http.HttpClient _http;

  /// Persistent root for the bundle download cache
  /// (`<cacheRoot>/cupox_catpaw_cache/<cacheKey>/`) and ephemeral
  /// runner temp dirs. The composition root injects
  /// `<appSupport>/only_yingshi`; null falls back to system temp
  /// (tests / default shared host), which the OS may purge.
  final Directory? cacheRoot;
  final Duration startupTimeout;
  final Duration staleTempDirMaxAge;
  final Future<String?> Function()? nodeExecutableResolver;

  /// Persistent per-bundle work dir; null keeps the legacy
  /// `<temp>/work` behaviour (bundle credentials then die with the
  /// process — only acceptable for tests).
  final CatPawWorkDirResolver? workDirResolver;

  /// Android :node launcher; when non-null, bundles boot through it
  /// instead of spawning a desktop `node` process.
  final CatPawExternalLauncher? externalLauncher;
  final CatPawEnvironmentResolver? environmentResolver;
  final CatPawBundleUrlResolver? bundleUrlResolver;
  final CatPawBundleUrlRememberer? bundleUrlRememberer;
  final CatPawBundleStartedCallback? onBundleStarted;

  final Map<String, _RunningCatPawBundle> _running = {};
  final Map<String, _InflightCatPawBoot> _starting = {};
  final Map<String, int> _keyGeneration = {};
  final Map<String, List<void Function()>> _cancelHooks = {};
  final List<CatPawBundleStoppedCallback> _stoppedListeners = [];

  int _globalGeneration = 0;
  int _nextInstanceId = 0;
  bool _didStartupCleanup = false;

  // ---------------------------------------------------------------------------
  // Static URL & Format Detection Helpers
  // ---------------------------------------------------------------------------

  /// Returns `true` when [rawUrl] points to a `.js.md5` / `.mjs.md5` manifest
  /// (standard CatVodNode / CatPawOpen community distribution convention).
  static bool isJsMd5Url(String rawUrl) {
    final clean = rawUrl.trim().split('#').first.split('?').first.toLowerCase();
    return clean.endsWith('.js.md5') || clean.endsWith('.mjs.md5');
  }

  /// Strips the trailing `.md5` from a `*.js.md5` URL while preserving scheme,
  /// Basic Auth `userInfo`, host, port, and query parameters.
  static String stripMd5Suffix(String md5Url) {
    final trimmed = md5Url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null) {
      return trimmed.replaceFirst(RegExp(r'\.md5$', caseSensitive: false), '');
    }
    final newPath = uri.path.replaceFirst(
      RegExp(r'\.md5$', caseSensitive: false),
      '',
    );
    return uri.replace(path: newPath).toString();
  }

  /// Derives the sibling `index.config.js` URL in the same directory as [jsUrl],
  /// preserving Basic Auth `userInfo` when present.
  static String siblingConfigJsUrl(String jsUrl) {
    final uri = Uri.tryParse(jsUrl.trim());
    if (uri == null) return '';
    final segs = List<String>.from(uri.pathSegments);
    if (segs.isEmpty) {
      segs.add('index.config.js');
    } else {
      segs[segs.length - 1] = 'index.config.js';
    }
    return uri
        .replace(pathSegments: segs, query: null, fragment: null)
        .toString();
  }

  /// Returns `true` when [rawUrl] uses a conventional aggregate bundle entry
  /// filename (`index.js`, `index.mjs`, `bundle.js`, `server.js`).
  static bool isLikelyBundleEntryFilename(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.pathSegments.isEmpty) return false;
    final last = uri.pathSegments.last.toLowerCase();
    return last == 'index.js' ||
        last == 'index.mjs' ||
        last == 'bundle.js' ||
        last == 'server.js';
  }

  /// Encodes a spider route inside a CatPawNode bundle into a portable
  /// `SiteConfig.apiUrl` (`<bundleJsUrl>#catpaw_api=<spiderPath>`).
  /// userInfo credentials are stripped: apiUrl is persisted in
  /// plaintext shared_preferences, so the real URL lives only in
  /// secure storage and is restored by the host at download time
  /// (cacheKey is identical for stripped and real forms).
  static String buildBundleSiteUrl(String bundleUrl, String spiderPath) {
    final base = cupo_http.HttpClient.stripUserInfoForDisplay(
      bundleUrl.trim().split('#').first,
    );
    final normalizedPath = spiderPath.startsWith('/')
        ? spiderPath.trim()
        : '/${spiderPath.trim()}';
    return '$base#$kSiteApiFragmentPrefix$normalizedPath';
  }

  /// Returns `true` when [apiUrl] addresses a spider hosted inside a CatPawNode
  /// aggregate bundle (`...#catpaw_api=/spider/...`).
  static bool isCatPawBundleSiteUrl(String apiUrl) =>
      apiUrl.contains('#$kSiteApiFragmentPrefix');

  /// Parses `<bundleJsUrl>#catpaw_api=<spiderPath>` into its components.
  static ({String bundleUrl, String spiderPath})? parseBundleSiteUrl(
    String apiUrl,
  ) {
    final marker = '#$kSiteApiFragmentPrefix';
    final idx = apiUrl.indexOf(marker);
    if (idx < 0) return null;
    final bundleUrl = apiUrl.substring(0, idx).trim();
    final spiderPath = apiUrl.substring(idx + marker.length).trim();
    if (bundleUrl.isEmpty || spiderPath.isEmpty) return null;
    return (
      bundleUrl: bundleUrl,
      spiderPath: spiderPath.startsWith('/') ? spiderPath : '/$spiderPath',
    );
  }

  /// Deterministic cache key for [bundleUrl] (credentials & fragment stripped).
  static String bundleCacheKey(String bundleUrl) => _bundleCacheKey(bundleUrl);

  /// Heuristic detecting whether [source] is a CatVodNode / CatPawOpen
  /// multi-site CJS server bundle (`module.exports = { start, stop }` / Fastify)
  /// rather than a single CatVodOpen spider script.
  static bool looksLikeCatPawNodeBundle(String source) {
    if (source.isEmpty) return false;
    if (source.contains('catServerFactory')) return true;
    final hasStartExport =
        source.contains('0&&(module.exports={start') ||
        source.contains('exports.start') ||
        source.contains("module['exports']") ||
        (source.contains('module.exports') &&
            (source.contains('start:') ||
                source.contains('start,') ||
                source.contains('function start')));
    if (!hasStartExport) return false;
    if (source.contains('/spider/') ||
        source.contains('/config') ||
        source.contains('fastify') ||
        source.contains('createServer') ||
        source.length > 200000) {
      return true;
    }
    return false;
  }

  // ---------------------------------------------------------------------------
  // Runtime Inspection & Listener APIs
  // ---------------------------------------------------------------------------

  /// Returns `true` when bundles can boot on this platform: either an
  /// external launcher (Android :node process) or a locatable `node`
  /// executable (desktop). iOS has neither and fails fast.
  Future<bool> hasNodeRuntime() async =>
      externalLauncher != null || (await _resolveNodeBin()) != null;

  /// Current loopback port of the running bundle for [bundleUrl], or
  /// null when not running. Always read fresh — ports change across
  /// restarts and must never be cached by callers (config center).
  int? runningPort(String bundleUrl) {
    final running = _running[_bundleCacheKey(bundleUrl)];
    if (running == null || !running.isAlive) return null;
    return running.port;
  }

  /// Boots (or reuses) the bundle and returns its current port.
  Future<int> ensureBundlePort(String bundleUrl) async {
    final running = await _ensureBundleRunning(bundleUrl);
    return running.port;
  }

  /// Snapshot of cache keys currently running or starting on this host.
  Set<String> get activeBundleKeys => {..._running.keys, ..._starting.keys};

  /// Returns the unique [instanceId] of the currently alive process for
  /// [bundleUrl], or `null` when not running.
  int? getRunningInstanceId(String bundleUrl) {
    final running = _running[_bundleCacheKey(bundleUrl)];
    if (running == null || !running.isAlive) return null;
    return running.instanceId;
  }

  /// Ensures [bundleUrl] has a live Node process and returns its unique
  /// [instanceId].
  Future<int> ensureBundleInstanceId(String bundleUrl) async {
    final running = await _ensureBundleRunning(bundleUrl);
    return running.instanceId;
  }

  void addOnBundleStoppedListener(CatPawBundleStoppedCallback listener) {
    if (!_stoppedListeners.contains(listener)) {
      _stoppedListeners.add(listener);
    }
  }

  void removeOnBundleStoppedListener(CatPawBundleStoppedCallback listener) {
    _stoppedListeners.remove(listener);
  }

  void _notifyBundleStopped(String cacheKey, int instanceId) {
    for (final listener in List<CatPawBundleStoppedCallback>.from(
      _stoppedListeners,
    )) {
      try {
        listener(cacheKey, instanceId);
      } catch (_) {}
    }
  }

  @visibleForTesting
  int? debugProcessPid(String bundleUrl) {
    final running = _running[_bundleCacheKey(bundleUrl)];
    if (running == null || !running.isAlive) return null;
    return running.process?.pid;
  }

  @visibleForTesting
  int? debugInstanceId(String bundleUrl) => getRunningInstanceId(bundleUrl);

  @visibleForTesting
  String? debugTempDirPath(String bundleUrl) =>
      _running[_bundleCacheKey(bundleUrl)]?.tempDir.path;

  // ---------------------------------------------------------------------------
  // Bundle Lifecycle & Loopback HTTP RPC
  // ---------------------------------------------------------------------------

  /// Boots (or reuses) the CatPawNode bundle at [bundleUrl] and fetches its
  /// live `/config` JSON payload (containing `video.sites` and optional `lives`).
  Future<String> fetchConfigJson(
    String bundleUrl, {
    String? expectedMd5,
    String? prefetchedJsSource,
    bool forceRefresh = false,
  }) async {
    final running = await _ensureBundleRunning(
      bundleUrl,
      expectedMd5: expectedMd5,
      prefetchedJsSource: prefetchedJsSource,
      forceRefresh: forceRefresh,
    );
    if (!forceRefresh &&
        running.cachedConfigJson != null &&
        running.cachedConfigJson!.isNotEmpty) {
      return running.cachedConfigJson!;
    }
    final res = await _loopbackRequest(
      port: running.port,
      method: 'GET',
      path: '/config',
      timeout: const Duration(seconds: 15),
    );
    if (res.statusCode < 200 || res.statusCode >= 300 || res.body.isEmpty) {
      throw StateError(
        'CatPawNode /config failed (HTTP ${res.statusCode}): ${res.body.length > 160 ? res.body.substring(0, 160) : res.body}',
      );
    }
    running.cachedConfigJson = res.body;
    return res.body;
  }

  /// Invokes a CatPawNode spider endpoint (`POST <spiderPath>/<action>`) on the
  /// running loopback server for [bundleUrl].
  Future<dynamic> callSpider({
    required String bundleUrl,
    required String spiderPath,
    required String action,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final running = await _ensureBundleRunning(bundleUrl);
    final cleanPrefix = spiderPath.endsWith('/')
        ? spiderPath.substring(0, spiderPath.length - 1)
        : spiderPath;
    final cleanAction = action.startsWith('/') ? action.substring(1) : action;
    final fullPath = '$cleanPrefix/$cleanAction';

    final ({int statusCode, String body}) res;
    try {
      res = await _loopbackRequest(
        port: running.port,
        method: 'POST',
        path: fullPath,
        jsonBody: body ?? const <String, dynamic>{},
        timeout: timeout,
      );
    } on SocketException {
      await _evictDeadBundleIfNeeded(bundleUrl, running);
      rethrow;
    } on HttpException {
      await _evictDeadBundleIfNeeded(bundleUrl, running);
      rethrow;
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError(
        'CatPawNode $fullPath failed (HTTP ${res.statusCode}): ${res.body.length > 200 ? res.body.substring(0, 200) : res.body}',
      );
    }
    final trimmed = res.body.trim();
    if (trimmed.isEmpty) return const <String, dynamic>{};
    try {
      return jsonDecode(trimmed);
    } catch (_) {
      return trimmed;
    }
  }

  Future<void> _evictDeadBundleIfNeeded(
    String bundleUrl,
    _RunningCatPawBundle handle,
  ) async {
    final key = _bundleCacheKey(bundleUrl);
    if (_running[key] == handle && !handle.isAlive) {
      _running.remove(key);
      await handle.stop();
      _releaseAndDeleteTempDir(handle.tempDir);
      _notifyBundleStopped(key, handle.instanceId);
    }
  }

  /// Resolves relative `/proxy/...` or `js2p://_WEB_/...` playback URLs
  /// returned by a CatPawNode bundle to the active loopback server origin.
  String resolveLocalPlayUrl(String bundleUrl, String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    final key = _bundleCacheKey(bundleUrl);
    final running = _running[key];
    if (running == null || !running.isAlive) return trimmed;
    final origin = 'http://127.0.0.1:${running.port}';
    if (trimmed.startsWith('js2p://_WEB_/')) {
      return '$origin/${trimmed.substring('js2p://_WEB_/'.length)}';
    }
    if (trimmed.startsWith('/')) {
      return '$origin$trimmed';
    }
    return trimmed;
  }

  /// Ensures the CatPawNode bundle at [bundleUrl] is cached locally and its
  /// persistent Node.js server process is listening on a loopback port.
  Future<_RunningCatPawBundle> _ensureBundleRunning(
    String bundleUrl, {
    String? expectedMd5,
    String? prefetchedJsSource,
    bool forceRefresh = false,
  }) async {
    final key = _bundleCacheKey(bundleUrl);
    final cleanExpectedMd5 = (expectedMd5 ?? '').trim().toLowerCase();
    final incomingSha256 = prefetchedJsSource != null
        ? CatVodCrypto.sha256Hex(prefetchedJsSource)
        : '';

    final existing = _running[key];
    if (existing != null && existing.isAlive && !forceRefresh) {
      final md5Matches =
          cleanExpectedMd5.isEmpty || existing.md5 == cleanExpectedMd5;
      final contentMatches =
          incomingSha256.isEmpty || existing.contentSha256 == incomingSha256;
      if (md5Matches && contentMatches) {
        return existing;
      }
    }

    if (existing != null) {
      _running.remove(key);
      await existing.stop();
      await _releaseAndDeleteTempDir(existing.tempDir);
      _notifyBundleStopped(key, existing.instanceId);
    }

    final inflight = _starting[key];
    if (inflight != null) {
      final md5Matches =
          !forceRefresh &&
          (cleanExpectedMd5.isEmpty ||
              inflight.expectedMd5 == cleanExpectedMd5);
      final contentMatches =
          !forceRefresh &&
          (incomingSha256.isEmpty || inflight.contentSha256 == incomingSha256);
      if (md5Matches && contentMatches) {
        return inflight.future;
      }
      // Cancel stale in-flight boot before starting with updated source/md5.
      await stopBundle(key);
    }

    final startGlobalGen = _globalGeneration;
    final startKeyGen = (_keyGeneration[key] ?? 0) + 1;
    _keyGeneration[key] = startKeyGen;

    bool isCancelled() =>
        _globalGeneration != startGlobalGen ||
        (_keyGeneration[key] ?? 0) != startKeyGen;

    final bootFuture = _bootBundle(
      bundleUrl,
      cacheKey: key,
      expectedMd5: cleanExpectedMd5,
      prefetchedJsSource: prefetchedJsSource,
      forceRefresh: forceRefresh,
      isCancelled: isCancelled,
    );
    final entry = _InflightCatPawBoot(
      future: bootFuture,
      expectedMd5: cleanExpectedMd5,
      contentSha256: incomingSha256,
    );
    _starting[key] = entry;
    try {
      final started = await bootFuture;
      if (isCancelled()) {
        await started.stop();
        await _releaseAndDeleteTempDir(started.tempDir);
        throw StateError('CatPawNode 启动已取消');
      }
      _running[key] = started;
      final startedCallback = onBundleStarted;
      if (startedCallback != null) {
        try {
          await startedCallback(
            key,
            bundleUrl,
            started.port,
          ).timeout(const Duration(seconds: 10));
        } catch (_) {
          // Pan-credential injection is best-effort; never fail a boot.
        }
      }
      return started;
    } finally {
      if (identical(_starting[key], entry)) {
        _starting.remove(key);
      }
    }
  }

  /// Stops a running or in-flight starting bundle identified by either its
  /// [urlOrKey] (`bundleUrl` or cache key `bundle_...`) and cleans up its
  /// temporary working directory.
  Future<void> stopBundle(String urlOrKey) async {
    final key =
        (_running.containsKey(urlOrKey) ||
            _starting.containsKey(urlOrKey) ||
            _keyGeneration.containsKey(urlOrKey))
        ? urlOrKey
        : _bundleCacheKey(urlOrKey);

    _keyGeneration[key] = (_keyGeneration[key] ?? 0) + 1;
    final hooks = _cancelHooks.remove(key);
    if (hooks != null) {
      for (final fn in hooks) {
        try {
          fn();
        } catch (_) {}
      }
    }

    final inflight = _starting.remove(key);
    final running = _running.remove(key);
    if (running != null) {
      await running.stop();
      await _releaseAndDeleteTempDir(running.tempDir);
      _notifyBundleStopped(key, running.instanceId);
    }

    if (inflight != null) {
      try {
        final started = await inflight.future;
        await started.stop();
        await _releaseAndDeleteTempDir(started.tempDir);
        _notifyBundleStopped(key, started.instanceId);
      } catch (_) {
        // Expected when mid-boot cancellation aborts startup.
      }
    }
  }

  /// Stops every running AND in-flight starting bundle process managed by this
  /// host, deletes their ephemeral temp directories, and prunes any stale
  /// `cupo_catpaw_*` directories left by prior crashed runs.
  Future<void> disposeAll() async {
    _globalGeneration++;
    final allHooks = _cancelHooks.values.expand((e) => e).toList();
    _cancelHooks.clear();
    for (final fn in allHooks) {
      try {
        fn();
      } catch (_) {}
    }

    final runningEntries = _running.entries.toList();
    _running.clear();
    final inflightEntries = _starting.entries.toList();

    for (final entry in runningEntries) {
      entry.value.killNow();
    }
    for (final entry in runningEntries) {
      await entry.value.waitForExit();
      await _releaseAndDeleteTempDir(entry.value.tempDir);
      _notifyBundleStopped(entry.key, entry.value.instanceId);
    }

    for (final entry in inflightEntries) {
      try {
        final started = await entry.value.future;
        await started.stop();
        await _releaseAndDeleteTempDir(started.tempDir);
        _notifyBundleStopped(entry.key, started.instanceId);
      } catch (_) {
        // Expected when mid-boot cancellation aborts startup.
      }
    }

    await cleanupStaleTempDirs();
  }

  Future<void> dispose() => disposeAll();

  /// Safely deletes expired ephemeral directories matching [kTempDirPrefix]
  /// (`cupo_catpaw_*`) under [cacheRoot] (or `Directory.systemTemp`), strictly
  /// skipping unrelated directories and any currently active directories.
  Future<int> cleanupStaleTempDirs({Duration? maxAge}) async {
    final base = _tempBaseDir;
    if (!base.existsSync()) return 0;
    final effectiveMaxAge = maxAge ?? staleTempDirMaxAge;
    final cutoff = DateTime.now().subtract(effectiveMaxAge);
    var removedCount = 0;
    try {
      final entities = base.listSync(followLinks: false);
      for (final entity in entities) {
        if (entity is! Directory) continue;
        final name = _basename(entity.path);
        if (!name.startsWith(kTempDirPrefix)) continue;
        final norm = _normalizePath(entity.path);
        if (_globalActiveTempDirs.contains(norm)) continue;
        try {
          final stat = entity.statSync();
          if (effectiveMaxAge > Duration.zero &&
              stat.modified.isAfter(cutoff)) {
            continue;
          }
          await entity.delete(recursive: true);
          removedCount++;
        } catch (_) {
          // Best-effort cleanup; ignore locked/in-use directories.
        }
      }
    } catch (_) {
      // Ignore permission errors listing system temp.
    }
    return removedCount;
  }

  // ---------------------------------------------------------------------------
  // Internal Download, Cache & Node Runner Implementation
  // ---------------------------------------------------------------------------

  Directory get _tempBaseDir => cacheRoot ?? Directory.systemTemp;

  static String _basename(String p) {
    final parts = p.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).toList();
    return parts.isEmpty ? '' : parts.last;
  }

  static String _normalizePath(String p) =>
      p.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');

  Directory _allocateTempDir(String cacheKey) {
    final base = _tempBaseDir;
    if (!base.existsSync()) {
      base.createSync(recursive: true);
    }
    final dirName = '$kTempDirPrefix${cacheKey}_${pid}_${++_tempDirSeq}';
    final dir = Directory('${base.path}${Platform.pathSeparator}$dirName');
    _globalActiveTempDirs.add(_normalizePath(dir.path));
    return dir;
  }

  Future<void> _releaseAndDeleteTempDir(Directory dir) async {
    _globalActiveTempDirs.remove(_normalizePath(dir.path));
    try {
      if (dir.existsSync()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {
      // Retry once briefly for Windows handle release latency.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      try {
        if (dir.existsSync()) {
          await dir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  static String _bundleCacheKey(String bundleUrl) {
    final clean = cupo_http.HttpClient.stripUserInfoForDisplay(
      bundleUrl.trim().split('#').first,
    );
    var hash = 0x811c9dc5;
    for (final b in utf8.encode(clean)) {
      hash ^= b;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return 'bundle_${hash.toRadixString(16).padLeft(8, '0')}_${clean.length}';
  }

  Future<Directory> _ensureCacheDir(String cacheKey) async {
    final base = Directory(
      '${_tempBaseDir.path}${Platform.pathSeparator}cupox_catpaw_cache',
    );
    final dir = Directory('${base.path}${Platform.pathSeparator}$cacheKey');
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<({File jsFile, File? configFile, String md5, String contentSha256})>
  _prepareBundleFiles(
    String bundleUrl, {
    required String cacheKey,
    String? expectedMd5,
    String? prefetchedJsSource,
    bool forceRefresh = false,
  }) async {
    final dir = await _ensureCacheDir(cacheKey);
    final jsFile = File('${dir.path}${Platform.pathSeparator}index.js');
    final cfgFile = File('${dir.path}${Platform.pathSeparator}index.config.js');
    final md5File = File('${dir.path}${Platform.pathSeparator}bundle.md5');
    final shaFile = File('${dir.path}${Platform.pathSeparator}bundle.sha256');

    final cleanExpectedMd5 = (expectedMd5 ?? '').trim().toLowerCase();
    final cachedMd5 = md5File.existsSync()
        ? md5File.readAsStringSync().trim().toLowerCase()
        : '';

    // Credential-bearing bundle URLs are never persisted in plaintext:
    // SiteConfig/subscription storage holds the userInfo-stripped form.
    // Remember a real URL into secure storage when we see one, and
    // restore it here when only the stripped form survived a restart.
    // cacheKey is derived from the stripped URL, so both forms agree.
    var effectiveBundleUrl = bundleUrl;
    final bundleUri = Uri.tryParse(bundleUrl.trim());
    if (bundleUri != null && bundleUri.userInfo.isNotEmpty) {
      try {
        await bundleUrlRememberer?.call(cacheKey, bundleUrl.trim());
      } catch (_) {}
    } else if (bundleUrlResolver != null) {
      try {
        final restored = await bundleUrlResolver!(cacheKey, bundleUrl);
        if (restored != null && restored.trim().isNotEmpty) {
          effectiveBundleUrl = restored.trim();
        }
      } catch (_) {}
    }

    // Local package: reuse the cached copy when the installed file
    // is unchanged (length+mtime marker), so switching back to a
    // local source does not re-copy/re-hash 13MB+ every time. An
    // updated package changes mtime and re-copies.
    final metaFile = File('${dir.path}${Platform.pathSeparator}bundle.filemeta');
    String localMeta = '';
    if (bundleUrl.startsWith('file://')) {
      try {
        final src = File(Uri.parse(bundleUrl).toFilePath());
        final stat = src.statSync();
        localMeta = '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
      } catch (_) {}
    }
    final cachedMeta = metaFile.existsSync()
        ? metaFile.readAsStringSync().trim()
        : '';
    var canReuseCache =
        !forceRefresh &&
        prefetchedJsSource == null &&
        jsFile.existsSync() &&
        jsFile.lengthSync() > 0 &&
        (bundleUrl.startsWith('file://')
            ? localMeta.isNotEmpty && localMeta == cachedMeta
            : (cleanExpectedMd5.isEmpty || cleanExpectedMd5 == cachedMd5));
    if (canReuseCache && _isVerifiableMd5(cleanExpectedMd5)) {
      // A matching bundle.md5 marker is not proof the cached bytes are
      // intact (partial write / tampering): verify before reuse, and
      // fall through to a re-download on mismatch. Exception: a
      // resolved remote-shell cache holds the REAL bundle (verified
      // against its own declared md5 when cached), whose bytes
      // legitimately differ from the shell md5 marker.
      final cachedLen = jsFile.lengthSync();
      if (cachedLen <= 128 * 1024) {
        final actual = host_md5.md5Hex(await jsFile.readAsBytes());
        if (actual != cleanExpectedMd5) canReuseCache = false;
      }
    }

    String contentSha256;
    if (!canReuseCache && bundleUrl.startsWith('file://')) {
      // Direct file copy: no 13MB String decode/encode round-trip.
      final srcPath = Uri.parse(effectiveBundleUrl).toFilePath();
      final src = File(srcPath);
      if (!src.existsSync() || src.lengthSync() == 0) {
        throw StateError('本地包文件不存在或为空，请重新导入本地包');
      }
      await src.copy(jsFile.path);
      final cfgSrc = File(
        '${src.parent.path}${Platform.pathSeparator}index.config.js',
      );
      if (cfgSrc.existsSync() && cfgSrc.lengthSync() > 0) {
        await cfgSrc.copy(cfgFile.path);
      } else if (cfgFile.existsSync()) {
        // Updated package dropped its config: a stale cached config
        // must not initialise the new bundle's db.
        await cfgFile.delete();
      }
      contentSha256 = 'file:$localMeta';
      await shaFile.writeAsString(contentSha256);
      if (localMeta.isNotEmpty) await metaFile.writeAsString(localMeta);
      if (md5File.existsSync()) await md5File.delete();
    } else if (!canReuseCache) {
      final jsText =
          prefetchedJsSource ??
          (effectiveBundleUrl.startsWith('file://')
              ? await File(Uri.parse(effectiveBundleUrl).toFilePath())
                    .readAsString()
              : await _downloadLargeText(
                  effectiveBundleUrl,
                  timeout: const Duration(seconds: 60),
                ));
      if (jsText.trim().isEmpty) {
        throw StateError('下载的聚合包 index.js 内容为空');
      }
      // Strict MD5 verification: the .js.md5 manifest is the only
      // integrity anchor a user-imported bundle offers. A mismatch
      // means the payload is not what the entry declared (mirror
      // swap, truncated download, guide-shell retarget) — refuse to
      // cache or run it instead of silently executing other code.
      if (_isVerifiableMd5(cleanExpectedMd5)) {
        final actual = host_md5.md5Hex(utf8.encode(jsText));
        if (actual != cleanExpectedMd5) {
          throw StateError(
            '聚合包 MD5 校验失败，已拒绝保存与运行'
            '（声明 $cleanExpectedMd5，实际 $actual）。'
            '请确认订阅地址可信，或稍后重试。',
          );
        }
      }
      // Remote-shell bundles (measured 9280: 14KB shell that pulls
      // the real index.js at every start): resolve the real code
      // NOW, verify its declared md5, and cache THAT as index.js.
      // Offline/被墙 restarts then boot from cache instead of dying
      // on the shell's remote fetch. Any failure keeps the shell.
      final realJs = await _resolveRemoteShell(jsText);
      final effectiveJs = realJs ?? jsText;
      contentSha256 = CatVodCrypto.sha256Hex(effectiveJs);
      await jsFile.writeAsString(effectiveJs);
      await shaFile.writeAsString(contentSha256);

      // Best-effort fetch of sibling `index.config.js` (optional in some bundles).
      final cfgUrl = siblingConfigJsUrl(effectiveBundleUrl);
      if (cfgUrl.isNotEmpty) {
        try {
          final cfgText = cfgUrl.startsWith('file://')
              ? await File(Uri.parse(cfgUrl).toFilePath()).readAsString()
              : await _http.getText(
                  cfgUrl,
                  receiveTimeout: const Duration(seconds: 10),
                );
          if (cfgText.trim().isNotEmpty &&
              !cfgText.trimLeft().toLowerCase().startsWith('<!doctype html') &&
              !cfgText.trimLeft().toLowerCase().startsWith('<html')) {
            await cfgFile.writeAsString(cfgText);
          } else if (cfgFile.existsSync()) {
            await cfgFile.delete();
          }
        } catch (_) {
          // Optional sibling config; ignore 404/network errors cleanly.
        }
      }

      if (cleanExpectedMd5.isNotEmpty) {
        await md5File.writeAsString(cleanExpectedMd5);
      }
    } else {
      final cachedSha = shaFile.existsSync()
          ? shaFile.readAsStringSync().trim()
          : '';
      contentSha256 = cachedSha.isNotEmpty
          ? cachedSha
          : CatVodCrypto.sha256Hex(await jsFile.readAsString());
    }

    return (
      jsFile: jsFile,
      configFile: cfgFile.existsSync() && cfgFile.lengthSync() > 0
          ? cfgFile
          : null,
      md5: cleanExpectedMd5.isNotEmpty ? cleanExpectedMd5 : cachedMd5,
      contentSha256: contentSha256,
    );
  }

  /// Parses a remote-shell bundle's declared remote config:
  /// `CONFIG_URL = '...'` plus a FALLBACK `{url, md5}` literal.
  /// Returns null for normal (self-contained) bundles.
  @visibleForTesting
  static ({String configUrl, String fallbackUrl, String fallbackMd5})?
  parseRemoteShell(String jsText) {
    if (jsText.length > 128 * 1024) return null;
    final config = RegExp(r"CONFIG_URL\s*=\s*['\x22](https?://[^\s'\x22]+)['\x22]")
        .firstMatch(jsText);
    final url = RegExp(r"url\s*:\s*['\x22](https?://[^\s'\x22]+)['\x22]")
        .firstMatch(jsText);
    final md5 = RegExp(r"md5\s*:\s*['\x22]([0-9a-fA-F]{32})['\x22]")
        .firstMatch(jsText);
    if (config == null && (url == null || md5 == null)) return null;
    return (
      configUrl: config?.group(1) ?? '',
      fallbackUrl: url?.group(1) ?? '',
      fallbackMd5: (md5?.group(1) ?? '').toLowerCase(),
    );
  }

  Future<String?> _resolveRemoteShell(String jsText) async {
    final shell = parseRemoteShell(jsText);
    if (shell == null) return null;
    var remoteUrl = shell.fallbackUrl;
    var remoteMd5 = shell.fallbackMd5;
    if (shell.configUrl.isNotEmpty) {
      try {
        final cfgText = await _http.getText(
          shell.configUrl,
          receiveTimeout: const Duration(seconds: 10),
        );
        final decoded = jsonDecode(cfgText);
        final node = decoded is Map
            ? (decoded['catpaw'] is Map ? decoded['catpaw'] : decoded)
            : null;
        if (node is Map) {
          final u = (node['url'] ?? '').toString().trim();
          final m = (node['md5'] ?? '').toString().trim().toLowerCase();
          if (u.startsWith('http') && _isVerifiableMd5(m)) {
            remoteUrl = u;
            remoteMd5 = m;
          }
        }
      } catch (_) {
        // Config unreachable: fall through to the shell's FALLBACK.
      }
    }
    if (remoteUrl.isEmpty || !_isVerifiableMd5(remoteMd5)) return null;
    try {
      final real = await _downloadLargeText(
        remoteUrl,
        timeout: const Duration(seconds: 90),
      );
      if (real.trim().isEmpty) return null;
      if (host_md5.md5Hex(utf8.encode(real)) != remoteMd5) return null;
      return real;
    } catch (_) {
      return null;
    }
  }

  /// Only a full 32-hex MD5 is verifiable; shorter/longer manifest
  /// values seen in the wild are treated as opaque version markers.
  static bool _isVerifiableMd5(String md5) =>
      RegExp(r'^[0-9a-f]{32}$').hasMatch(md5);

  Future<String> _downloadLargeText(
    String url, {
    required Duration timeout,
  }) async {
    try {
      final text = await _http.getText(url, receiveTimeout: timeout);
      if (text.trim().isNotEmpty) return text;
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('401') || msg.contains('403')) rethrow;
      // Retry via DoH direct bypass for domestic hosts behind Clash TUN.
      return _http.getTextWithDohBypass(
        url,
        receiveTimeout: timeout,
        forceBypass: true,
      );
    }
    return '';
  }

  Future<String?> _resolveNodeBin() async {
    if (nodeExecutableResolver != null) {
      return nodeExecutableResolver!();
    }
    return findNodeExecutable();
  }

  Future<_RunningCatPawBundle> _bootBundle(
    String bundleUrl, {
    required String cacheKey,
    required bool Function() isCancelled,
    String? expectedMd5,
    String? prefetchedJsSource,
    bool forceRefresh = false,
  }) async {
    if (!_didStartupCleanup) {
      _didStartupCleanup = true;
      await cleanupStaleTempDirs();
    }

    if (isCancelled()) {
      throw StateError('CatPawNode 启动已取消');
    }

    // Android boots through the external launcher (:node process);
    // only the desktop path needs a `node` binary. Check before the
    // (potentially 10MB+) download so iOS fails fast.
    String? nodeBin;
    if (externalLauncher == null) {
      nodeBin = await _resolveNodeBin();
      if (nodeBin == null) {
        throw const CatPawNodeRuntimeUnavailableException();
      }
    }

    final prepared = await _prepareBundleFiles(
      bundleUrl,
      cacheKey: cacheKey,
      expectedMd5: expectedMd5,
      prefetchedJsSource: prefetchedJsSource,
      forceRefresh: forceRefresh,
    );

    if (isCancelled()) {
      throw StateError('CatPawNode 启动已取消');
    }

    final tempDir = _allocateTempDir(cacheKey);
    // Persistent work dir: bundle JsonDB / pan cookies live under
    // cwd/root. The temp dir now holds only the runner script and is
    // the only thing stop/dispose ever deletes.
    final workDir = workDirResolver != null
        ? await workDirResolver!(cacheKey, bundleUrl)
        : Directory('${tempDir.path}${Platform.pathSeparator}work');
    await workDir.create(recursive: true);
    await tempDir.create(recursive: true);

    if (externalLauncher != null) {
      return _bootExternal(
        bundleUrl,
        cacheKey: cacheKey,
        prepared: prepared,
        tempDir: tempDir,
        workDir: workDir,
        isCancelled: isCancelled,
      );
    }

    final runnerFile = File(
      '${tempDir.path}${Platform.pathSeparator}cupo_catpaw_runner.js',
    );
    await runnerFile.writeAsString(kHostRunnerScript);

    if (isCancelled()) {
      await _releaseAndDeleteTempDir(tempDir);
      throw StateError('CatPawNode 启动已取消');
    }

    final extraEnv = environmentResolver != null
        ? await environmentResolver!(cacheKey, bundleUrl, workDir)
        : const <String, String>{};
    final proc = await Process.start(
      nodeBin!,
      [
        runnerFile.path,
        prepared.jsFile.path,
        prepared.configFile?.path ?? '',
        workDir.path,
      ],
      workingDirectory: workDir.path,
      runInShell: false,
      environment: {
        ...extraEnv,
        'ONLY_BUNDLE_KEY': cacheKey,
        'ONLY_DATA_DIR': workDir.path,
        // Runner exits on stdin EOF so a dead parent never orphans
        // Node; Android must not set this (stdin is not a Dart pipe).
        'ONLY_STDIN_SHUTDOWN': '1',
      },
    );

    final readyCompleter = Completer<({int port, String? configJson})>();
    final stderrTail = <String>[];
    var alive = true;

    void cancelRunningProc() {
      alive = false;
      try {
        proc.stdin.close();
      } catch (_) {}
      try {
        proc.kill();
      } catch (_) {}
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(StateError('CatPawNode 启动已取消'));
      }
    }

    final hooks = _cancelHooks.putIfAbsent(keyOrFallback(cacheKey), () => []);
    hooks.add(cancelRunningProc);

    if (isCancelled()) {
      hooks.remove(cancelRunningProc);
      cancelRunningProc();
      try {
        await proc.exitCode.timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      await _releaseAndDeleteTempDir(tempDir);
      throw StateError('CatPawNode 启动已取消');
    }

    proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          (line) {
            const prefix = '__CUPO_CATPAW_READY__';
            const errPrefix = '__CUPO_CATPAW_ERROR__';
            if (line.startsWith(prefix)) {
              try {
                final payload = jsonDecode(
                  line.substring(prefix.length),
                ) as Map<String, dynamic>;
                final port = (payload['port'] as num?)?.toInt() ?? 0;
                final cfg = payload['configJson'] as String?;
                if (port > 0 && !readyCompleter.isCompleted) {
                  readyCompleter.complete((port: port, configJson: cfg));
                }
              } catch (e) {
                if (!readyCompleter.isCompleted) {
                  readyCompleter.completeError(
                    StateError('CatPawNode handshake decode error: $e'),
                  );
                }
              }
            } else if (line.startsWith(errPrefix)) {
              final errMsg = line.substring(errPrefix.length).trim();
              if (!readyCompleter.isCompleted) {
                readyCompleter.completeError(
                  StateError(
                    'CatPawNode 启动失败: ${cupo_http.HttpClient.redactCredentialsInText(errMsg)}',
                  ),
                );
              }
            }
          },
          onDone: () {
            alive = false;
            if (!readyCompleter.isCompleted) {
              readyCompleter.completeError(
                StateError(
                  'CatPawNode 进程提前退出: ${cupo_http.HttpClient.redactCredentialsInText(stderrTail.join(' | '))}',
                ),
              );
            }
          },
        );

    proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          if (line.trim().isEmpty) return;
          stderrTail.add(line.trim());
          // Full-stack runner errors need more than 8 lines of tail.
          if (stderrTail.length > 30) stderrTail.removeAt(0);
        });

    try {
      final ready = await readyCompleter.future.timeout(startupTimeout);
      hooks.remove(cancelRunningProc);
      if (isCancelled()) {
        cancelRunningProc();
        try {
          await proc.exitCode.timeout(const Duration(milliseconds: 500));
        } catch (_) {}
        await _releaseAndDeleteTempDir(tempDir);
        throw StateError('CatPawNode 启动已取消');
      }

      final instanceId = ++_nextInstanceId;
      final handle = _RunningCatPawBundle(
        instanceId: instanceId,
        bundleUrl: bundleUrl,
        port: ready.port,
        md5: prepared.md5,
        contentSha256: prepared.contentSha256,
        process: proc,
        tempDir: tempDir,
        workDir: workDir,
        isAliveGetter: () => alive,
        cachedConfigJson: ready.configJson,
      );
      unawaited(
        proc.exitCode.then((_) async {
          alive = false;
          if (_running[cacheKey] == handle) {
            _running.remove(cacheKey);
            await _releaseAndDeleteTempDir(tempDir);
            _notifyBundleStopped(cacheKey, instanceId);
          }
        }),
      );
      return handle;
    } catch (e) {
      hooks.remove(cancelRunningProc);
      debugPrint(
        '[CatPawBundleHost] boot failed for '
        '${cupo_http.HttpClient.maskUserInfoForDisplay(bundleUrl)}: '
        '${cupo_http.HttpClient.redactCredentialsInText('$e')}',
      );
      try {
        proc.stdin.close();
      } catch (_) {}
      try {
        proc.kill();
      } catch (_) {}
      try {
        await proc.exitCode.timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      await _releaseAndDeleteTempDir(tempDir);
      rethrow;
    }
  }

  /// Android path: the external launcher owns process lifecycle
  /// (NodeService state machine, port-file handshake, /config probe);
  /// the host only registers the resulting handle so callSpider /
  /// config-center / stop semantics stay identical to desktop.
  Future<_RunningCatPawBundle> _bootExternal(
    String bundleUrl, {
    required String cacheKey,
    required ({File jsFile, File? configFile, String md5, String contentSha256})
    prepared,
    required Directory tempDir,
    required Directory workDir,
    required bool Function() isCancelled,
  }) async {
    CatPawExternalBundleHandle? external;
    var cancelled = false;
    void cancelHook() {
      cancelled = true;
      final handle = external;
      if (handle != null) unawaited(handle.stop().catchError((_) {}));
    }

    final hooks = _cancelHooks.putIfAbsent(cacheKey, () => []);
    hooks.add(cancelHook);
    try {
      external = await externalLauncher!(
        CatPawExternalLaunchRequest(
          bundleUrl: bundleUrl,
          cacheKey: cacheKey,
          jsFile: prepared.jsFile,
          configFile: prepared.configFile,
          workDir: workDir,
        ),
      );
      if (cancelled || isCancelled()) {
        await external.stop().catchError((_) {});
        await _releaseAndDeleteTempDir(tempDir);
        throw StateError('CatPawNode 启动已取消');
      }
      final instanceId = ++_nextInstanceId;
      return _RunningCatPawBundle(
        instanceId: instanceId,
        bundleUrl: bundleUrl,
        port: external.port,
        md5: prepared.md5,
        contentSha256: prepared.contentSha256,
        process: null,
        externalHandle: external,
        tempDir: tempDir,
        workDir: workDir,
        isAliveGetter: () => external!.isAlive,
        cachedConfigJson: external.configJson,
      );
    } catch (e) {
      await _releaseAndDeleteTempDir(tempDir);
      debugPrint(
        '[CatPawBundleHost] external boot failed for '
        '${cupo_http.HttpClient.maskUserInfoForDisplay(bundleUrl)}: '
        '${cupo_http.HttpClient.redactCredentialsInText('$e')}',
      );
      rethrow;
    } finally {
      hooks.remove(cancelHook);
    }
  }

  static String keyOrFallback(String cacheKey) => cacheKey;

  static Future<({int statusCode, String body})> _loopbackRequest({
    required int port,
    required String method,
    required String path,
    Map<String, dynamic>? jsonBody,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = const Duration(seconds: 6);
    try {
      final uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        path: path,
      );
      final req = await client.openUrl(method, uri).timeout(timeout);
      if (jsonBody != null) {
        final bytes = utf8.encode(jsonEncode(jsonBody));
        req.headers.contentType = ContentType.json;
        req.headers.contentLength = bytes.length;
        req.add(bytes);
      }
      final resp = await req.close().timeout(timeout);
      final body = await const Utf8Decoder(allowMalformed: true)
          .bind(resp)
          .join()
          .timeout(timeout);
      return (statusCode: resp.statusCode, body: body);
    } finally {
      client.close(force: true);
    }
  }

  // ---------------------------------------------------------------------------
  // Cross-platform GUI App Node.js Executable Discovery
  // ---------------------------------------------------------------------------

  static String _envValue(Map<String, String> env, String key) {
    final direct = env[key];
    if (direct != null && direct.trim().isNotEmpty) return direct.trim();
    final target = key.toLowerCase();
    for (final entry in env.entries) {
      if (entry.key.toLowerCase() == target && entry.value.trim().isNotEmpty) {
        return entry.value.trim();
      }
    }
    return '';
  }

  static List<String> _defaultListSubdirNames(String dirPath) {
    try {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) return const [];
      return dir
          .listSync(followLinks: false)
          .whereType<Directory>()
          .map((d) => _basename(d.path))
          .where((name) => name.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static int _compareSemverDesc(String a, String b) {
    List<int> parse(String raw) {
      final cleaned = raw.trim().replaceFirst(RegExp(r'^[vV]'), '');
      final parts = cleaned.split(RegExp(r'[.\-_+]'));
      return [
        for (var i = 0; i < 3; i++)
          i < parts.length ? (int.tryParse(parts[i]) ?? -1) : 0,
      ];
    }

    final pa = parse(a);
    final pb = parse(b);
    for (var i = 0; i < 3; i++) {
      if (pa[i] != pb[i]) return pb[i].compareTo(pa[i]);
    }
    return b.compareTo(a);
  }

  /// Builds the ordered list of `node` executable probe candidates for desktop
  /// GUI apps (where `PATH` is often stripped by Finder / Windows Explorer).
  @visibleForTesting
  static List<String> buildNodeExecutableCandidates({
    required bool isWindows,
    required bool isMacOS,
    required Map<String, String> environment,
    List<String> Function(String dirPath)? listSubdirNames,
  }) {
    final listDirs = listSubdirNames ?? _defaultListSubdirNames;
    final candidates = <String>[];
    final seen = <String>{};

    void add(String candidate) {
      final trimmed = candidate.trim();
      if (trimmed.isEmpty) return;
      final norm = isWindows ? trimmed.toLowerCase() : trimmed;
      if (seen.add(norm)) {
        candidates.add(trimmed);
      }
    }

    if (isWindows) {
      add('node');
      add('node.exe');

      String joinWin(String base, String tail) {
        final cleanBase = base.replaceAll(RegExp(r'[\\/]+$'), '');
        return '$cleanBase\\$tail';
      }

      final programFiles = _envValue(environment, 'ProgramFiles');
      final programFilesX86 = _envValue(environment, 'ProgramFiles(x86)');
      final localAppData = _envValue(environment, 'LOCALAPPDATA');
      final appData = _envValue(environment, 'APPDATA');
      final nvmSymlink = _envValue(environment, 'NVM_SYMLINK');
      final userProfile = _envValue(environment, 'USERPROFILE');

      if (programFiles.isNotEmpty) {
        add(joinWin(programFiles, r'nodejs\node.exe'));
      }
      if (programFilesX86.isNotEmpty) {
        add(joinWin(programFilesX86, r'nodejs\node.exe'));
      }
      if (localAppData.isNotEmpty) {
        add(joinWin(localAppData, r'Programs\nodejs\node.exe'));
      }
      if (nvmSymlink.isNotEmpty) {
        add(joinWin(nvmSymlink, 'node.exe'));
      }
      if (userProfile.isNotEmpty) {
        add(joinWin(userProfile, r'.volta\bin\node.exe'));
        add(joinWin(userProfile, r'scoop\shims\node.exe'));
      }
      if (appData.isNotEmpty) {
        final nvmDir = joinWin(appData, 'nvm');
        final versions = List<String>.from(listDirs(nvmDir))
          ..sort(_compareSemverDesc);
        for (final ver in versions) {
          add(joinWin(nvmDir, '$ver\\node.exe'));
        }
      }
      if (localAppData.isNotEmpty) {
        final fnmDir = joinWin(localAppData, 'fnm_multishells');
        final shells = List<String>.from(listDirs(fnmDir))
          ..sort((a, b) => b.compareTo(a));
        for (final shell in shells) {
          add(joinWin(fnmDir, '$shell\\node.exe'));
        }
      }
      return candidates;
    }

    // macOS / Linux
    add('node');
    add('/opt/homebrew/bin/node');
    add('/usr/local/bin/node');

    final home = _envValue(environment, 'HOME');
    if (home.isNotEmpty) {
      final cleanHome = home.replaceAll(RegExp(r'/+$'), '');
      add('$cleanHome/.volta/bin/node');
      add('$cleanHome/.asdf/shims/node');
      add('$cleanHome/.fnm/current/bin/node');

      final nvmDir = _envValue(environment, 'NVM_DIR');
      final nvmBase = nvmDir.isNotEmpty
          ? nvmDir.replaceAll(RegExp(r'/+$'), '')
          : '$cleanHome/.nvm';
      final nvmVersionsDir = '$nvmBase/versions/node';
      final versions = List<String>.from(listDirs(nvmVersionsDir))
        ..sort(_compareSemverDesc);
      for (final ver in versions) {
        add('$nvmVersionsDir/$ver/bin/node');
      }
    }

    if (!isMacOS) {
      add('/usr/bin/node');
    }
    return candidates;
  }

  /// Resolves the best available `node` executable across `PATH` and common
  /// macOS / Linux / Windows GUI-app install locations (Homebrew, Volta, asdf,
  /// fnm, nvm, Scoop, Program Files).
  static Future<String?> findNodeExecutable({
    bool? isWindows,
    bool? isMacOS,
    Map<String, String>? environment,
    List<String> Function(String dirPath)? listSubdirNames,
    bool Function(String path)? fileExists,
  }) async {
    if (Platform.isIOS || Platform.isAndroid) {
      if (isWindows == null && isMacOS == null && fileExists == null) {
        return null;
      }
    }
    final win = isWindows ?? Platform.isWindows;
    final mac = isMacOS ?? Platform.isMacOS;
    final exists = fileExists ?? ((p) => File(p).existsSync());
    final candidates = buildNodeExecutableCandidates(
      isWindows: win,
      isMacOS: mac,
      environment: environment ?? Platform.environment,
      listSubdirNames: listSubdirNames,
    );

    for (final bin in candidates) {
      try {
        if (bin.contains('/') || bin.contains('\\')) {
          if (exists(bin)) return bin;
          continue;
        }
        if (fileExists != null) {
          // Pure mock probe in unit tests: skip spawning shell `which`/`where`.
          continue;
        }
        final res = await Process.run(win ? 'where' : 'which', [bin]);
        if (res.exitCode == 0) {
          final found = res.stdout
              .toString()
              .split(RegExp(r'\r?\n'))
              .first
              .trim();
          if (found.isNotEmpty) return found;
        }
      } catch (_) {}
    }
    return null;
  }

  /// The runner script itself lives in `lib/host/host_runner_script.dart`
  /// (generated from `assets/host/host_runner.js`, the Android asset),
  /// so desktop and Android run byte-identical host code.
}

class _InflightCatPawBoot {
  const _InflightCatPawBoot({
    required this.future,
    required this.expectedMd5,
    required this.contentSha256,
  });

  final Future<_RunningCatPawBundle> future;
  final String expectedMd5;
  final String contentSha256;
}

class _RunningCatPawBundle {
  _RunningCatPawBundle({
    required this.instanceId,
    required this.bundleUrl,
    required this.port,
    required this.md5,
    required this.contentSha256,
    required this.process,
    this.externalHandle,
    required this.tempDir,
    required this.workDir,
    required this.isAliveGetter,
    this.cachedConfigJson,
  });

  final int instanceId;
  final String bundleUrl;
  final int port;
  final String md5;
  final String contentSha256;

  /// Desktop Node process; null on Android (external launcher).
  final Process? process;
  final CatPawExternalBundleHandle? externalHandle;

  /// Ephemeral runner-script dir — the only dir stop/dispose deletes.
  final Directory tempDir;

  /// Persistent bundle data dir; never deleted by the host.
  final Directory workDir;
  final bool Function() isAliveGetter;
  String? cachedConfigJson;

  bool get isAlive => isAliveGetter();

  void killNow() {
    final proc = process;
    if (proc != null) {
      try {
        proc.stdin.close();
      } catch (_) {}
      try {
        proc.kill();
      } catch (_) {}
    } else if (externalHandle != null) {
      unawaited(externalHandle!.stop().catchError((_) {}));
    }
  }

  Future<void> waitForExit() async {
    final proc = process;
    if (proc != null) {
      try {
        await proc.exitCode.timeout(const Duration(milliseconds: 500));
      } catch (_) {}
    } else if (externalHandle != null) {
      try {
        await externalHandle!.stop().timeout(const Duration(seconds: 6));
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    killNow();
    await waitForExit();
  }
}
