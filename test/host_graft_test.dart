import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:only_yingshi/core/models/site_config.dart';
import 'package:only_yingshi/core/sources/catpaw_bundle_host.dart';
import 'package:only_yingshi/core/sources/source_manager.dart';
import 'package:only_yingshi/core/storage/storage_service.dart';
import 'package:only_yingshi/core/utils/device_profile.dart';
import 'package:only_yingshi/core/utils/http_client.dart' as cupo_http;
import 'package:only_yingshi/host/action_server.dart';
import 'package:only_yingshi/host/bundle_action_handler.dart';
import 'package:only_yingshi/host/bundle_credential_vault.dart';
import 'package:only_yingshi/host/bundle_host_graft.dart';
import 'package:only_yingshi/host/credential_store.dart';
import 'package:only_yingshi/host/host_runner_script.dart';
import 'package:only_yingshi/host/md5.dart';
import 'package:only_yingshi/host/method_channel_node_host.dart';
import 'package:only_yingshi/host/pan_providers.dart';
import 'package:only_yingshi/host/playback_registry.dart';
import 'package:only_yingshi/ui/pages/settings_page.dart';
import 'package:only_yingshi/ui/theme/cupo_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeBridge implements BundleShellBridge {
  final List<String> toasts = [];
  final List<String> confirmTitles = [];
  bool confirmAnswer = true;
  final List<String> internalUrls = [];
  final List<String> externalUrls = [];
  int activeTab = 0;
  String? searched;
  Map<String, dynamic>? detailOpt;
  Map<String, dynamic>? playerOpt;
  final List<String> pushedUrls = [];
  int restartCount = 0;

  @override
  void toast(String message, int? durationMs) => toasts.add(message);

  @override
  Future<bool> confirm({
    required String title,
    required String message,
    String confirmLabel = '允许',
  }) async {
    confirmTitles.add(title);
    return confirmAnswer;
  }

  @override
  Future<void> openInternalWebview(String url, String title) async =>
      internalUrls.add(url);

  @override
  Future<bool> openExternalWebview(String url) async {
    externalUrls.add(url);
    return true;
  }

  @override
  Map<String, dynamic> queryTabs() => {
    'tabs': [
      for (var i = 0; i < BundleActionDispatcher.tabs.length; i++)
        {
          'index': i,
          'id': BundleActionDispatcher.tabs[i].$1,
          'label': BundleActionDispatcher.tabs[i].$2,
          'active': i == activeTab,
        },
    ],
    'activeIndex': activeTab,
    'activeTab': BundleActionDispatcher.tabs[activeTab].$1,
  };

  @override
  Future<bool> switchTabTo(int index) async {
    activeTab = index;
    return true;
  }

  @override
  Future<void> openSearch(String keyword) async => searched = keyword;

  @override
  Future<BundleActionResult> openVodDetail(
    Map<String, dynamic> opt,
    String bundleKey,
  ) async {
    detailOpt = opt;
    return const BundleActionResult.ok({'opened': 'detail'});
  }

  @override
  Future<BundleActionResult> openVideoPlayer(
    Map<String, dynamic> opt,
    String bundleKey,
  ) async {
    playerOpt = opt;
    return const BundleActionResult.ok({'opened': 'player'});
  }

  @override
  Future<void> urlPush(String url, String name) async => pushedUrls.add(url);

  @override
  Map<String, dynamic> queryHistoryData(Map<String, dynamic> opt) => {
    'total': 1,
    'items': [
      {'title': '测试片', 'progress_seconds': 12.5},
    ],
  };

  @override
  Future<BundleActionResult> restartSubscription() async {
    restartCount++;
    return const BundleActionResult.ok({'sites': 3});
  }

  @override
  Map<String, dynamic> queryAppInfoData() => {
    'appName': 'Only影视',
    'version': '1.0.9',
  };

  @override
  Map<String, dynamic> extDataSnapshot() => {'tab': 'home', 'tabIndex': 0};
}

Map<String, dynamic> _envelope(Object? result) {
  expect(result, isA<Map<String, dynamic>>());
  final map = result as Map<String, dynamic>;
  expect(map.keys, containsAll(['success', 'message', 'data']));
  return map;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real loopback HTTP (bundle host / pan endpoints / Node boot):
  // flutter_test's mock HttpClient would answer 400 to everything.
  final priorOverrides = HttpOverrides.current;
  HttpOverrides.global = null;
  tearDownAll(() => HttpOverrides.global = priorOverrides);

  group('runner same-source', () {
    test('Dart-embedded script matches assets/host/host_runner.js', () {
      final asset = File('assets/host/host_runner.js').readAsStringSync();
      // Dart strips the first newline of a triple-quoted string, so
      // the generated constant is byte-identical to the asset.
      expect(kHostRunnerScript, asset);
      expect(kHostRunnerScript, contains('catServerFactory'));
      expect(kHostRunnerScript, contains('messageToDart'));
      expect(kHostRunnerScript, contains('ONLY_PORT_FILE'));
      expect(kHostRunnerScript, contains('__CUPO_CATPAW_READY__'));
    });

    test('md5Hex matches RFC 1321 vectors', () {
      expect(md5Hex(utf8.encode('')), 'd41d8cd98f00b204e9800998ecf8427e');
      expect(md5Hex(utf8.encode('abc')), '900150983cd24fb0d6963f7d28e17f72');
      expect(
        md5Hex(utf8.encode('The quick brown fox jumps over the lazy dog')),
        '9e107d9d372bb6826bd81d3542a419d6',
      );
    });
  });

  group('BundleActionDispatcher', () {
    late _FakeBridge bridge;
    late InMemoryCredentialStore credentials;
    late PlaybackRegistry playback;
    late BundleActionDispatcher dispatcher;
    var now = DateTime(2026, 12, 27, 12);
    final delays = <Duration>[];

    setUp(() {
      bridge = _FakeBridge();
      credentials = InMemoryCredentialStore();
      playback = PlaybackRegistry.instance..resetForTesting();
      delays.clear();
      dispatcher = BundleActionDispatcher(
        bridge: bridge,
        credentials: credentials,
        playback: playback,
        clock: () => now,
        delay: (d) async => delays.add(d),
      );
    });

    test('UZN actions answer the {success,message,data} envelope', () async {
      final tabs = _envelope(
        await dispatcher.handle('queryTabs', {}, 'bundle_a'),
      );
      expect(tabs['success'], isTrue);
      expect((tabs['data'] as Map)['activeTab'], 'home');

      final switched = _envelope(
        await dispatcher.handle('switchTab', {'tab': '设置'}, 'bundle_a'),
      );
      expect(switched['success'], isTrue);
      expect(bridge.activeTab, 4);

      final byIndex = _envelope(
        await dispatcher.handle('switchTab', {'index': 2}, 'bundle_a'),
      );
      expect(byIndex['success'], isTrue);
      expect(bridge.activeTab, 2);

      final bad = _envelope(
        await dispatcher.handle('switchTab', {'tab': 'nope'}, 'bundle_a'),
      );
      expect(bad['success'], isFalse);

      final search = _envelope(
        await dispatcher.handle('openSearch', {'wd': '流浪地球'}, 'bundle_a'),
      );
      expect(search['success'], isTrue);
      expect(bridge.searched, '流浪地球');

      final detail = _envelope(
        await dispatcher.handle('openVodDetail', {
          'vodId': '42',
          'extData': {'from': 'bundle'},
        }, 'bundle_a'),
      );
      expect(detail['success'], isTrue);
      expect(bridge.detailOpt?['vodId'], '42');

      final player = _envelope(
        await dispatcher.handle('openVideoPlayer', {
          'vodId': '42',
          'progress_seconds': 90,
        }, 'bundle_a'),
      );
      expect(player['success'], isTrue);

      final info = _envelope(
        await dispatcher.handle('queryAppInfo', {}, 'bundle_a'),
      );
      expect(info['success'], isTrue);
      expect((info['data'] as Map)['app'], 'uzn');
      expect((info['data'] as Map)['extData'], isA<Map>());
    });

    test('save/queryProfile are bare values, namespaced per bundle', () async {
      final saved = await dispatcher.handle('saveProfile', {
        'token': 'secret-a',
        'nested': {'x': 1},
      }, 'bundle_a');
      expect(saved, isNull);

      final queried = await dispatcher.handle('queryProfile', {
        'token': null,
        'nested': null,
        'missing': null,
      }, 'bundle_a');
      expect(queried, {
        'token': 'secret-a',
        'nested': {'x': 1},
      });

      // Another bundle must not read bundle_a's profile.
      final other = await dispatcher.handle('queryProfile', {
        'token': null,
      }, 'bundle_b');
      expect(other, isEmpty);

      // Legacy global profile migrates on first read, then is gone.
      await credentials.save('profile_legacy', jsonEncode('old'));
      final migrated = await dispatcher.handle('queryProfile', {
        'legacy': null,
      }, 'bundle_c');
      expect(migrated, {'legacy': 'old'});
      expect(await credentials.read('profile_legacy'), isNull);
    });

    test('queryHistory asks every time', () async {
      bridge.confirmAnswer = false;
      final denied = _envelope(
        await dispatcher.handle('queryHistory', {}, 'bundle_a'),
      );
      expect(denied['success'], isFalse);

      bridge.confirmAnswer = true;
      final allowed = _envelope(
        await dispatcher.handle('queryHistory', {}, 'bundle_a'),
      );
      expect(allowed['success'], isTrue);
      expect(
        ((allowed['data'] as Map)['items'] as List).single['progress_seconds'],
        12.5,
      );
      // Two calls, two dialogs — never remembered.
      expect(bridge.confirmTitles.length, 2);
    });

    test(
      'restartSubscription: confirm each time, 250ms delay, 5s cooldown',
      () async {
        final first = _envelope(
          await dispatcher.handle('restartSubscription', {}, 'bundle_a'),
        );
        expect(first['success'], isTrue);
        expect(bridge.restartCount, 1);
        expect(delays, [const Duration(milliseconds: 250)]);

        // Immediate second restart: still asks, then cooldown rejects.
        final second = _envelope(
          await dispatcher.handle('restartSubscription', {}, 'bundle_a'),
        );
        expect(second['success'], isFalse);
        expect(second['message'], contains('太频繁'));
        expect(bridge.restartCount, 1);
        expect(bridge.confirmTitles.length, 2);

        now = now.add(const Duration(seconds: 6));
        final third = _envelope(
          await dispatcher.handle('restartSubscription', {}, 'bundle_a'),
        );
        expect(third['success'], isTrue);
        expect(bridge.restartCount, 2);

        bridge.confirmAnswer = false;
        now = now.add(const Duration(seconds: 6));
        final denied = _envelope(
          await dispatcher.handle('restartSubscription', {}, 'bundle_a'),
        );
        expect(denied['success'], isFalse);
        expect(bridge.restartCount, 2);
      },
    );

    test('external/urlPush first-time authorization is remembered', () async {
      final first = _envelope(
        await dispatcher.handle('openExternalWebview', {
          'url': 'https://example.com/login',
        }, 'bundle_a'),
      );
      expect(first['success'], isTrue);
      expect(bridge.confirmTitles.length, 1);

      final second = _envelope(
        await dispatcher.handle('openExternalWebview', {
          'url': 'https://example.com/other',
        }, 'bundle_a'),
      );
      expect(second['success'], isTrue);
      expect(bridge.confirmTitles.length, 1, reason: 'grant remembered');

      // A different bundle asks again.
      await dispatcher.handle('openExternalWebview', {
        'url': 'https://example.com/x',
      }, 'bundle_b');
      expect(bridge.confirmTitles.length, 2);

      // urlPush denial is session-remembered (no dialog spam).
      bridge.confirmAnswer = false;
      expect(
        await dispatcher.handle('urlPush', {
          'url': 'https://cdn.example.com/a.mp4',
        }, 'bundle_a'),
        isNull,
      );
      final dialogsAfterDeny = bridge.confirmTitles.length;
      await dispatcher.handle('urlPush', {
        'url': 'https://cdn.example.com/b.mp4',
      }, 'bundle_a');
      expect(bridge.confirmTitles.length, dialogsAfterDeny);
      expect(bridge.pushedUrls, isEmpty);
    });

    test('internal webview: loopback exempt, external asks once', () async {
      final loopback = _envelope(
        await dispatcher.handle('openInternalWebview', {
          'url': 'http://127.0.0.1:9988/',
        }, 'bundle_a'),
      );
      expect(loopback['success'], isTrue);
      expect(bridge.confirmTitles, isEmpty);

      final external = _envelope(
        await dispatcher.handle('openInternalWebview', {
          'url': 'https://example.com/auth',
        }, 'bundle_a'),
      );
      expect(external['success'], isTrue);
      expect(bridge.confirmTitles.length, 1);
      expect(bridge.internalUrls.length, 2);
    });

    test('classic actions stay bare; unknown answers null', () async {
      expect(
        await dispatcher.handle('toast', {'message': '你好'}, 'bundle_a'),
        isNull,
      );
      expect(bridge.toasts, ['你好']);

      expect(
        await dispatcher.handle('danmuPush', {
          'url': 'https://example.com/danmu.xml',
        }, 'bundle_a'),
        isNull,
      );
      expect(playback.pendingDanmuUrl, 'https://example.com/danmu.xml');

      expect(await dispatcher.handle('getPlayInfo', {}, 'bundle_a'), isEmpty);
      playback.update(
        const PlaybackSnapshot(
          url: 'http://127.0.0.1:1/proxy/a.mp4',
          title: '片',
          flag: '夸克',
          episodeName: '第1集',
          positionMs: 61000,
          durationMs: 3600000,
        ),
      );
      final info = await dispatcher.handle(
        'getPlayInfo',
        {},
        'bundle_a',
      ) as Map<String, dynamic>;
      expect(info['title'], '片');
      expect(info['progress_seconds'], 61.0);
      expect(info['duration'], 3600.0);

      expect(await dispatcher.handle('futureAction', {}, 'bundle_a'), isNull);
    });
  });

  group('BundleCredentialVault', () {
    test('remember strips, resolve restores, scrub covers sites', () async {
      final store = InMemoryCredentialStore();
      final vault = BundleCredentialVault(store);
      const real = 'https://user:s3cret@example.com/index.js';
      final stripped = await vault.remember(real);
      expect(stripped, 'https://example.com/index.js');
      expect(await vault.resolve(stripped), real);
      expect(
        await vault.resolve('https://example.com/plain.js'),
        'https://example.com/plain.js',
      );

      final site = SiteConfig(
        key: 'a',
        name: 'A',
        type: SiteType.catvodJs,
        apiUrl: CatPawBundleHost.buildBundleSiteUrl(real, '/spider/a/3'),
        warehouseUrl: 'https://u:p@wh.example.com/list.json',
        routeUrl: 'https://u:p@route.example.com/sub.json',
      );
      // buildBundleSiteUrl itself strips userInfo for persistence.
      expect(site.apiUrl, isNot(contains('s3cret')));
      final scrubbed = await vault.scrubSite(site);
      expect(scrubbed.warehouseUrl, isNot(contains('u:p')));
      expect(scrubbed.routeUrl, isNot(contains('u:p')));
      expect(
        await vault.resolve(scrubbed.warehouseUrl),
        'https://u:p@wh.example.com/list.json',
      );
    });
  });

  group('CatPawBundleHost external launcher (Android shape)', () {
    late Directory tempDir;
    late HttpServer server;
    late int port;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('host_graft_test_');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/config') {
          req.response.write(
            jsonEncode({
              'video': {
                'sites': [
                  {'key': 'a', 'name': 'A', 'type': 3, 'api': '/spider/a/3'},
                ],
              },
            }),
          );
        } else if (req.uri.path == '/spider/a/3/home') {
          req.response.write(jsonEncode({'class': []}));
        } else {
          req.response.statusCode = 404;
          req.response.write('{}');
        }
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    const bundleSource =
        'module.exports={start:async()=>{}};/* catServerFactory */';

    test('boots via launcher, persistent workDir survives stop', () async {
      var stopped = false;
      CatPawExternalLaunchRequest? seen;
      final workDir = Directory('${tempDir.path}/sources/data');
      final host = CatPawBundleHost(
        cacheRoot: tempDir,
        workDirResolver: (key, url) async => workDir,
        externalLauncher: (request) async {
          seen = request;
          await File('${request.workDir.path}/cookie.db')
              .writeAsString('pan-cookie');
          return CatPawExternalBundleHandle(
            port: port,
            onStop: () async => stopped = true,
            isAliveCheck: () => !stopped,
          );
        },
      );
      expect(await host.hasNodeRuntime(), isTrue);

      final config = await host.fetchConfigJson(
        'https://example.com/index.js',
        prefetchedJsSource: bundleSource,
      );
      expect(config, contains('"sites"'));
      expect(seen?.workDir.path, workDir.path);
      expect(host.runningPort('https://example.com/index.js'), port);
      expect(await host.ensureBundlePort('https://example.com/index.js'), port);

      final home = await host.callSpider(
        bundleUrl: 'https://example.com/index.js',
        spiderPath: '/spider/a/3',
        action: 'home',
      );
      expect(home, {'class': []});

      await host.stopBundle('https://example.com/index.js');
      expect(stopped, isTrue);
      // Persistent data dir is never deleted by stop/dispose.
      expect(
        File('${workDir.path}/cookie.db').readAsStringSync(),
        'pan-cookie',
      );
      expect(host.runningPort('https://example.com/index.js'), isNull);
    });

    test('md5 mismatch is refused and never cached; match boots', () async {
      var launches = 0;
      final host = CatPawBundleHost(
        cacheRoot: tempDir,
        externalLauncher: (request) async {
          launches++;
          return CatPawExternalBundleHandle(port: port, onStop: () async {});
        },
      );
      await expectLater(
        host.fetchConfigJson(
          'https://example.com/index.js',
          expectedMd5: '0' * 32,
          prefetchedJsSource: bundleSource,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('MD5 校验失败'),
          ),
        ),
      );
      expect(launches, 0);
      final cacheKey = CatPawBundleHost.bundleCacheKey(
        'https://example.com/index.js',
      );
      expect(
        File('${tempDir.path}/cupox_catpaw_cache/$cacheKey/index.js')
            .existsSync(),
        isFalse,
      );

      final goodMd5 = md5Hex(utf8.encode(bundleSource));
      final config = await host.fetchConfigJson(
        'https://example.com/index.js',
        expectedMd5: goodMd5,
        prefetchedJsSource: bundleSource,
      );
      expect(config, contains('"sites"'));
      expect(launches, 1);
      await host.disposeAll();
    });
  });

  group('desktop boot with real Node (when available)', () {
    test('runner handshake, messageToDart, persistent workDir', () async {
      final nodeBin = await CatPawBundleHost.findNodeExecutable();
      if (nodeBin == null) {
        markTestSkipped('no system Node on this machine');
        return;
      }
      final tempDir = await Directory.systemTemp.createTemp('host_graft_node_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });
      final workDir = Directory('${tempDir.path}/data');
      final actionServer = ActionServer();
      final seenActions = <(String, String)>[];
      actionServer.handler = (action, opt, bundleKey) async {
        seenActions.add((action, bundleKey));
        if (action == 'queryProfile') return {'k': 'v'};
        return null;
      };
      final dartPort = await actionServer.start();
      addTearDown(actionServer.stop);

      const bundle = r'''
const fs = require('fs');
async function start(cfg) {
  fs.writeFileSync(cfg.root + '/booted.txt', 'yes');
  const srv = globalThis.catServerFactory(async (req, res) => {
    res.writeHead(200, {'content-type': 'application/json'});
    if (req.url === '/config') {
      res.end(JSON.stringify({video:{sites:[{key:'a',name:'A',type:3,api:'/spider/a/3'}]}}));
    } else if (req.url === '/spider/a/3/home') {
      const profile = await globalThis.messageToDart({action:'queryProfile', opt:{k:1}});
      res.end(JSON.stringify({class:[], profile}));
    } else if (req.url === '/boom') {
      throw new Error('kaboom');
    } else {
      res.end('{}');
    }
  });
  srv.listen(9988);
}
module.exports = {start};
''';
      final host = CatPawBundleHost(
        cacheRoot: tempDir,
        nodeExecutableResolver: () async => nodeBin,
        workDirResolver: (key, url) async => workDir,
        environmentResolver: (key, url, dir) async => {
          'ONLY_DART_PORT': '$dartPort',
        },
      );
      final config = await host.fetchConfigJson(
        'https://example.com/index.js',
        prefetchedJsSource: bundle,
      );
      expect(config, contains('"sites"'));
      expect(File('${workDir.path}/booted.txt').existsSync(), isTrue);

      final home = await host.callSpider(
        bundleUrl: 'https://example.com/index.js',
        spiderPath: '/spider/a/3',
        action: 'home',
      ) as Map;
      expect(home['profile'], {'k': 'v'});
      expect(seenActions.single.$1, 'queryProfile');
      expect(seenActions.single.$2, startsWith('bundle_'));

      await host.disposeAll();
      expect(File('${workDir.path}/booted.txt').existsSync(), isTrue);
    });
  });

  group('MethodChannelNodeHost', () {
    const channel = MethodChannel('com.onlyyingshi.only_yingshi/node');
    final calls = <String>[];
    var nextPort = 41001;
    var failStart = false;

    setUp(() {
      calls.clear();
      failStart = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            if (call.method == 'startNode') {
              if (failStart) {
                throw PlatformException(code: 'NODE_START_FAILED');
              }
              return nextPort;
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('idempotent start, switch stops first, failure cleans up', () async {
      final host = MethodChannelNodeHost(channel);
      expect(
        await host.start(bundlePath: '/a.js', dataDir: '/data/a'),
        nextPort,
      );
      expect(
        await host.start(bundlePath: '/a.js', dataDir: '/data/a'),
        nextPort,
      );
      expect(calls.where((c) => c == 'startNode').length, 1);

      nextPort = 41002;
      expect(
        await host.start(bundlePath: '/b.js', dataDir: '/data/b'),
        nextPort,
      );
      expect(calls, contains('stopNode'));

      await host.stop();
      failStart = true;
      await expectLater(
        host.start(bundlePath: '/c.js', dataDir: '/data/c'),
        throwsA(isA<PlatformException>()),
      );
      expect(host.state, NodeHostState.stopped);
      // Failure cleanup stopped the native side for a fresh retry.
      expect(calls.last, 'stopNode');
    });
  });

  group('BundleHostGraft composition', () {
    test('desktop resolver order + persistent layout', () async {
      final tempDir = await Directory.systemTemp.createTemp('graft_desktop_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });
      final fakeNode = File('${tempDir.path}/node-bin');
      await fakeNode.writeAsString('#!/bin/sh\n');
      final graft = await BundleHostGraft.create(
        httpClient: cupo_http.HttpClient(),
        appSupportDir: tempDir,
        credentialStore: InMemoryCredentialStore(),
        forceAndroidLauncher: false,
        environmentOverride: {'ONLY_NODE_BINARY': fakeNode.path},
      );
      expect(graft.rootDir.path, endsWith('only_yingshi'));
      expect(graft.singleBundleOnly, isFalse);
      expect(await graft.host.hasNodeRuntime(), isTrue);
      expect(graft.actionServerInstance.port, isNotNull);
    });

    test('pan injection + sync-back against a bundle endpoint', () async {
      final tempDir = await Directory.systemTemp.createTemp('graft_pan_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });
      final received = <String, String>{};
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        if (req.method == 'PUT') {
          received[req.uri.path] = body;
          req.response.write('{}');
        } else if (req.uri.path == '/quark/cookie') {
          req.response.write(jsonEncode({'cookie': 'from-bundle'}));
        } else {
          req.response.statusCode = 404;
          req.response.write('{}');
        }
        await req.response.close();
      });

      final credentials = InMemoryCredentialStore();
      await credentials.save('pan_credential_quark', 'saved-quark');
      final graft = await BundleHostGraft.create(
        httpClient: cupo_http.HttpClient(),
        appSupportDir: tempDir,
        credentialStore: credentials,
        forceAndroidLauncher: false,
        environmentOverride: const {},
      );
      await graft.injectPanCredentials(server.port);
      expect(received['/quark/cookie'], contains('saved-quark'));

      await credentials.delete('pan_credential_quark');
      await graft.syncPanCredentialsFromBundle(server.port);
      expect(await credentials.read('pan_credential_quark'), 'from-bundle');
      // Provider table sanity: every provider has an endpoint.
      expect(kPanProviders.every((p) => p.endpoint.startsWith('/')), isTrue);
    });
  });

  group('BundleHostGraft platform launchers', () {
    test('Android launcher drops sidecars and probes /config', () async {
      final tempDir = await Directory.systemTemp.createTemp('graft_android_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (req.uri.path == '/') {
          // Bundle with websiteBundle: config-center SPA at root.
          req.response.headers.contentType = ContentType.html;
          req.response.write('<html><body>config</body></html>');
        } else {
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'video': {
                'sites': [
                  {'key': 'a', 'name': 'A', 'type': 3, 'api': '/spider/a/3'},
                ],
              },
            }),
          );
        }
        await req.response.close();
      });

      const channel = MethodChannel('com.onlyyingshi.only_yingshi/node');
      String? startedBundle;
      String? startedDataDir;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'startNode') {
              startedBundle = call.arguments['bundlePath'] as String;
              startedDataDir = call.arguments['dataDir'] as String;
              return server.port;
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final graft = await BundleHostGraft.create(
        httpClient: cupo_http.HttpClient(),
        appSupportDir: tempDir,
        credentialStore: InMemoryCredentialStore(),
        forceAndroidLauncher: true,
        androidNodeOverride: MethodChannelNodeHost(channel),
      );
      expect(graft.singleBundleOnly, isTrue);
      expect(await graft.host.hasNodeRuntime(), isTrue);

      final config = await graft.host.fetchConfigJson(
        'https://example.com/index.js',
        prefetchedJsSource:
            'module.exports={start:async()=>{}};/* catServerFactory */',
      );
      expect(config, contains('"sites"'));
      expect(startedBundle, endsWith('index.js'));
      final dataDir = Directory(startedDataDir!);
      expect(dataDir.path, contains('only_yingshi'));
      expect(dataDir.path, endsWith('data'));
      expect(File('${dataDir.path}/dart_port.txt').existsSync(), isTrue);
      expect(
        File('${dataDir.path}/bundle_key.txt').readAsStringSync(),
        startsWith('bundle_'),
      );
      expect(
        File('${dataDir.path}/ca-certificates.crt').lengthSync(),
        greaterThan(10000),
      );
      expect(
        await graft.ensureConfigCenterUrl('https://example.com/index.js'),
        'http://127.0.0.1:${server.port}/',
      );
      await graft.host.disposeAll();
    });

    test('desktop graft boots a real bundle end to end', () async {
      final nodeBin = await CatPawBundleHost.findNodeExecutable();
      if (nodeBin == null) {
        markTestSkipped('no system Node on this machine');
        return;
      }
      final tempDir = await Directory.systemTemp.createTemp('graft_boot_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });
      final graft = await BundleHostGraft.create(
        httpClient: cupo_http.HttpClient(),
        appSupportDir: tempDir,
        credentialStore: InMemoryCredentialStore(),
        forceAndroidLauncher: false,
        environmentOverride: {'ONLY_NODE_BINARY': nodeBin},
      );
      final actions = <String>[];
      graft.setShellHandler((action, opt, bundleKey) async {
        actions.add(action);
        return {'ok': true};
      });
      const bundle = r'''
async function start(cfg) {
  const srv = globalThis.catServerFactory(async (req, res) => {
    res.writeHead(200, {'content-type': 'application/json'});
    if (req.url === '/config') {
      await globalThis.messageToDart({action: 'toast', opt: {message: 'booted'}});
      res.end(JSON.stringify({video:{sites:[{key:'a',name:'A',type:3,api:'/spider/a/3'}]}}));
    } else {
      res.end('{}');
    }
  });
  srv.listen(9977);
}
module.exports = {start};
''';
      final config = await graft.host.fetchConfigJson(
        'https://example.com/index.js',
        prefetchedJsSource: bundle,
      );
      expect(config, contains('"sites"'));
      expect(actions, contains('toast'));
      // CA bundle materialized for NODE_EXTRA_CA_CERTS injection.
      expect(
        File('${graft.rootDir.path}/ca-certificates.crt').existsSync(),
        isTrue,
      );
      await graft.host.disposeAll();
    });
  });

  group('SourceManager graft wiring', () {
    Future<({Directory dir, StorageService storage, SourceManager manager})>
    createManager({
      bool singleBundleOnly = false,
      BundleCredentialVault? vault,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('graft_sm_');
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });
      final storage = StorageService(supportDirectory: dir);
      await storage.init();
      final manager = SourceManager(
        storage: storage,
        credentialVault: vault,
        singleBundleOnly: singleBundleOnly,
      );
      await manager.init();
      return (dir: dir, storage: storage, manager: manager);
    }

    SiteConfig bundleSite(String key, String bundleUrl) => SiteConfig(
      key: key,
      name: key,
      type: SiteType.catvodJs,
      apiUrl: CatPawBundleHost.buildBundleSiteUrl(bundleUrl, '/spider/$key/3'),
    );

    test('Android single-bundle import keeps first bundle only', () async {
      final env = await createManager(singleBundleOnly: true);
      final result = await env.manager
          .applySubscriptionResult(
            SubscriptionImportResult(
              sites: [
                bundleSite('a1', 'https://a.example.com/index.js'),
                bundleSite('a2', 'https://a.example.com/index.js'),
                bundleSite('b1', 'https://b.example.com/index.js'),
                const SiteConfig(
                  key: 'single',
                  name: 'single',
                  type: SiteType.catvodJs,
                  apiUrl: 'https://example.com/single.js',
                ),
              ],
            ),
          )
          .then((_) => env.manager.sites);
      expect(result.map((s) => s.key), ['a1', 'a2', 'single']);
      expect(env.manager.bundleUrls, ['https://a.example.com/index.js']);
      expect(env.manager.activeBundleUrl, 'https://a.example.com/index.js');
    });

    test('persisted subscription/sites carry no URL credentials', () async {
      final store = InMemoryCredentialStore();
      final vault = BundleCredentialVault(store);
      final env = await createManager(vault: vault);
      await env.manager.applySubscriptionResult(
        SubscriptionImportResult(
          sites: [
            bundleSite('a1', 'https://user:s3cret@a.example.com/index.js'),
          ],
        ),
        subscriptionUrl: 'https://user:s3cret@a.example.com/index.js.md5',
      );
      final prefs = await SharedPreferences.getInstance();
      final persisted = prefs
          .getKeys()
          .map((k) => '${prefs.get(k)}')
          .join('\n');
      expect(persisted, isNot(contains('s3cret')));
      expect(
        await vault.resolve(env.storage.subscriptionUrl),
        'https://user:s3cret@a.example.com/index.js.md5',
      );
    });
  });

  testWidgets('settings exposes config-center entries', (tester) async {
    // Quick config tile lives in TV-only quick actions; the grouped
    // settings_bundle_config_center_btn entry exists on every platform.
    CupoDeviceProfile.debugOverrideIsTv = true;
    addTearDown(CupoDeviceProfile.resetForTesting);
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('graft_settings_');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    late SourceManager manager;
    await tester.runAsync(() async {
      final storage = StorageService(supportDirectory: dir);
      await storage.init();
      manager = SourceManager(storage: storage);
      await manager.init();
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(body: SettingsPage(sourceManager: manager)),
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey('settings_quick_bundle_config')),
      findsOneWidget,
    );
    // Wide Master-Detail: config center lives in 站源与订阅 group.
    await tester.tap(find.byKey(const ValueKey('settings_group_nav_1')));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('settings_bundle_config_center_btn')),
      findsOneWidget,
    );
  });
}
