/// Composition root for the stage-2 graft: one configured
/// [CatPawBundleHost] shared by the subscription loader and the JS
/// engine, wired to
///
/// * desktop Node resolution: `ONLY_NODE_BINARY` → bundled
///   `<exeDir>/node/node[.exe]` → system Node discovery;
/// * Android external launcher: MethodChannelNodeHost (:node
///   process), with CA certs + dart_port.txt + bundle_key.txt dropped
///   into the persistent data dir before start, and a /config probe
///   after the port report (runner already waits for readiness
///   before writing the port file; the probe is belt-and-braces
///   against reset/500 during bundle async init);
/// * persistent layout under `<appSupport>/only_yingshi/`:
///   download cache at the root, per-bundle data at
///   `sources/<cacheKey>/data` (JsonDB / pan cookies survive
///   restarts and stop/dispose never deletes them);
/// * the Dart action server (messageToDart), started before any
///   bundle boots, its port injected via environment (desktop) or
///   dart_port.txt (Android);
/// * bundle-URL credentials in secure storage only
///   ([BundleCredentialVault]);
/// * pan credential injection into each freshly booted bundle and
///   sync-back after the config center closes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

import '../core/sources/catpaw_bundle_host.dart';
import '../core/storage/storage_service.dart';
import '../core/utils/http_client.dart' as cupo_http;
import 'action_server.dart';
import 'bundle_credential_vault.dart';
import 'credential_store.dart';
import 'host_runner_script.dart';
import 'method_channel_node_host.dart';
import 'pan_providers.dart';

class BundleHostGraft {
  BundleHostGraft._({
    required this.host,
    required this.vault,
    required this.credentials,
    required this.rootDir,
    required this.actionServerInstance,
    required this.androidNode,
    required this.storage,
  });

  final CatPawBundleHost host;
  final BundleCredentialVault vault;
  final CredentialStore credentials;

  /// `<appSupport>/only_yingshi` — cacheRoot + sources/ parent.
  final Directory rootDir;
  final ActionServer actionServerInstance;

  /// Non-null only on Android.
  final MethodChannelNodeHost? androidNode;
  final StorageService? storage;

  bool get isAndroid => androidNode != null;

  /// True on iOS: embedded NodeMobile runs in-process under the
  /// supervisor runner (Node starts once per app process; switching
  /// sources hot-swaps the bundle inside it, never kills the app).
  bool get isIos => !kIsWeb && Platform.isIOS;

  ActionHandler? _shellHandler;
  Completer<ActionHandler>? _shellHandlerWaiter;

  /// The shell installs its dispatcher here once it exists. A bundle
  /// can boot (home load) before the shell's first frame; action
  /// calls arriving in that window wait for registration instead of
  /// answering null and breaking bundle login/config flows.
  void setShellHandler(ActionHandler? handler) {
    _shellHandler = handler;
    final waiter = _shellHandlerWaiter;
    if (handler != null && waiter != null && !waiter.isCompleted) {
      waiter.complete(handler);
    }
    if (handler == null) _shellHandlerWaiter = null;
  }

  Future<Object?> _dispatchAction(
    String action,
    Map<String, dynamic> opt,
    String bundleKey,
  ) async {
    var handler = _shellHandler;
    if (handler == null) {
      final waiter = _shellHandlerWaiter ??= Completer<ActionHandler>();
      try {
        handler = await waiter.future.timeout(const Duration(seconds: 15));
      } catch (_) {
        return null;
      }
    }
    return handler(action, opt, bundleKey);
  }

  /// Android runs one bundle at a time; SourceManager uses this to
  /// keep only the first bundle's sites on import (desktop: false).
  bool get singleBundleOnly => isAndroid || isIos;

  static Future<BundleHostGraft> create({
    required cupo_http.HttpClient httpClient,
    StorageService? storage,
    Directory? appSupportDir,
    CredentialStore? credentialStore,
    bool? forceAndroidLauncher,
    MethodChannelNodeHost? androidNodeOverride,
    Map<String, String>? environmentOverride,
    String? executableDirOverride,
  }) async {
    final support = appSupportDir ?? await getApplicationSupportDirectory();
    final root = Directory(
      '${support.path}${Platform.pathSeparator}only_yingshi',
    );
    await root.create(recursive: true);

    final credentials = credentialStore ?? SecureCredentialStore();
    final vault = BundleCredentialVault(credentials);
    final server = actionServer;
    final useAndroid = forceAndroidLauncher ?? (!kIsWeb && Platform.isAndroid);
    final useIos = !useAndroid && !kIsWeb && Platform.isIOS;
    final androidNode = (useAndroid || useIos)
        ? (androidNodeOverride ?? MethodChannelNodeHost())
        : null;

    late final BundleHostGraft graft;
    String? cachedNodeBin;
    var nodeBinResolved = false;

    Future<String?> resolveDesktopNode() async {
      if (useAndroid || useIos) return null;
      if (nodeBinResolved) return cachedNodeBin;
      nodeBinResolved = true;
      final env = environmentOverride ?? Platform.environment;
      final fromEnv = env['ONLY_NODE_BINARY']?.trim() ?? '';
      if (fromEnv.isNotEmpty && File(fromEnv).existsSync()) {
        return cachedNodeBin = fromEnv;
      }
      if (fromEnv.isNotEmpty) {
        debugPrint(
          '[BundleHostGraft] ONLY_NODE_BINARY=$fromEnv not found, '
          'falling back to bundled/system Node',
        );
      }
      final exeDir =
          executableDirOverride ??
          File(Platform.resolvedExecutable).parent.path;
      final sep = Platform.pathSeparator;
      final bundled = Platform.isWindows
          ? '$exeDir${sep}node${sep}node.exe'
          : '$exeDir${sep}node${sep}node';
      if (File(bundled).existsSync()) return cachedNodeBin = bundled;
      return cachedNodeBin = await CatPawBundleHost.findNodeExecutable();
    }

    Future<Directory> workDirFor(String cacheKey, String bundleUrl) async {
      final sep = Platform.pathSeparator;
      final dir = Directory('${root.path}${sep}sources$sep$cacheKey${sep}data');
      await dir.create(recursive: true);
      return dir;
    }

    Future<Map<String, String>> desktopEnvironment(
      String cacheKey,
      String bundleUrl,
      Directory workDir,
    ) async {
      final port = await server.start();
      final env = <String, String>{'ONLY_DART_PORT': '$port'};
      final ca = await graft._ensureCaCertFile(root);
      if (ca != null) env['NODE_EXTRA_CA_CERTS'] = ca.path;
      return env;
    }

    Future<CatPawExternalBundleHandle> androidLauncher(
      CatPawExternalLaunchRequest request,
    ) async {
      final node = androidNode!;
      final dataDir = request.workDir;
      await dataDir.create(recursive: true);
      // Embedded Node has no system CA path; the JNI bridge points
      // NODE_EXTRA_CA_CERTS at <dataDir>/ca-certificates.crt when it
      // exists. Action channel + bundle namespace travel as sidecar
      // files because JNI sets no ONLY_DART_PORT/ONLY_BUNDLE_KEY.
      final sep = Platform.pathSeparator;
      try {
        final ca = await rootBundle.loadString(
          'assets/host/ca-certificates.crt',
        );
        await File('${dataDir.path}${sep}ca-certificates.crt')
            .writeAsString(ca, flush: true);
      } catch (_) {}
      final dartPort = await server.start();
      await File('${dataDir.path}${sep}dart_port.txt')
          .writeAsString('$dartPort', flush: true);
      await File('${dataDir.path}${sep}bundle_key.txt')
          .writeAsString(request.cacheKey, flush: true);

      // Runner writes the port file only after /config answers, so
      // Dart only needs a short confirmation probe — the old 45s
      // budget turned a dead :node process (OOM / stray rejection
      // after READY, measured on a local package) into a minute of
      // connection-refused waiting before failing. Probe fast,
      // fail fast when the process died, and restart once with a
      // fresh :node process before giving up.
      Object? lastError;
      for (var attempt = 0; attempt < 2; attempt++) {
        final port = await node.start(
          bundlePath: request.jsFile.path,
          dataDir: dataDir.path,
        );
        try {
          final configJson = await graft._probeConfigWithRetry(
            port,
            node: node,
          );
          return CatPawExternalBundleHandle(
            port: port,
            configJson: configJson,
            onStop: node.stop,
            isAliveCheck: () =>
                node.isRunningSameTarget(request.jsFile.path, dataDir.path),
          );
        } catch (e) {
          lastError = e;
          await node.stop();
          if (attempt == 1) rethrow;
        }
      }
      throw StateError('猫源服务启动失败（$lastError）');
    }


    // iOS: NodeMobile in-process, supervisor runner. Native startNode
    // boots Node ONCE and returns the supervisor control port; each
    // bundle start/stop is an HTTP call to the supervisor, so source
    // switching never needs an app restart. Sidecars (dart_port.txt /
    // bundle_key.txt / CA) are dropped per-bundle exactly like Android
    // because the runner reads them from the bundle cwd.
    Future<CatPawExternalBundleHandle> iosLauncher(
      CatPawExternalLaunchRequest request,
    ) async {
      final node = androidNode!;
      final dataDir = request.workDir;
      await dataDir.create(recursive: true);
      final sep = Platform.pathSeparator;
      try {
        final ca = await rootBundle.loadString(
          'assets/host/ca-certificates.crt',
        );
        await File('${dataDir.path}${sep}ca-certificates.crt')
            .writeAsString(ca, flush: true);
        // Native reads NODE_EXTRA_CA_CERTS once at Node bootstrap
        // from the supervisor root, before any bundle data dir.
        await File('${root.path}${sep}ca-certificates.crt')
            .writeAsString(ca, flush: true);
      } catch (_) {}
      final dartPort = await server.start();
      await File('${dataDir.path}${sep}dart_port.txt')
          .writeAsString('$dartPort', flush: true);
      await File('${dataDir.path}${sep}bundle_key.txt')
          .writeAsString(request.cacheKey, flush: true);
      // Runner script lives in the persistent root so native code can
      // hand its path to node_start; rewritten every launch so an app
      // update never runs a stale supervisor.
      final runnerFile = File('${root.path}${sep}host_runner.js');
      await runnerFile.writeAsString(kHostRunnerScript, flush: true);

      final controlPort = await node.start(
        bundlePath: runnerFile.path,
        dataDir: root.path,
      );
      final started = await graft._loopback(
        controlPort,
        'POST',
        '/__only/start',
        jsonBody: {
          'bundlePath': request.jsFile.path,
          'dataDir': dataDir.path,
          'bundleKey': request.cacheKey,
        },
        timeout: const Duration(seconds: 90),
      );
      Map<String, dynamic> decoded = {};
      try {
        decoded = jsonDecode(started.body) as Map<String, dynamic>;
      } catch (_) {}
      if (decoded['ok'] != true) {
        throw StateError(
          '猫源服务启动失败（${decoded['error'] ?? started.body}）',
        );
      }
      final port = (decoded['port'] as num).toInt();
      final configJson = await graft._probeConfigWithRetry(port);
      return CatPawExternalBundleHandle(
        port: port,
        configJson: configJson,
        onStop: () async {
          try {
            await graft._loopback(
              controlPort,
              'POST',
              '/__only/stop',
              jsonBody: const {},
              timeout: const Duration(seconds: 10),
            );
          } catch (_) {}
        },
        isAliveCheck: () => true,
      );
    }

    final host = CatPawBundleHost(
      httpClient: httpClient,
      cacheRoot: root,
      // Runner waits up to 18s for /config on desktop; Dart must not
      // kill it first on a cold, slow bundle.
      startupTimeout: const Duration(seconds: 45),
      nodeExecutableResolver: resolveDesktopNode,
      workDirResolver: workDirFor,
      externalLauncher: useAndroid
          ? androidLauncher
          : (useIos ? iosLauncher : null),
      environmentResolver: (useAndroid || useIos) ? null : desktopEnvironment,
      bundleUrlResolver: vault.resolveByCacheKey,
      bundleUrlRememberer: vault.rememberByCacheKey,
      onBundleStarted: (cacheKey, bundleUrl, port) {
        graft._bundleKeyByPort[port] = cacheKey;
        return graft.injectPanCredentials(port, bundleKey: cacheKey);
      },
    );

    graft = BundleHostGraft._(
      host: host,
      vault: vault,
      credentials: credentials,
      rootDir: root,
      actionServerInstance: server,
      androidNode: androidNode,
      storage: storage,
    );

    // Action server must be listening before the first bundle boots;
    // the shell installs the handler via setShellHandler, and early
    // calls wait for it (see _dispatchAction).
    server.handler = graft._dispatchAction;
    await server.start();
    return graft;
  }

  File? _caCertFile;
  Future<File?> _ensureCaCertFile(Directory root) async {
    if (_caCertFile != null) return _caCertFile;
    try {
      final ca = await rootBundle.loadString('assets/host/ca-certificates.crt');
      final file = File(
        '${root.path}${Platform.pathSeparator}ca-certificates.crt',
      );
      await file.writeAsString(ca, flush: true);
      return _caCertFile = file;
    } catch (_) {
      return null;
    }
  }

  /// Polls /config until it serves sites or the budget runs out.
  /// Reset/refused/5xx are retryable (bundle async init); a 200
  /// without sites/video is not readiness.
  Future<String?> _probeConfigWithRetry(
    int port, {
    Duration budget = const Duration(seconds: 10),
    MethodChannelNodeHost? node,
  }) async {
    final deadline = DateTime.now().add(budget);
    Object? lastError;
    var refusedStreak = 0;
    while (DateTime.now().isBefore(deadline)) {
      try {
        final res = await _loopback(port, 'GET', '/config');
        if (res.statusCode == 200 &&
            (res.body.contains('"sites"') || res.body.contains('"video"'))) {
          return res.body;
        }
        lastError = 'HTTP ${res.statusCode}';
        refusedStreak = 0;
      } catch (e) {
        lastError = e;
        // Connection refused right after the runner verified
        // /config means the server died, not that it is warming
        // up: confirm process death and fail in ~2s so the caller
        // restarts a fresh :node instead of probing a dead port.
        if ('$e'.contains('Connection refused') && ++refusedStreak >= 4) {
          if (node == null || !await node.isAliveNative()) break;
          refusedStreak = 0;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    throw StateError('猫源服务启动后未响应，请重试或切换猫源（$lastError）');
  }

  Future<({int statusCode, String body})> _loopback(
    int port,
    String method,
    String path, {
    Map<String, dynamic>? jsonBody,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = const Duration(seconds: 3);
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

  /// Sentinel scheme returned ONLY when every documented config
  /// route definitively answers 404/405 (the bundle truly serves
  /// no config website): callers open the native QR page instead.
  /// Any inconclusive probe (timeout, 5xx, connection error, busy
  /// bundle) must NOT replace the bundle's own config center with
  /// our self-written page — the original page is opened instead
  /// and the user can refresh it there (v1.4.11, user定版:
  /// 猫源内置配置中心恢复原页、不修改、不走自写兜底页).
  static const String configCenterFallbackScheme = 'only-config';

  /// Candidate routes for the bundle's own config-center page,
  /// most specific first. `/website/` is the CatPawOpen standard
  /// (dist bundle verified on desktop: `/` 404 JSON, `/website/`
  /// 200 text/html original page); some builds serve the SPA at
  /// the root instead.
  static const List<String> configCenterProbePaths = [
    '/website/',
    '/',
    '/website',
    '/website/index.html',
    '/index.html',
  ];

  /// True when a probe response is the bundle's original HTML page.
  static bool isConfigCenterHtml(
    int statusCode,
    String contentType,
    String bodyPrefix,
  ) {
    if (statusCode != 200) return false;
    if (contentType.toLowerCase().contains('text/html')) return true;
    final body = bodyPrefix.toLowerCase();
    return body.contains('<html') || body.contains('<!doctype');
  }

  /// True only when every candidate route definitively said the
  /// page does not exist. A null status (timeout / connection
  /// error / 5xx) is inconclusive and never counts as "no page".
  static bool isDefinitiveNoConfigWebsite(List<int?> statuses) =>
      statuses.isNotEmpty &&
      statuses.every((code) => code == 404 || code == 405);

  /// One browser-like probe of a config route: sends the same
  /// Accept/User-Agent a WebView sends (some bundles route by
  /// them), does not follow redirects blindly, and reads only the
  /// first chunk so a ~550KB SPA shell cannot blow the timeout
  /// the way the old full-body 3s probe could on a busy bundle —
  /// that timeout was misread as "no config website" and the
  /// self-written fallback page replaced the original (v1.4.11).
  Future<({int? statusCode, String contentType, String bodyPrefix, String? location})>
      _probeConfigRoute(int port, String path) async {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = const Duration(seconds: 5);
    try {
      final uri = Uri(scheme: 'http', host: '127.0.0.1', port: port, path: path);
      final req = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 8));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader,
          'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8');
      req.headers.set(HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15');
      final resp = await req.close().timeout(const Duration(seconds: 8));
      final location = resp.headers.value(HttpHeaders.locationHeader);
      var prefix = '';
      if (resp.statusCode == 200) {
        final bytes = <int>[];
        await for (final chunk in resp.timeout(const Duration(seconds: 8))) {
          bytes.addAll(chunk);
          if (bytes.length >= 65536) break;
        }
        prefix = utf8.decode(bytes, allowMalformed: true);
      } else {
        await resp.drain<void>().timeout(const Duration(seconds: 3),
            onTimeout: () {});
      }
      return (
        statusCode: resp.statusCode,
        contentType: resp.headers.contentType?.mimeType ?? '',
        bodyPrefix: prefix,
        location: location,
      );
    } catch (_) {
      return (statusCode: null, contentType: '', bodyPrefix: '', location: null);
    } finally {
      client.close(force: true);
    }
  }

  /// Current config-center URL for [bundleUrl], booting the bundle
  /// if needed. The port is always taken fresh from the host.
  ///
  /// Returns the bundle's ORIGINAL page URL whenever it serves
  /// one, and also when probing was inconclusive (busy bundle /
  /// timeout): opening the original `/website/` page in the
  /// WebView is always preferred over replacing it with our
  /// self-written page. The `only-config://` sentinel is returned
  /// only when every candidate route definitively 404/405s, i.e.
  /// a trimmed bundle with no config website at all, where the
  /// native QR page is the only way to log in to pan drives.
  Future<String> ensureConfigCenterUrl(String bundleUrl) async {
    final port = await host.ensureBundlePort(bundleUrl);
    _bundleKeyByPort[port] = CatPawBundleHost.bundleCacheKey(bundleUrl);
    final statuses = <int?>[];
    final queue = List<String>.of(configCenterProbePaths);
    final seen = <String>{};
    while (queue.isNotEmpty) {
      final path = queue.removeAt(0);
      if (!seen.add(path)) continue;
      final res = await _probeConfigRoute(port, path);
      if (isConfigCenterHtml(
          res.statusCode ?? 0, res.contentType, res.bodyPrefix)) {
        return 'http://127.0.0.1:$port$path';
      }
      final location = res.location;
      if (res.statusCode != null &&
          res.statusCode! >= 300 &&
          res.statusCode! < 400 &&
          location != null) {
        final target = Uri.tryParse(location);
        if (target != null && target.path.startsWith('/')) {
          // Redirect to another local route: probe it next, and
          // do not count this hop as "no page".
          queue.insert(0, target.path);
          continue;
        }
      }
      statuses.add(res.statusCode);
    }
    if (isDefinitiveNoConfigWebsite(statuses)) {
      return '$configCenterFallbackScheme://127.0.0.1:$port/';
    }
    // Inconclusive: restore the original page, never the
    // self-written fallback.
    return 'http://127.0.0.1:$port/website/';
  }

  /// QR-login image (URL or data-URI) from the bundle's documented
  /// `/website/<provider>/qrcode` endpoint, or null when the bundle
  /// does not offer QR login for [provider].
  Future<String?> fetchPanQrImage(int port, PanProvider provider) async {
    final endpoint = provider.qrEndpoint;
    if (endpoint == null) return null;
    try {
      final res = await _loopback(
        port,
        'GET',
        endpoint,
        timeout: const Duration(seconds: 8),
      );
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      Object? decoded;
      try {
        decoded = jsonDecode(res.body);
      } catch (_) {
        decoded = res.body;
      }
      return extractQrImage(decoded);
    } catch (_) {
      return null;
    }
  }

  /// Saves a pan credential into the running bundle and secure
  /// storage (native config page paste/QR-confirm path).
  Future<bool> savePanCredential(
    int port,
    PanProvider provider,
    String value,
  ) async {
    final v = value.trim();
    if (v.isEmpty) return false;
    final ok = await _setPanCredential(port, provider, v);
    if (ok) await _persistPanCredential(provider, v, port: port);
    return ok;
  }

  /// After QR scan, pull the credential the bundle stored back into
  /// secure storage. True when a credential is present.
  Future<bool> syncPanCredentialFromBundle(
    int port,
    PanProvider provider,
  ) async {
    try {
      final res = await _loopback(
        port,
        'GET',
        provider.endpoint,
        timeout: const Duration(seconds: 3),
      );
      if (res.statusCode < 200 || res.statusCode >= 300) return false;
      Object? decoded;
      try {
        decoded = jsonDecode(res.body);
      } catch (_) {
        decoded = res.body;
      }
      final value = extractPanCredential(decoded, provider.field);
      if (value == null) return false;
      await _persistPanCredential(provider, value, port: port);
      return true;
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Pan credential bridge: secure storage / shell cookies -> bundle,
  // and bundle -> secure storage after config-center login.
  // Values are never logged or displayed.
  //
  // 跨订阅共享网盘 Cookie (free, default ON, settings 订阅管理）:
  // * ON — one shared pool in secure storage (`pan_credential_<id>`)
  //   is injected into every bundle, and a login in any subscription
  //   syncs back to the pool for the next subscription to reuse.
  //   Credentials saved per-bundle while sharing was OFF are promoted
  //   into the pool the next time that bundle starts.
  // * OFF — strict per-subscription isolation: only credentials saved
  //   under that bundle's own namespace
  //   (`pan_credential_<id>@<bundleCacheKey>`, secure storage) are
  //   injected; the shared pool and the shell's 网盘 Cookie are NOT
  //   handed to a different subscription, and logins sync back only
  //   to that bundle's namespace. Turning sharing back ON reuses the
  //   pool again (OFF never deletes it). Already-running bundles keep
  //   what they were injected with until they restart.
  // ---------------------------------------------------------------------------

  /// port -> bundle cache key, learned at bundle start / config-center
  /// open, so port-only callbacks (config center close, native QR
  /// page) can still namespace credentials per subscription.
  final Map<int, String> _bundleKeyByPort = {};

  bool get sharePanCookieAcrossSubscriptions =>
      storage?.sharePanCookieAcrossSubscriptions ?? true;

  static String _perBundleKey(PanProvider provider, String bundleKey) =>
      '${provider.storageKey}@$bundleKey';

  String? _bundleKeyForPort(int? port) =>
      port == null ? null : _bundleKeyByPort[port];

  /// Persists a credential under the sharing rules. With sharing OFF
  /// and an unknown bundle identity nothing is written to the shared
  /// pool (the bundle keeps it in its own data dir) — isolation wins
  /// over convenience. Secure storage only; never plaintext prefs.
  Future<void> _persistPanCredential(
    PanProvider provider,
    String value, {
    int? port,
    String? bundleKey,
  }) async {
    final key = bundleKey ?? _bundleKeyForPort(port);
    try {
      if (key != null && key.isNotEmpty) {
        await credentials.save(_perBundleKey(provider, key), value);
      }
      if (sharePanCookieAcrossSubscriptions) {
        await credentials.save(provider.storageKey, value);
      }
    } catch (_) {
      // Secure storage unavailable: credential stays in the bundle's
      // own data dir; never fall back to plaintext persistence.
    }
  }

  Future<String?> _readSecure(String key) async {
    try {
      final value = await credentials.read(key);
      if (value != null && value.trim().isNotEmpty) return value.trim();
    } catch (_) {}
    return null;
  }

  Future<String?> _savedPanCredential(
    PanProvider provider, {
    String? bundleKey,
  }) async {
    if (!sharePanCookieAcrossSubscriptions) {
      // Isolation: this bundle's own namespace only. No shared pool,
      // no shell 网盘 Cookie handed to another subscription.
      if (bundleKey == null || bundleKey.isEmpty) return null;
      return _readSecure(_perBundleKey(provider, bundleKey));
    }
    final shared = await _readSecure(provider.storageKey);
    if (shared != null) return shared;
    if (bundleKey != null && bundleKey.isNotEmpty) {
      final own = await _readSecure(_perBundleKey(provider, bundleKey));
      if (own != null) {
        // Logged in while sharing was OFF; promote into the shared
        // pool so other subscriptions reuse it from now on.
        try {
          await credentials.save(provider.storageKey, own);
        } catch (_) {}
        return own;
      }
    }
    final shell = storage;
    if (shell != null && shell.isInitialized) {
      final cookie = switch (provider.id) {
        'quark' => shell.quarkCookie,
        'uc' => shell.ucCookie,
        'baidu' => shell.baiduCookie,
        _ => '',
      };
      if (cookie.trim().isNotEmpty) {
        // Seed the secure shared pool from the shell binding so the
        // credential's reusable copy lives in secure storage.
        try {
          await credentials.save(provider.storageKey, cookie.trim());
        } catch (_) {}
        return cookie.trim();
      }
    }
    return null;
  }

  /// Pushes every saved drive credential into the running bundle.
  /// Tolerant per provider: a bundle without an endpoint (404) or a
  /// provider the user never configured must not block startup.
  Future<void> injectPanCredentials(int port, {String? bundleKey}) async {
    final key = bundleKey ?? _bundleKeyForPort(port);
    if (key != null && key.isNotEmpty) _bundleKeyByPort[port] = key;
    for (final provider in kPanProviders) {
      final value = await _savedPanCredential(provider, bundleKey: key);
      if (value == null) continue;
      await _setPanCredential(port, provider, value);
    }
  }

  Future<bool> _setPanCredential(
    int port,
    PanProvider provider,
    String value,
  ) async {
    for (final method in ['PUT', 'POST']) {
      try {
        final res = await _loopback(
          port,
          method,
          provider.endpoint,
          jsonBody: {provider.field: value},
          timeout: const Duration(seconds: 3),
        );
        if (res.statusCode >= 200 && res.statusCode < 300) return true;
      } catch (_) {
        // Try the next verb; bundles differ.
      }
    }
    return false;
  }

  /// Reads credentials back out of the bundle (after the user logged
  /// in through the config center) into secure storage — the shared
  /// pool when sharing is ON (next subscription reuses them), only
  /// this bundle's namespace when OFF. Best-effort and silent.
  Future<void> syncPanCredentialsFromBundle(int port) async {
    for (final provider in kPanProviders) {
      try {
        final res = await _loopback(
          port,
          'GET',
          provider.endpoint,
          timeout: const Duration(seconds: 3),
        );
        if (res.statusCode < 200 || res.statusCode >= 300) continue;
        Object? decoded;
        try {
          decoded = jsonDecode(res.body);
        } catch (_) {
          decoded = res.body;
        }
        final value = extractPanCredential(decoded, provider.field);
        if (value != null) {
          await _persistPanCredential(provider, value, port: port);
        }
      } catch (_) {}
    }
  }
}
