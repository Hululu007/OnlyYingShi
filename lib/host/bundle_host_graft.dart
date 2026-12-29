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
  bool get singleBundleOnly => isAndroid;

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
    final androidNode = useAndroid
        ? (androidNodeOverride ?? MethodChannelNodeHost())
        : null;

    late final BundleHostGraft graft;
    String? cachedNodeBin;
    var nodeBinResolved = false;

    Future<String?> resolveDesktopNode() async {
      if (useAndroid || (!kIsWeb && Platform.isIOS)) return null;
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

    final host = CatPawBundleHost(
      httpClient: httpClient,
      cacheRoot: root,
      // Runner waits up to 18s for /config on desktop; Dart must not
      // kill it first on a cold, slow bundle.
      startupTimeout: const Duration(seconds: 45),
      nodeExecutableResolver: resolveDesktopNode,
      workDirResolver: workDirFor,
      externalLauncher: useAndroid ? androidLauncher : null,
      environmentResolver: useAndroid ? null : desktopEnvironment,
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

  /// Sentinel scheme returned when the bundle serves no config-center
  /// web page: callers open the native QR config page instead.
  static const String configCenterFallbackScheme = 'only-config';

  /// Current config-center URL for [bundleUrl], booting the bundle
  /// if needed. The port is always taken fresh from the host.
  ///
  /// Root cause of the v1.1.5 real-device 404 (`Route GET:/ not
  /// found`, Fastify's default): the config-center SPA at `/` only
  /// exists when the bundle build prepends `websiteBundle` and
  /// registers the website plugin's root route (CatPawOpen
  /// `src/website/index.js`). Newer/trimmed bundles register only
  /// the `/website/*` QR APIs, so guessing `/` shows a raw 404.
  /// Probe the documented page routes and fall back to the native
  /// QR page (which talks to `/website/<provider>/qrcode`) when
  /// none of them serves HTML.
  Future<String> ensureConfigCenterUrl(String bundleUrl) async {
    final port = await host.ensureBundlePort(bundleUrl);
    _bundleKeyByPort[port] = CatPawBundleHost.bundleCacheKey(bundleUrl);
    for (final path in const ['/', '/website/', '/website/index.html']) {
      try {
        final res = await _loopback(
          port,
          'GET',
          path,
          timeout: const Duration(seconds: 3),
        );
        final body = res.body.toLowerCase();
        if (res.statusCode == 200 &&
            (body.contains('<html') || body.contains('<!doctype'))) {
          return 'http://127.0.0.1:$port$path';
        }
      } catch (_) {
        // Try the next documented route.
      }
    }
    return '$configCenterFallbackScheme://127.0.0.1:$port/';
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
