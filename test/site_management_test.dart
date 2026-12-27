// 站源管理真功能：启停 / 改名 / 拖拽排序 / 删除墓碑的持久化与
// 刷新保留、聚合搜索站点集与顺序、跨订阅共享网盘 Cookie 开/关。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/models/site_config.dart';
import 'package:only_yingshi/core/models/vod_item.dart';
import 'package:only_yingshi/core/sources/catvod_js_engine.dart';
import 'package:only_yingshi/core/sources/source_manager.dart';
import 'package:only_yingshi/core/storage/storage_service.dart';
import 'package:only_yingshi/core/utils/http_client.dart' as cupo_http;
import 'package:only_yingshi/host/bundle_host_graft.dart';
import 'package:only_yingshi/host/credential_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

SiteConfig _site(String key, String name, int order) => SiteConfig(
  key: key,
  name: name,
  type: SiteType.catvodJs,
  apiUrl: 'https://example.com/$key.js',
  order: order,
);

List<SiteConfig> _subscription() => [
  _site('a', '甲站', 0),
  _site('b', '乙站', 1),
  _site('c', '丙站', 2),
];

class _FakeEngine extends CatVodJsEngine {
  final searched = <String>[];

  @override
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    bool quick = false,
    int page = 1,
  }) async {
    searched.add(site.key);
    return [
      VodItem(id: '1', siteKey: site.key, siteName: site.name, title: keyword),
    ];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Real loopback HTTP for the bundle endpoint (binding mocks it).
  final priorOverrides = HttpOverrides.current;
  HttpOverrides.global = null;
  tearDownAll(() => HttpOverrides.global = priorOverrides);

  group('site management overrides', () {
    late Directory dir;
    late _FakeEngine engine;
    late SourceManager manager;

    Future<SourceManager> restart() async {
      final restored = SourceManager(
        storage: StorageService(supportDirectory: dir),
        catvodJsEngine: engine,
      );
      addTearDown(restored.dispose);
      await restored.init();
      return restored;
    }

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      dir = await Directory.systemTemp.createTemp('site_mgmt_');
      engine = _FakeEngine();
      manager = SourceManager(
        storage: StorageService(supportDirectory: dir),
        catvodJsEngine: engine,
      );
      await manager.init();
      await manager.applySubscriptionResult(
        SubscriptionImportResult(sites: _subscription()),
        subscriptionUrl: 'https://example.com/sub.json',
        activateFirstSite: true,
      );
    });

    tearDown(() async {
      manager.dispose();
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    test('disable/rename/reorder/delete survive refresh and restart', () async {
      await manager.setSiteEnabled('b', false);
      expect(await manager.renameSite('a', '我的甲站'), isTrue);
      // Drag 丙 to front: c, a, b.
      await manager.reorderSites([
        manager.sites.firstWhere((s) => s.key == 'c'),
        manager.sites.firstWhere((s) => s.key == 'a'),
        manager.sites.firstWhere((s) => s.key == 'b'),
      ]);
      await manager.removeSite('b');
      expect(manager.sites.map((s) => s.key), ['c', 'a']);
      expect(manager.deletedSiteCount, 1);

      // Subscription refresh replaces the list wholesale with upstream
      // defaults; user edits must be re-applied, b stays deleted.
      await manager.applySubscriptionResult(
        SubscriptionImportResult(sites: _subscription()),
        subscriptionUrl: 'https://example.com/sub.json',
      );
      expect(manager.sites.map((s) => s.key), ['c', 'a']);
      expect(manager.sites.last.name, '我的甲站');
      expect(manager.sites.last.nameOverridden, isTrue);
      expect(manager.originalSiteName(manager.sites.last), '甲站');

      final restored = await restart();
      expect(restored.sites.map((s) => s.key), ['c', 'a']);
      expect(restored.sites.last.name, '我的甲站');
      expect(restored.deletedSiteCount, 1);

      // Restore lifts the tombstone; next refresh brings b back, still
      // disabled (its enable override was kept) and after the
      // user-ordered block.
      expect(await restored.restoreDeletedSites(), 1);
      await restored.applySubscriptionResult(
        SubscriptionImportResult(sites: _subscription()),
        subscriptionUrl: 'https://example.com/sub.json',
      );
      expect(restored.sites.map((s) => s.key), ['c', 'a', 'b']);
      expect(restored.sites.last.enabled, isFalse);
    });

    test('rename back to original clears the override', () async {
      await manager.renameSite('a', '别名');
      expect(manager.sites.first.name, '别名');
      expect(await manager.restoreSiteName('a'), isTrue);
      expect(manager.sites.first.name, '甲站');
      expect(manager.sites.first.nameOverridden, isFalse);
      expect(await manager.renameSite('a', '  '), isFalse);
      // Pseudo-site names are refused both ways.
      expect(await manager.renameSite('a', '配置中心'), isFalse);
      expect(manager.sites.first.name, '甲站');
      expect(manager.sites.first.isContentSite, isTrue);
    });

    test('disabled and deleted sites leave aggregate search; drag order '
        'schedules the rest', () async {
      await manager.setSiteEnabled('b', false);
      engine.searched.clear();
      var chunks = await manager
          .aggregateSearch('片名', concurrency: 1)
          .where((c) => !c.completed)
          .toList();
      expect(chunks.map((c) => c.siteKey), ['a', 'c']);
      expect(engine.searched, ['a', 'c']);

      // Drag c before a: scheduling + chunk order follow.
      await manager.reorderSites([
        manager.sites.firstWhere((s) => s.key == 'c'),
        manager.sites.firstWhere((s) => s.key == 'a'),
        manager.sites.firstWhere((s) => s.key == 'b'),
      ]);
      engine.searched.clear();
      chunks = await manager
          .aggregateSearch('片名', concurrency: 1)
          .where((c) => !c.completed)
          .toList();
      expect(chunks.map((c) => c.siteKey), ['c', 'a']);
      expect(chunks.first.siteName, '丙站');
      expect(chunks.first.siteOrder, lessThan(chunks.last.siteOrder));

      await manager.removeSite('c');
      engine.searched.clear();
      chunks = await manager
          .aggregateSearch('片名', concurrency: 1)
          .where((c) => !c.completed)
          .toList();
      expect(chunks.map((c) => c.siteKey), ['a']);
    });

    test('disabling/deleting the active site falls back to an enabled '
        'content site', () async {
      expect(manager.activeSite?.key, 'a');
      await manager.setSiteEnabled('a', false);
      expect(manager.activeSite?.key, 'b');
      // A disabled site cannot be set active again.
      await manager.setActiveSite('a');
      expect(manager.activeSite?.key, 'b');
      await manager.removeSite('b');
      expect(manager.activeSite?.key, 'c');
      await manager.removeSite('c');
      // Only disabled a remains: Douban discovery, never a disabled site.
      expect(manager.activeSite?.key, isNot('a'));
      expect(manager.allBrowsableSites.map((s) => s.key), isNot(contains('a')));
    });

    test('new sites on refresh append after the user-ordered block', () async {
      await manager.reorderSites([
        manager.sites.firstWhere((s) => s.key == 'b'),
        manager.sites.firstWhere((s) => s.key == 'a'),
        manager.sites.firstWhere((s) => s.key == 'c'),
      ]);
      await manager.applySubscriptionResult(
        SubscriptionImportResult(
          sites: [..._subscription(), _site('d', '丁站', 3)],
        ),
        subscriptionUrl: 'https://example.com/sub.json',
      );
      expect(manager.sites.map((s) => s.key), ['b', 'a', 'c', 'd']);
    });
  });

  group('cross-subscription pan cookie sharing', () {
    late Directory dir;
    late HttpServer server;
    late Map<String, String> received;
    late InMemoryCredentialStore credentials;
    late StorageService storage;

    Future<BundleHostGraft> makeGraft() => BundleHostGraft.create(
      httpClient: cupo_http.HttpClient(),
      storage: storage,
      appSupportDir: dir,
      credentialStore: credentials,
      forceAndroidLauncher: false,
      environmentOverride: const {},
    );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      dir = await Directory.systemTemp.createTemp('cookie_share_');
      storage = StorageService(supportDirectory: dir);
      await storage.init();
      credentials = InMemoryCredentialStore();
      received = {};
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        if (req.method == 'PUT' || req.method == 'POST') {
          received[req.uri.path] = body;
          req.response.write('{}');
        } else if (req.uri.path == '/quark/cookie') {
          req.response.write(jsonEncode({'cookie': 'bundle-login'}));
        } else {
          req.response.statusCode = 404;
          req.response.write('{}');
        }
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
      if (dir.existsSync()) await dir.delete(recursive: true);
    });

    test('sharing defaults ON: pool credential reused by any bundle, '
        'login syncs back to the pool', () async {
      expect(storage.sharePanCookieAcrossSubscriptions, isTrue);
      await credentials.save('pan_credential_quark', 'shared-secret');
      final graft = await makeGraft();
      await graft.injectPanCredentials(server.port, bundleKey: 'bundleB');
      expect(received['/quark/cookie'], contains('shared-secret'));

      await credentials.delete('pan_credential_quark');
      await graft.syncPanCredentialsFromBundle(server.port);
      expect(await credentials.read('pan_credential_quark'), 'bundle-login');
      // Also kept under the bundle namespace for a later OFF period.
      expect(
        await credentials.read('pan_credential_quark@bundleB'),
        'bundle-login',
      );
    });

    test('sharing OFF: other subscriptions get nothing, own namespace '
        'still works, sync-back stays isolated', () async {
      await storage.setSharePanCookieAcrossSubscriptions(false);
      await credentials.save('pan_credential_quark', 'shared-secret');
      await storage.setQuarkCookie('shell-secret');
      final graft = await makeGraft();

      // Bundle B never receives the shared pool or the shell cookie.
      await graft.injectPanCredentials(server.port, bundleKey: 'bundleB');
      expect(received.containsKey('/quark/cookie'), isFalse);

      // Login inside bundle B syncs only to B's namespace.
      await graft.syncPanCredentialsFromBundle(server.port);
      expect(await credentials.read('pan_credential_quark'), 'shared-secret');
      expect(
        await credentials.read('pan_credential_quark@bundleB'),
        'bundle-login',
      );

      // B reuses its own login on next start; bundle C still gets none.
      received.clear();
      await graft.injectPanCredentials(server.port, bundleKey: 'bundleB');
      expect(received['/quark/cookie'], contains('bundle-login'));
      received.clear();
      await graft.injectPanCredentials(server.port, bundleKey: 'bundleC');
      expect(received.containsKey('/quark/cookie'), isFalse);
    });

    test('turning sharing back ON promotes the per-bundle login into '
        'the shared pool', () async {
      await storage.setSharePanCookieAcrossSubscriptions(false);
      final graft = await makeGraft();
      await graft.injectPanCredentials(server.port, bundleKey: 'bundleB');
      await graft.syncPanCredentialsFromBundle(server.port);
      expect(await credentials.read('pan_credential_quark'), isNull);

      await storage.setSharePanCookieAcrossSubscriptions(true);
      received.clear();
      await graft.injectPanCredentials(server.port, bundleKey: 'bundleB');
      expect(received['/quark/cookie'], contains('bundle-login'));
      expect(await credentials.read('pan_credential_quark'), 'bundle-login');

      // Now a different subscription reuses it.
      received.clear();
      await graft.injectPanCredentials(server.port, bundleKey: 'bundleC');
      expect(received['/quark/cookie'], contains('bundle-login'));
    });
  });
}
