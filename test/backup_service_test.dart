import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:only_yingshi/core/sources/source_manager.dart';
import 'package:only_yingshi/ui/pages/settings_page.dart';
import 'package:only_yingshi/ui/theme/cupo_theme.dart';
import 'package:only_yingshi/core/models/playback_models.dart';
import 'package:only_yingshi/core/player/danmaku.dart';
import 'package:only_yingshi/core/storage/backup_service.dart';
import 'package:only_yingshi/core/storage/storage_service.dart';
import 'package:only_yingshi/core/update/update_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePrefs implements SharedPreferences {
  final values = <String, Object>{};

  @override
  Set<String> getKeys() => values.keys.toSet();
  @override
  bool containsKey(String key) => values.containsKey(key);
  @override
  Object? get(String key) => values[key];
  @override
  String? getString(String key) => values[key] as String?;
  @override
  bool? getBool(String key) => values[key] as bool?;
  @override
  int? getInt(String key) => values[key] as int?;
  @override
  double? getDouble(String key) => values[key] as double?;
  @override
  List<String>? getStringList(String key) =>
      (values[key] as List?)?.cast<String>();

  Future<bool> _set(String key, Object value) async {
    values[key] = value;
    return true;
  }

  @override
  Future<bool> setString(String key, String value) => _set(key, value);
  @override
  Future<bool> setBool(String key, bool value) => _set(key, value);
  @override
  Future<bool> setInt(String key, int value) => _set(key, value);
  @override
  Future<bool> setDouble(String key, double value) => _set(key, value);
  @override
  Future<bool> setStringList(String key, List<String> value) =>
      _set(key, value);
  @override
  Future<bool> remove(String key) async {
    values.remove(key);
    return true;
  }

  @override
  Future<bool> clear() async {
    values.clear();
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<StorageService> _storage() async {
  final dir = await Directory.systemTemp.createTemp('backup_test_');
  final storage = StorageService(
    preferences: _FakePrefs(),
    supportDirectory: dir,
  );
  await storage.init();
  return storage;
}

WatchHistoryItem _history(String id, int updatedAt, {int positionMs = 1000}) =>
    WatchHistoryItem(
      vodKey: 'site::$id',
      siteKey: 'site',
      siteName: '站',
      vodId: id,
      title: '片$id',
      positionMs: positionMs,
      durationMs: 60000,
      updatedAt: updatedAt,
    );

FavoriteItem _favorite(String id, int addedAt) => FavoriteItem(
  vodKey: 'site::$id',
  siteKey: 'site',
  siteName: '站',
  vodId: id,
  title: '片$id',
  addedAt: addedAt,
);

const _secretCookie = 'SECRET_COOKIE_VALUE_123';
const _secretPass = 'SECRET_SUB_PASSWORD';

Future<StorageService> _seeded() async {
  final storage = await _storage();
  await storage.upsertWatchHistory(_history('a', 100000));
  await storage.addFavorite(_favorite('a', 1000));
  await storage.setSubscriptionUrl(
    'https://user:$_secretPass@host.example/sub.json',
  );
  await storage.setStringSetting(
    'subscriptions.saved_json',
    jsonEncode([
      {
        'url': 'https://user:$_secretPass@host.example/sub.json',
        'name': 'host.example',
        'sites': [],
        'multiRepo': null,
      },
      {
        'url': 'file:///data/localpkg/index.js',
        'name': '本地包甲',
        'sites': [
          {'key': 'x'},
        ],
        'multiRepo': null,
      },
    ]),
  );
  await storage.setDanmakuSettings(
    const DanmakuSettings(
      customApis: [DanmakuApiSource(name: '甲', url: 'https://dm.example/api')],
    ),
  );
  await storage.setBoolSetting('theme.dark', true);
  await storage.setQuarkCookie(_secretCookie);
  await storage.setTmdbToken('SECRET_TMDB_TOKEN');
  return storage;
}

void main() {
  group('backup export', () {
    test('default export carries no credentials in plaintext', () async {
      final storage = await _seeded();
      final result = await BackupService(storage).export();

      expect(result.hasEncryptedSection, isFalse);
      expect(result.json, isNot(contains(_secretCookie)));
      expect(result.json, isNot(contains(_secretPass)));
      expect(result.json, isNot(contains('SECRET_TMDB_TOKEN')));
      expect(result.strippedCredentialCount, greaterThanOrEqualTo(1));
      expect(result.localPackageNames, contains('本地包甲'));

      final doc = jsonDecode(result.json) as Map<String, dynamic>;
      expect(doc['backupVersion'], 2);
      expect(doc['appVersion'], kAppVersion);
      final sections = doc['sections'] as Map<String, dynamic>;
      expect(
        sections.keys,
        containsAll([
          'history',
          'favorites',
          'subscriptions',
          'danmaku',
          'settings',
        ]),
      );
      // Local package: reference only, no site snapshot packed.
      final saved =
          (sections['subscriptions'] as Map)['saved'] as List<dynamic>;
      final local = saved.whereType<Map>().firstWhere(
        (r) => r['localPackage'] == true,
      );
      expect(local.containsKey('sites'), isFalse);
      // Settings category must not smuggle saved subscriptions.
      final settings = sections['settings'] as Map;
      expect(
        settings.keys.any((k) => '$k'.contains('subscriptions.saved')),
        isFalse,
      );
    });

    test('category selection limits sections', () async {
      final storage = await _seeded();
      final result = await BackupService(storage)
          .export(categories: {BackupCategory.favorites});
      final sections = (jsonDecode(result.json) as Map)['sections'] as Map;
      expect(sections.keys, ['favorites']);
      expect(result.counts, {BackupCategory.favorites: 1});
    });

    test(
      'credentials switch with nothing to protect stays plaintext',
      () async {
        final storage = await _storage();
        final result = await BackupService(storage).export(
          includeCredentials: true,
          password: 'correct horse',
          kdfIterations: 1000,
        );
        expect(result.hasEncryptedSection, isFalse);
        expect(result.credentialsRequestedButEmpty, isTrue);
      },
    );
  });

  group('encrypted credentials', () {
    Future<({String json, Map<String, String> pan, List<String> remembered})>
    exportEncrypted() async {
      final storage = await _seeded();
      final result =
          await BackupService(
            storage,
            hooks: BackupCredentialHooks(
              readPanCredentials: () async => {'115': 'SECRET_115_COOKIE'},
              resolveCredentialUrl: (stripped) async =>
                  'https://user:$_secretPass@host.example/sub.json',
            ),
          ).export(
            includeCredentials: true,
            password: 'correct horse',
            kdfIterations: 1000,
          );
      expect(result.hasEncryptedSection, isTrue);
      expect(result.json, isNot(contains(_secretCookie)));
      expect(result.json, isNot(contains('SECRET_115_COOKIE')));
      expect(result.json, isNot(contains(_secretPass)));
      return (
        json: result.json,
        pan: <String, String>{},
        remembered: <String>[],
      );
    }

    test('round trip restores pan cookies, tmdb and credential urls', () async {
      final exported = await exportEncrypted();
      final target = await _storage();
      final pan = <String, String>{};
      final remembered = <String>[];
      final service = BackupService(
        target,
        hooks: BackupCredentialHooks(
          writePanCredentials: (values) async => pan.addAll(values),
          rememberCredentialUrl: (url) async => remembered.add(url),
        ),
      );
      final preview = service.parse(exported.json);
      expect(preview.hasEncryptedSection, isTrue);
      final result = await service.import(preview, password: 'correct horse');

      expect(result.credentialStatus, BackupCredentialStatus.restored);
      expect(pan['115'], 'SECRET_115_COOKIE');
      expect(pan['quark'], _secretCookie);
      expect(target.quarkCookie, _secretCookie);
      expect(target.tmdbToken, 'SECRET_TMDB_TOKEN');
      expect(remembered.join(), contains(_secretPass));
      expect(target.getWatchHistory(), hasLength(1));
      expect(target.getFavorites(), hasLength(1));
      // Plaintext subscription stays stripped in prefs.
      expect(target.subscriptionUrl, isNot(contains(_secretPass)));
      expect(result.localPackagesNeedingReimport, contains('本地包甲'));
    });

    test('wrong password skips only the credential section', () async {
      final exported = await exportEncrypted();
      final target = await _storage();
      final service = BackupService(target);
      final result = await service.import(
        service.parse(exported.json),
        password: 'wrong password',
      );
      expect(result.credentialStatus, BackupCredentialStatus.wrongPassword);
      expect(target.getWatchHistory(), hasLength(1));
      expect(target.quarkCookie, isEmpty);
      expect(target.tmdbToken, isEmpty);
    });

    test(
      'no password skips credentials, tampered ciphertext rejected',
      () async {
        final exported = await exportEncrypted();
        final target = await _storage();
        final service = BackupService(target);
        final skipped = await service.import(service.parse(exported.json));
        expect(
          skipped.credentialStatus,
          BackupCredentialStatus.skippedNoPassword,
        );

        final doc = jsonDecode(exported.json) as Map<String, dynamic>;
        final encrypted = doc['encrypted'] as Map<String, dynamic>;
        final cipher = base64Decode(encrypted['ciphertext'] as String);
        cipher[0] ^= 0xFF;
        encrypted['ciphertext'] = base64Encode(cipher);
        final tampered = await BackupService(await _storage()).import(
          BackupService(await _storage()).parse(jsonEncode(doc)),
          password: 'correct horse',
        );
        expect(tampered.credentialStatus, BackupCredentialStatus.wrongPassword);
      },
    );
  });

  group('merge import', () {
    test('history merge keeps newer progress and tombstones win', () async {
      final source = await _storage();
      await source.upsertWatchHistory(_history('a', 1000, positionMs: 5000));
      await source.upsertWatchHistory(_history('b', 1000));
      final json = (await BackupService(source).export()).json;

      final target = await _storage();
      // Local progress for a is newer; b was deleted locally after backup.
      await target.upsertWatchHistory(_history('a', 2000, positionMs: 9000));
      await target.upsertWatchHistory(_history('b', 500));
      await target.removeWatchHistory('site::b');

      final service = BackupService(target);
      await service.import(service.parse(json));
      final history = target.getWatchHistory();
      expect(history.map((h) => h.vodId), ['a']);
      expect(history.single.positionMs, 9000);
    });

    test('favorites/danmaku/subscriptions/settings merge rules', () async {
      final source = await _seeded();
      final json = (await BackupService(source).export()).json;

      final target = await _storage();
      await target.addFavorite(_favorite('a', 500)); // older than backup
      await target.addFavorite(_favorite('local', 3000));
      await target.setDanmakuSettings(
        const DanmakuSettings(
          customApis: [
            DanmakuApiSource(
              name: '本地名',
              url: 'https://dm.example/api',
              enabled: false,
            ),
          ],
        ),
      );
      await target.setSubscriptionUrl('https://current.example/sub.json');
      await target.setBoolSetting('theme.dark', false); // already set locally

      final service = BackupService(target);
      final result = await service.import(service.parse(json));

      final favorites = target.getFavorites();
      expect(favorites.map((f) => f.vodId), containsAll(['a', 'local']));
      expect(
        favorites.firstWhere((f) => f.vodId == 'a').addedAt,
        1000,
        reason: 'same vodKey keeps newer addedAt',
      );
      final apis = target.danmakuSettings.customApis;
      expect(apis, hasLength(1));
      expect(apis.single.enabled, isFalse, reason: 'local enabled state wins');
      expect(
        target.subscriptionUrl,
        'https://current.example/sub.json',
        reason: 'merge must not switch current subscription',
      );
      expect(target.boolSetting('theme.dark'), isFalse);
      expect(result.skippedSettingsKeys, greaterThanOrEqualTo(1));
      expect(result.subscriptionsChanged, isTrue);
    });
  });

  group('overwrite import', () {
    test('replaces data and writes a rollback snapshot first', () async {
      final source = await _seeded();
      final json = (await BackupService(source).export()).json;

      final target = await _storage();
      await target.upsertWatchHistory(_history('local', 9999));
      await target.setBoolSetting('theme.dark', false);
      await target.setBoolSetting('only.local', true);

      final service = BackupService(target);
      final result = await service.import(
        service.parse(json),
        mode: BackupImportMode.overwrite,
      );

      expect(result.rollbackPath, isNotNull);
      final rollback = File(result.rollbackPath!);
      expect(rollback.existsSync(), isTrue);
      final rollbackDoc =
          jsonDecode(await rollback.readAsString()) as Map<String, dynamic>;
      expect(rollbackDoc['backupVersion'], 2);
      expect(
        rollbackDoc.toString(),
        isNot(contains(_secretCookie)),
        reason: 'rollback snapshot carries no credentials',
      );

      expect(target.getWatchHistory().map((h) => h.vodId), ['a']);
      expect(target.boolSetting('theme.dark'), isTrue);
      expect(target.hasSetting('only.local'), isFalse);
      expect(target.subscriptionUrl, 'https://host.example/sub.json');
    });
  });

  group('v1 compatibility and validation', () {
    test(
      'v1 flat dump imports, sensitive keys dropped, urls scrubbed',
      () async {
        final v1 = jsonEncode({
          'app': 'OnlyYingShi',
          'backupVersion': 1,
          'exportedAt': '2026-12-20T00:00:00.000',
          'data': {
            'cupox.watch_history_json': jsonEncode([
              _history('a', 1000).toJson(),
            ]),
            'cupox.favorites_json': jsonEncode([_favorite('a', 1000).toJson()]),
            'cupox.multi_repo_config_json': jsonEncode({
              'rootUrl': 'https://user:$_secretPass@host.example/root.json',
              'storeHouses': [],
              'routes': [],
            }),
            'cupox.quark_cookie': _secretCookie,
            'cupox.tmdb_token': 'SECRET_TMDB_TOKEN',
            'cupox.lan_sync_device_id': 'device-123',
            'cupox.setting.theme.dark': true,
            'unknown.key': 'x',
          },
        });
        final target = await _storage();
        final service = BackupService(target);
        final preview = service.parse(v1);
        expect(preview.backupVersion, 1);
        expect(preview.skippedKeyCount, 4);
        await service.import(preview);
        expect(target.getWatchHistory(), hasLength(1));
        expect(target.getFavorites(), hasLength(1));
        expect(target.quarkCookie, isEmpty);
        expect(target.tmdbToken, isEmpty);
        expect(target.boolSetting('theme.dark'), isTrue);
        expect(
          target.rawPref('cupox.multi_repo_config_json').toString(),
          isNot(contains(_secretPass)),
        );
      },
    );

    test('bad files are rejected with clear errors', () async {
      final service = BackupService(await _storage());
      expect(() => service.parse('not json'), throwsFormatException);
      expect(
        () => service.parse('{"app":"Other","backupVersion":2,"sections":{}}'),
        throwsFormatException,
      );
      expect(
        () => service.parse(
          '{"app":"OnlyYingShi","backupVersion":3,"sections":{}}',
        ),
        throwsFormatException,
      );
      expect(
        () => service.parse('{"app":"OnlyYingShi","backupVersion":2}'),
        throwsFormatException,
      );
      final deep =
          '{"app":"OnlyYingShi","backupVersion":2,"sections":'
          '${'{"a":' * 80}1${'}' * 80}}';
      expect(() => service.parse(deep), throwsFormatException);
      final huge = 'x' * (BackupService.maxBackupBytes + 1);
      expect(() => service.parse(huge), throwsFormatException);
    });
  });

  testWidgets(
    'settings backup group opens export dialog, cookie off by default',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final dir = Directory.systemTemp.createTempSync('backup_widget_');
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
      // Wide Master-Detail: 备份与恢复 is the group before 关于与更新.
      await tester.tap(find.byKey(const ValueKey('settings_group_nav_5')));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('settings_backup_export_row')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings_backup_import_row')),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey('settings_backup_export_row')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('settings_backup_export_row')),
      );
      await tester.pumpAndSettle();
      for (final category in BackupCategory.values) {
        expect(
          find.byKey(ValueKey('backup_export_${category.name}')),
          findsOneWidget,
        );
      }
      final cookieSwitch = tester.widget<SwitchListTile>(
        find.byKey(const ValueKey('backup_export_credentials_switch')),
      );
      expect(cookieSwitch.value, isFalse);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    },
  );
}
