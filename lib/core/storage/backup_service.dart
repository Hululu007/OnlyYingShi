/// Free backup export/import (v1.2.3, design: docs/BACKUP-DESIGN-v1.2.3.md).
///
/// Format v2: plaintext JSON sections the user can inspect, plus an
/// optional encrypted section (PBKDF2-HMAC-SHA256 + AES-256-GCM) that is
/// the ONLY place credentials may appear:
/// * pan-drive cookies/tokens (all eight providers),
/// * the TMDB token,
/// * subscription/bundle URLs carrying `user:pass@` (stored as
///   stripped -> real pairs; plaintext sections only ever hold the
///   stripped form).
///
/// The credential switch defaults OFF: the file then contains no secret
/// at all and is safe to share/store anywhere. Import defaults to merge
/// (history goes through [StorageService.reconcileWatchHistory] so newer
/// progress and delete tombstones win); overwrite first writes a
/// rollback snapshot of the current data into the app support directory.
///
/// v1 backups (flat SharedPreferences dump, no UI ever shipped) remain
/// importable: keys are classified into the same sections, sensitive /
/// device keys are dropped.
///
/// Secrets are never logged and never echoed in errors or summaries —
/// only counts leave this class.
library;

import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import '../live/live_models.dart';
import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../player/danmaku.dart';
import '../update/update_service.dart';
import 'storage_service.dart';

enum BackupCategory { history, favorites, subscriptions, danmaku, settings }

extension BackupCategoryLabel on BackupCategory {
  String get label => switch (this) {
    BackupCategory.history => '历史与进度',
    BackupCategory.favorites => '追剧',
    BackupCategory.subscriptions => '订阅',
    BackupCategory.danmaku => '弹幕 API',
    BackupCategory.settings => '设置',
  };
}

enum BackupImportMode { merge, overwrite }

enum BackupCredentialStatus { none, restored, wrongPassword, skippedNoPassword }

/// Adapter hooks into platform secure storage, supplied by the UI layer
/// (host graft). All optional: without them pan cookies cannot be
/// read/written and credential URLs stay stripped.
class BackupCredentialHooks {
  const BackupCredentialHooks({
    this.readPanCredentials,
    this.writePanCredentials,
    this.resolveCredentialUrl,
    this.rememberCredentialUrl,
  });

  /// providerId -> credential value (shared pool).
  final Future<Map<String, String>> Function()? readPanCredentials;
  final Future<void> Function(Map<String, String> values)? writePanCredentials;

  /// stripped URL -> real URL (with userInfo) or null/unchanged.
  final Future<String?> Function(String strippedUrl)? resolveCredentialUrl;

  /// Persist a real credential URL into secure storage (vault).
  final Future<void> Function(String realUrl)? rememberCredentialUrl;
}

class BackupExportResult {
  const BackupExportResult({
    required this.json,
    required this.fileName,
    required this.counts,
    required this.strippedCredentialCount,
    required this.localPackageNames,
    required this.hasEncryptedSection,
    required this.credentialsRequestedButEmpty,
  });

  final String json;
  final String fileName;
  final Map<BackupCategory, int> counts;

  /// URLs whose embedded account/password was NOT carried into the
  /// plaintext sections (switch off, or unresolvable). With the switch
  /// on they travel inside the encrypted section instead.
  final int strippedCredentialCount;

  /// Local-package subscriptions referenced by name only; the package
  /// file itself is never packed into the backup.
  final List<String> localPackageNames;
  final bool hasEncryptedSection;
  final bool credentialsRequestedButEmpty;
}

class BackupPreview {
  const BackupPreview({
    required this.backupVersion,
    required this.appVersion,
    required this.exportedAt,
    required this.counts,
    required this.hasEncryptedSection,
    required this.localPackageNames,
    required this.sections,
    required this.encrypted,
    required this.skippedKeyCount,
  });

  final int backupVersion;
  final String appVersion;
  final String exportedAt;
  final Map<BackupCategory, int> counts;
  final bool hasEncryptedSection;
  final List<String> localPackageNames;
  final Map<String, dynamic> sections;
  final Map<String, dynamic>? encrypted;

  /// v1 only: sensitive/device/unknown keys dropped during classify.
  final int skippedKeyCount;
}

class BackupImportResult {
  const BackupImportResult({
    required this.mode,
    required this.appliedCounts,
    required this.skippedSettingsKeys,
    required this.credentialStatus,
    required this.localPackagesNeedingReimport,
    required this.subscriptionsChanged,
    this.rollbackPath,
  });

  final BackupImportMode mode;
  final Map<BackupCategory, int> appliedCounts;

  /// Merge mode: settings keys already set locally (local wins).
  final int skippedSettingsKeys;
  final BackupCredentialStatus credentialStatus;
  final List<String> localPackagesNeedingReimport;

  /// Caller should reload the catalog (SourceManager.init) when true.
  final bool subscriptionsChanged;
  final String? rollbackPath;
}

class BackupService {
  BackupService(this.storage, {this.hooks = const BackupCredentialHooks()});

  final StorageService storage;
  final BackupCredentialHooks hooks;

  static const int currentBackupVersion = 2;
  static const int maxBackupBytes = 20 * 1024 * 1024;
  static const int defaultKdfIterations = 200000;
  static const String _savedSubscriptionsKey = 'subscriptions.saved_json';

  /// Pref keys that belong to the settings category (besides
  /// `cupox.setting.*`). Anything not listed and not a category key is
  /// never exported — unknown future keys might be sensitive.
  static const Set<String> _settingsPrefKeys = {
    'cupox.player.hardware_decode',
    'cupox.player.default_speed',
    'cupox.player.aspect_ratio_mode',
    'cupox.player.preferred_audio_lang',
    'cupox.player.preferred_subtitle_lang',
    'cupox.player.subtitle_scale',
    'cupox.player.subtitle_bottom_margin',
    'cupox.player.audio_channel_mode',
    'cupox.nav_auto_hide',
    'cupox.douban_scrape_enabled',
    'cupox.lan_history_sync_enabled',
    'cupox.search_history',
  };

  static bool isSettingsPrefKey(String key) {
    if (_settingsPrefKeys.contains(key)) return true;
    if (!key.startsWith('cupox.setting.')) return false;
    final rest = key.substring('cupox.setting.'.length);
    // Saved subscriptions live under the setting prefix but belong to
    // the subscriptions category; legacy danmaku.* rows belong to the
    // danmaku category.
    return rest != _savedSubscriptionsKey && !rest.startsWith('danmaku.');
  }

  static String backupFileName(DateTime now) {
    String two(int v) => v.toString().padLeft(2, '0');
    return 'OnlyYingShi-backup-${now.year}${two(now.month)}${two(now.day)}'
        '-${two(now.hour)}${two(now.minute)}.json';
  }

  // -------------------------------------------------------------------------
  // Export
  // -------------------------------------------------------------------------

  Future<BackupExportResult> export({
    Set<BackupCategory> categories = const {
      BackupCategory.history,
      BackupCategory.favorites,
      BackupCategory.subscriptions,
      BackupCategory.danmaku,
      BackupCategory.settings,
    },
    bool includeCredentials = false,
    String? password,
    int kdfIterations = defaultKdfIterations,
    DateTime? now,
  }) async {
    if (includeCredentials && (password == null || password.isEmpty)) {
      throw ArgumentError('包含网盘 Cookie 时必须设置备份密码');
    }
    final sections = <String, dynamic>{};
    final counts = <BackupCategory, int>{};
    final localPackages = <String>[];

    if (categories.contains(BackupCategory.history)) {
      final items = storage.getWatchHistory();
      sections['history'] = {
        'items': [for (final i in items) i.toJson()],
        'tombstones': storage.getWatchHistoryTombstones(),
        'vodSkip': _decodeMap(storage.vodSkipSettingsJson),
      };
      counts[BackupCategory.history] = items.length;
    }
    if (categories.contains(BackupCategory.favorites)) {
      final favorites = storage.getFavorites();
      sections['favorites'] = [for (final f in favorites) f.toJson()];
      counts[BackupCategory.favorites] = favorites.length;
    }
    if (categories.contains(BackupCategory.subscriptions)) {
      final subs = _collectSubscriptions(localPackages);
      sections['subscriptions'] = subs;
      counts[BackupCategory.subscriptions] =
          (subs['saved'] as List).length +
          ((subs['currentUrl'] as String).isNotEmpty ? 1 : 0);
    }
    if (categories.contains(BackupCategory.danmaku)) {
      final danmaku = storage.danmakuSettings;
      sections['danmaku'] = danmaku.toJson();
      counts[BackupCategory.danmaku] = danmaku.customApis.length;
    }
    if (categories.contains(BackupCategory.settings)) {
      final settings = <String, dynamic>{};
      for (final key in storage.prefKeys) {
        if (isSettingsPrefKey(key)) settings[key] = storage.rawPref(key);
      }
      sections['settings'] = settings;
      counts[BackupCategory.settings] = settings.length;
    }

    // Scrub embedded credentials from every plaintext section. The
    // stripped URLs are collected so the encrypted section can carry
    // the real forms when the switch is on.
    final strippedUrls = <String>{};
    var strippedCount = 0;
    Object? scrub(Object? value) {
      if (value is String) {
        final uri = Uri.tryParse(value.trim());
        if (uri != null &&
            uri.userInfo.isNotEmpty &&
            (uri.scheme == 'http' || uri.scheme == 'https')) {
          strippedCount++;
          final stripped = uri.replace(userInfo: '').toString();
          strippedUrls.add(stripped);
          return stripped;
        }
        return value;
      }
      if (value is List) return [for (final e in value) scrub(e)];
      if (value is Map) {
        return {for (final e in value.entries) '${e.key}': scrub(e.value)};
      }
      return value;
    }

    final scrubbedSections = scrub(sections) as Map<String, dynamic>;

    Map<String, dynamic>? encrypted;
    var credentialsEmpty = false;
    if (includeCredentials) {
      final payload = await _collectSecrets(strippedUrls);
      if (payload.isEmpty) {
        credentialsEmpty = true;
      } else {
        encrypted = await _encryptPayload(
          payload,
          password!,
          iterations: kdfIterations,
        );
        // Carried inside the encrypted section: not "left behind".
        strippedCount -= (payload['credentialUrls'] as Map).length;
      }
    }

    final at = now ?? DateTime.now();
    final document = <String, dynamic>{
      'app': 'OnlyYingShi',
      'backupVersion': currentBackupVersion,
      'appVersion': kAppVersion,
      'exportedAt': at.toIso8601String(),
      'device': Platform.operatingSystem,
      'sections': scrubbedSections,
      'encrypted': ?encrypted,
    };
    return BackupExportResult(
      json: const JsonEncoder.withIndent('  ').convert(document),
      fileName: backupFileName(at),
      counts: counts,
      strippedCredentialCount: strippedCount,
      localPackageNames: localPackages,
      hasEncryptedSection: encrypted != null,
      credentialsRequestedButEmpty: credentialsEmpty,
    );
  }

  Map<String, dynamic> _collectSubscriptions(List<String> localPackages) {
    final savedRaw = storage.stringSetting(_savedSubscriptionsKey);
    final saved = <Map<String, dynamic>>[];
    for (final record in _decodeList(savedRaw)) {
      if (record is! Map) continue;
      final url = '${record['url'] ?? ''}';
      final name = '${record['name'] ?? ''}';
      if (url.startsWith('file://')) {
        // Local package: reference by name/file name only, never pack
        // the package (tens of MB) or its site snapshot.
        final fileName = url.split('/').last;
        localPackages.add(name.isNotEmpty ? name : fileName);
        saved.add({'name': name, 'localPackage': true, 'fileName': fileName});
      } else if (url.isNotEmpty) {
        saved.add(Map<String, dynamic>.from(record));
      }
    }
    var currentUrl = storage.subscriptionUrl;
    String? currentLocalPackage;
    if (currentUrl.startsWith('file://')) {
      currentLocalPackage = currentUrl.split('/').last;
      localPackages.add(currentLocalPackage);
      currentUrl = '';
    }
    return {
      'currentUrl': currentUrl,
      'currentLocalPackage': ?currentLocalPackage,
      'multiRepo': storage.getMultiRepoConfig()?.toJson(),
      'sites': [for (final s in storage.getSites()) s.toJson()],
      'activeSiteKey': storage.activeSiteKey,
      'siteOverrides': _decodeMap(storage.siteOverridesJson),
      'liveSources': [for (final s in storage.getLiveSources()) s.toJson()],
      'saved': saved,
    };
  }

  Future<Map<String, dynamic>> _collectSecrets(Set<String> strippedUrls) async {
    final pan = <String, String>{};
    final readPan = hooks.readPanCredentials;
    if (readPan != null) {
      try {
        for (final e in (await readPan()).entries) {
          if (e.value.trim().isNotEmpty) pan[e.key] = e.value.trim();
        }
      } catch (_) {
        // Secure storage unavailable: export proceeds without pan
        // credentials rather than failing the whole backup.
      }
    }
    // Shell-side prefs copies (quark/uc/baidu) as fallback seed.
    void seed(String id, String value) {
      if (value.trim().isNotEmpty) pan.putIfAbsent(id, () => value.trim());
    }

    seed('quark', storage.quarkCookie);
    seed('uc', storage.ucCookie);
    seed('baidu', storage.baiduCookie);

    final credentialUrls = <String, String>{};
    final resolve = hooks.resolveCredentialUrl;
    if (resolve != null) {
      for (final stripped in strippedUrls) {
        try {
          final real = await resolve(stripped);
          if (real != null &&
              real.trim().isNotEmpty &&
              real.trim() != stripped) {
            credentialUrls[stripped] = real.trim();
          }
        } catch (_) {}
      }
    }

    final tmdb = storage.tmdbToken.trim();
    return {
      if (pan.isNotEmpty) 'panCredentials': pan,
      if (tmdb.isNotEmpty) 'tmdbToken': tmdb,
      if (credentialUrls.isNotEmpty) 'credentialUrls': credentialUrls,
    };
  }

  // -------------------------------------------------------------------------
  // Parse / preview
  // -------------------------------------------------------------------------

  BackupPreview parse(String raw) {
    if (utf8.encode(raw).length > maxBackupBytes) {
      throw const FormatException('备份文件过大（上限 20MB），已拒绝导入');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      throw const FormatException('不是有效的 JSON 文件');
    }
    if (decoded is! Map) {
      throw const FormatException('不是 Only影视 备份文件');
    }
    _checkDepth(decoded, 0);
    final doc = Map<String, dynamic>.from(decoded);
    if (doc['app'] != 'OnlyYingShi') {
      throw const FormatException('不是 Only影视 备份文件');
    }
    final version = doc['backupVersion'];
    if (version is! num || version < 1) {
      throw const FormatException('备份文件缺少版本信息');
    }
    if (version > currentBackupVersion) {
      throw FormatException(
        '备份版本 v${version.toInt()} 高于当前支持的 v$currentBackupVersion，请先升级 Only影视',
      );
    }
    if (version == 1) return _parseV1(doc);

    final sectionsRaw = doc['sections'];
    if (sectionsRaw is! Map) {
      throw const FormatException('备份文件结构不完整（缺 sections）');
    }
    final sections = Map<String, dynamic>.from(sectionsRaw);
    final encryptedRaw = doc['encrypted'];
    Map<String, dynamic>? encrypted;
    if (encryptedRaw != null) {
      if (encryptedRaw is! Map ||
          encryptedRaw['kdf'] != 'pbkdf2-sha256' ||
          encryptedRaw['salt'] is! String ||
          encryptedRaw['nonce'] is! String ||
          encryptedRaw['ciphertext'] is! String ||
          encryptedRaw['mac'] is! String) {
        throw const FormatException('备份文件加密段结构不完整');
      }
      encrypted = Map<String, dynamic>.from(encryptedRaw);
    }
    return BackupPreview(
      backupVersion: 2,
      appVersion: '${doc['appVersion'] ?? ''}',
      exportedAt: '${doc['exportedAt'] ?? ''}',
      counts: _countsOf(sections),
      hasEncryptedSection: encrypted != null,
      localPackageNames: _localPackageNamesOf(sections),
      sections: sections,
      encrypted: encrypted,
      skippedKeyCount: 0,
    );
  }

  BackupPreview _parseV1(Map<String, dynamic> doc) {
    final dataRaw = doc['data'];
    if (dataRaw is! Map) {
      throw const FormatException('不是 Only影视 备份文件');
    }
    final data = Map<String, dynamic>.from(dataRaw);
    final sections = <String, dynamic>{};
    var skipped = 0;

    List<dynamic> listOf(String key) => _decodeList(data[key]);
    Map<String, dynamic> mapOf(String key) => _decodeMap(data[key]);

    if (data.containsKey('cupox.watch_history_json') ||
        data.containsKey('cupox.watch_history_tombstones_json') ||
        data.containsKey('cupox.player.vod_skip_settings_json')) {
      sections['history'] = {
        'items': listOf('cupox.watch_history_json'),
        'tombstones': mapOf('cupox.watch_history_tombstones_json'),
        'vodSkip': mapOf('cupox.player.vod_skip_settings_json'),
      };
    }
    if (data.containsKey('cupox.favorites_json')) {
      sections['favorites'] = listOf('cupox.favorites_json');
    }
    const subKeys = {
      'cupox.subscription_url',
      'cupox.multi_repo_config_json',
      'cupox.sites_json',
      'cupox.active_site_key',
      'cupox.site_overrides_json',
      'cupox.live_sources_json',
      'cupox.setting.$_savedSubscriptionsKey',
    };
    if (data.keys.any(subKeys.contains)) {
      final saved = <Map<String, dynamic>>[];
      for (final record in _decodeList(
        data['cupox.setting.$_savedSubscriptionsKey'],
      )) {
        if (record is Map && '${record['url'] ?? ''}'.isNotEmpty) {
          saved.add(Map<String, dynamic>.from(record));
        }
      }
      sections['subscriptions'] = {
        'currentUrl': '${data['cupox.subscription_url'] ?? ''}',
        'multiRepo': data.containsKey('cupox.multi_repo_config_json')
            ? mapOf('cupox.multi_repo_config_json')
            : null,
        'sites': listOf('cupox.sites_json'),
        'activeSiteKey': '${data['cupox.active_site_key'] ?? ''}',
        'siteOverrides': mapOf('cupox.site_overrides_json'),
        'liveSources': listOf('cupox.live_sources_json'),
        'saved': saved,
      };
    }
    if (data.containsKey('cupox.player.danmaku_settings_json')) {
      sections['danmaku'] = mapOf('cupox.player.danmaku_settings_json');
    }
    final settings = <String, dynamic>{};
    const handled = {
      'cupox.watch_history_json',
      'cupox.watch_history_tombstones_json',
      'cupox.player.vod_skip_settings_json',
      'cupox.favorites_json',
      'cupox.player.danmaku_settings_json',
      ...subKeys,
    };
    for (final entry in data.entries) {
      if (handled.contains(entry.key)) continue;
      if (isSettingsPrefKey(entry.key)) {
        settings[entry.key] = entry.value;
      } else {
        // Cookies / TMDB / LAN device id / unknown keys: dropped.
        skipped++;
      }
    }
    if (settings.isNotEmpty) sections['settings'] = settings;

    // v1 plaintext may embed credential URLs (multi-repo dump): scrub
    // exactly like a v2 export so import never writes secrets to prefs.
    final scrubbed = _scrubValue(sections) as Map<String, dynamic>;
    return BackupPreview(
      backupVersion: 1,
      appVersion: '',
      exportedAt: '${doc['exportedAt'] ?? ''}',
      counts: _countsOf(scrubbed),
      hasEncryptedSection: false,
      localPackageNames: _localPackageNamesOf(scrubbed),
      sections: scrubbed,
      encrypted: null,
      skippedKeyCount: skipped,
    );
  }

  Map<BackupCategory, int> _countsOf(Map<String, dynamic> sections) {
    final counts = <BackupCategory, int>{};
    final history = sections['history'];
    if (history is Map) {
      counts[BackupCategory.history] = (history['items'] as List?)?.length ?? 0;
    }
    final favorites = sections['favorites'];
    if (favorites is List) counts[BackupCategory.favorites] = favorites.length;
    final subs = sections['subscriptions'];
    if (subs is Map) {
      counts[BackupCategory.subscriptions] =
          ((subs['saved'] as List?)?.length ?? 0) +
          ('${subs['currentUrl'] ?? ''}'.isNotEmpty ? 1 : 0);
    }
    final danmaku = sections['danmaku'];
    if (danmaku is Map) {
      counts[BackupCategory.danmaku] =
          (danmaku['customApis'] as List?)?.length ?? 0;
    }
    final settings = sections['settings'];
    if (settings is Map) counts[BackupCategory.settings] = settings.length;
    return counts;
  }

  List<String> _localPackageNamesOf(Map<String, dynamic> sections) {
    final names = <String>[];
    final subs = sections['subscriptions'];
    if (subs is Map) {
      final current = subs['currentLocalPackage'];
      if (current is String && current.isNotEmpty) names.add(current);
      for (final record in (subs['saved'] as List? ?? const [])) {
        if (record is Map && record['localPackage'] == true) {
          final name = '${record['name'] ?? ''}';
          names.add(name.isNotEmpty ? name : '${record['fileName'] ?? ''}');
        }
      }
    }
    return names;
  }

  // -------------------------------------------------------------------------
  // Import
  // -------------------------------------------------------------------------

  Future<BackupImportResult> import(
    BackupPreview preview, {
    BackupImportMode mode = BackupImportMode.merge,
    String? password,
    Set<BackupCategory>? categories,
  }) async {
    final sections = preview.sections;
    bool wanted(BackupCategory c, String key) =>
        sections.containsKey(key) &&
        (categories == null || categories.contains(c));

    String? rollbackPath;
    if (mode == BackupImportMode.overwrite) {
      // Rollback point first; if it cannot be written, do not overwrite.
      final snapshot = await export();
      rollbackPath = await storage.writeRollbackBackupFile(snapshot.json);
    }

    final applied = <BackupCategory, int>{};
    var skippedSettings = 0;
    var subscriptionsChanged = false;

    if (wanted(BackupCategory.history, 'history')) {
      applied[BackupCategory.history] = await _importHistory(
        sections['history'],
        mode,
      );
    }
    if (wanted(BackupCategory.favorites, 'favorites')) {
      applied[BackupCategory.favorites] = await _importFavorites(
        sections['favorites'],
        mode,
      );
    }
    if (wanted(BackupCategory.subscriptions, 'subscriptions')) {
      final result = await _importSubscriptions(
        sections['subscriptions'],
        mode,
      );
      applied[BackupCategory.subscriptions] = result.count;
      subscriptionsChanged = result.changed;
    }
    if (wanted(BackupCategory.danmaku, 'danmaku')) {
      applied[BackupCategory.danmaku] = await _importDanmaku(
        sections['danmaku'],
        mode,
      );
    }
    if (wanted(BackupCategory.settings, 'settings')) {
      final result = await _importSettings(sections['settings'], mode);
      applied[BackupCategory.settings] = result.applied;
      skippedSettings = result.skipped;
    }

    var credentialStatus = BackupCredentialStatus.none;
    final encrypted = preview.encrypted;
    if (encrypted != null) {
      if (password == null || password.isEmpty) {
        credentialStatus = BackupCredentialStatus.skippedNoPassword;
      } else {
        try {
          final payload = await _decryptPayload(encrypted, password);
          await _applySecrets(payload);
          credentialStatus = BackupCredentialStatus.restored;
        } on SecretBoxAuthenticationError {
          // Wrong password / tampered ciphertext: skip ONLY the
          // credential section, everything else already restored.
          credentialStatus = BackupCredentialStatus.wrongPassword;
        }
      }
    }

    return BackupImportResult(
      mode: mode,
      appliedCounts: applied,
      skippedSettingsKeys: skippedSettings,
      credentialStatus: credentialStatus,
      localPackagesNeedingReimport: preview.localPackageNames,
      subscriptionsChanged: subscriptionsChanged,
      rollbackPath: rollbackPath,
    );
  }

  Future<int> _importHistory(Object? section, BackupImportMode mode) async {
    if (section is! Map) return 0;
    final items = <WatchHistoryItem>[
      for (final e in (section['items'] as List? ?? const []))
        if (e is Map) WatchHistoryItem.fromJson(Map<String, dynamic>.from(e)),
    ];
    final tombstones = <String, int>{
      for (final e in _asMap(section['tombstones']).entries)
        if (e.value is num) e.key: (e.value as num).toInt(),
    };
    final vodSkip = _asMap(section['vodSkip']);
    if (mode == BackupImportMode.merge) {
      await storage.mergeWatchHistory(items, remoteTombstones: tombstones);
      if (vodSkip.isNotEmpty) {
        final local = _decodeMap(storage.vodSkipSettingsJson);
        await storage.saveVodSkipSettingsJson(
          jsonEncode({...vodSkip, ...local}),
        );
      }
    } else {
      await storage.replaceWatchHistory(items, tombstones);
      await storage.saveVodSkipSettingsJson(
        vodSkip.isEmpty ? '' : jsonEncode(vodSkip),
      );
    }
    return items.length;
  }

  Future<int> _importFavorites(Object? section, BackupImportMode mode) async {
    if (section is! List) return 0;
    final incoming = <FavoriteItem>[
      for (final e in section)
        if (e is Map) FavoriteItem.fromJson(Map<String, dynamic>.from(e)),
    ];
    if (mode == BackupImportMode.overwrite) {
      final sorted = [...incoming]
        ..sort((a, b) => b.addedAt.compareTo(a.addedAt));
      await storage.saveFavorites(sorted);
      return incoming.length;
    }
    final byKey = <String, FavoriteItem>{};
    for (final f in [...storage.getFavorites(), ...incoming]) {
      final key = f.vodKey.isEmpty ? '${f.siteKey}::${f.vodId}' : f.vodKey;
      final existing = byKey[key];
      if (existing == null || f.addedAt > existing.addedAt) byKey[key] = f;
    }
    final merged = byKey.values.toList()
      ..sort((a, b) => b.addedAt.compareTo(a.addedAt));
    await storage.saveFavorites(merged);
    return incoming.length;
  }

  Future<({int count, bool changed})> _importSubscriptions(
    Object? section,
    BackupImportMode mode,
  ) async {
    if (section is! Map) return (count: 0, changed: false);
    final savedIncoming = <Map<String, dynamic>>[
      for (final e in (section['saved'] as List? ?? const []))
        if (e is Map &&
            e['localPackage'] != true &&
            '${e['url'] ?? ''}'.isNotEmpty &&
            !'${e['url']}'.startsWith('file://'))
          Map<String, dynamic>.from(e),
    ];
    final liveIncoming = <LiveSourceConfig>[
      for (final e in (section['liveSources'] as List? ?? const []))
        if (e is Map) LiveSourceConfig.fromJson(Map<String, dynamic>.from(e)),
    ].where((s) => s.url.isNotEmpty).toList();
    final overridesIncoming = _asMap(section['siteOverrides']);

    if (mode == BackupImportMode.merge) {
      var changed = false;
      final localSaved = _decodeList(
        storage.stringSetting(_savedSubscriptionsKey),
      ).whereType<Map>().map(Map<String, dynamic>.from).toList();
      final localUrls = {for (final r in localSaved) '${r['url'] ?? ''}'};
      final additions = [
        for (final r in savedIncoming)
          if (!localUrls.contains('${r['url']}')) r,
      ];
      if (additions.isNotEmpty) {
        await storage.setStringSetting(
          _savedSubscriptionsKey,
          jsonEncode([...localSaved, ...additions].take(12).toList()),
        );
        changed = true;
      }
      final localLive = storage.getLiveSources();
      final localLiveUrls = {for (final s in localLive) s.url};
      final liveAdditions = [
        for (final s in liveIncoming)
          if (!localLiveUrls.contains(s.url)) s,
      ];
      if (liveAdditions.isNotEmpty) {
        await storage.saveLiveSources([...localLive, ...liveAdditions]);
        changed = true;
      }
      if (overridesIncoming.isNotEmpty) {
        final local = _decodeMap(storage.siteOverridesJson);
        final merged = {...overridesIncoming, ...local};
        if (merged.length != local.length) {
          await storage.saveSiteOverridesJson(jsonEncode(merged));
          changed = true;
        }
      }
      // Merge never touches the currently enabled subscription.
      return (count: savedIncoming.length, changed: changed);
    }

    // Overwrite: backup wins, except a local-package "current" cannot
    // be restored from a reference — keep the local current then.
    final currentLocalPackage = section['currentLocalPackage'];
    await storage.setStringSetting(
      _savedSubscriptionsKey,
      jsonEncode(savedIncoming.take(12).toList()),
    );
    await storage.saveLiveSources(liveIncoming);
    await storage.saveSiteOverridesJson(
      overridesIncoming.isEmpty ? '' : jsonEncode(overridesIncoming),
    );
    if (currentLocalPackage is! String || currentLocalPackage.isEmpty) {
      await storage.setSubscriptionUrl('${section['currentUrl'] ?? ''}');
      final multi = section['multiRepo'];
      await storage.saveMultiRepoConfig(
        multi is Map
            ? MultiRepoConfig.fromJson(Map<String, dynamic>.from(multi))
            : null,
      );
      await storage.saveSites([
        for (final e in (section['sites'] as List? ?? const []))
          if (e is Map) SiteConfig.fromJson(Map<String, dynamic>.from(e)),
      ]);
      await storage.setActiveSiteKey('${section['activeSiteKey'] ?? ''}');
    }
    return (count: savedIncoming.length, changed: true);
  }

  Future<int> _importDanmaku(Object? section, BackupImportMode mode) async {
    if (section is! Map) return 0;
    final incoming = DanmakuSettings.fromJson(
      Map<String, dynamic>.from(section),
    );
    if (mode == BackupImportMode.overwrite) {
      await storage.setDanmakuSettings(incoming);
      return incoming.customApis.length;
    }
    final local = storage.danmakuSettings;
    final localUrls = {for (final a in local.customApis) a.url};
    final mergedApis = [
      ...local.customApis,
      for (final a in incoming.customApis)
        if (!localUrls.contains(a.url)) a,
    ];
    await storage.setDanmakuSettings(
      local.copyWith(
        customApis: mergedApis,
        customApiUrl: local.customApiUrl.trim().isEmpty
            ? incoming.customApiUrl
            : local.customApiUrl,
      ),
    );
    return incoming.customApis.length;
  }

  Future<({int applied, int skipped})> _importSettings(
    Object? section,
    BackupImportMode mode,
  ) async {
    if (section is! Map) return (applied: 0, skipped: 0);
    final entries = <String, dynamic>{
      for (final e in section.entries)
        if (isSettingsPrefKey('${e.key}')) '${e.key}': e.value,
    };
    var applied = 0;
    var skipped = 0;
    if (mode == BackupImportMode.overwrite) {
      for (final key in storage.prefKeys.where(isSettingsPrefKey)) {
        if (!entries.containsKey(key)) await storage.removePref(key);
      }
    }
    for (final entry in entries.entries) {
      if (mode == BackupImportMode.merge && storage.hasPref(entry.key)) {
        skipped++;
        continue;
      }
      await storage.setRawPref(entry.key, entry.value);
      applied++;
    }
    return (applied: applied, skipped: skipped);
  }

  Future<void> _applySecrets(Map<String, dynamic> payload) async {
    final panRaw = payload['panCredentials'];
    if (panRaw is Map && panRaw.isNotEmpty) {
      final pan = <String, String>{
        for (final e in panRaw.entries)
          if ('${e.value}'.trim().isNotEmpty) '${e.key}': '${e.value}'.trim(),
      };
      final writePan = hooks.writePanCredentials;
      if (writePan != null && pan.isNotEmpty) {
        try {
          await writePan(pan);
        } catch (_) {}
      }
      // Keep the shell-side prefs copies in sync for quark/uc/baidu.
      if (pan['quark'] != null) await storage.setQuarkCookie(pan['quark']!);
      if (pan['uc'] != null) await storage.setUcCookie(pan['uc']!);
      if (pan['baidu'] != null) await storage.setBaiduCookie(pan['baidu']!);
    }
    final tmdb = payload['tmdbToken'];
    if (tmdb is String && tmdb.trim().isNotEmpty) {
      await storage.setTmdbToken(tmdb.trim());
    }
    final urlsRaw = payload['credentialUrls'];
    final remember = hooks.rememberCredentialUrl;
    if (urlsRaw is Map && remember != null) {
      for (final e in urlsRaw.entries) {
        final real = '${e.value}'.trim();
        if (real.isEmpty) continue;
        try {
          await remember(real);
        } catch (_) {}
      }
    }
  }

  // -------------------------------------------------------------------------
  // Crypto: PBKDF2-HMAC-SHA256 -> AES-256-GCM (package:cryptography)
  // -------------------------------------------------------------------------

  Future<Map<String, dynamic>> _encryptPayload(
    Map<String, dynamic> payload,
    String password, {
    required int iterations,
  }) async {
    final random = Random.secure();
    final salt = List<int>.generate(16, (_) => random.nextInt(256));
    final key = await _deriveKey(password, salt, iterations);
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(jsonEncode(payload)),
      secretKey: key,
    );
    return {
      'kdf': 'pbkdf2-sha256',
      'iterations': iterations,
      'salt': base64Encode(salt),
      'nonce': base64Encode(box.nonce),
      'ciphertext': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    };
  }

  Future<Map<String, dynamic>> _decryptPayload(
    Map<String, dynamic> encrypted,
    String password,
  ) async {
    final iterations = encrypted['iterations'];
    final key = await _deriveKey(
      password,
      base64Decode(encrypted['salt'] as String),
      iterations is num ? iterations.toInt() : defaultKdfIterations,
    );
    final box = SecretBox(
      base64Decode(encrypted['ciphertext'] as String),
      nonce: base64Decode(encrypted['nonce'] as String),
      mac: Mac(base64Decode(encrypted['mac'] as String)),
    );
    final clear = await AesGcm.with256bits().decrypt(box, secretKey: key);
    final decoded = jsonDecode(utf8.decode(clear));
    if (decoded is! Map) {
      throw const FormatException('备份文件加密段内容无效');
    }
    return Map<String, dynamic>.from(decoded);
  }

  Future<SecretKey> _deriveKey(
    String password,
    List<int> salt,
    int iterations,
  ) {
    return Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations.clamp(1000, 2000000),
      bits: 256,
    ).deriveKeyFromPassword(password: password, nonce: salt);
  }

  // -------------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------------

  static Object? _scrubValue(Object? value) {
    if (value is String) {
      final uri = Uri.tryParse(value.trim());
      if (uri != null &&
          uri.userInfo.isNotEmpty &&
          (uri.scheme == 'http' || uri.scheme == 'https')) {
        return uri.replace(userInfo: '').toString();
      }
      return value;
    }
    if (value is List) return [for (final e in value) _scrubValue(e)];
    if (value is Map) {
      return {for (final e in value.entries) '${e.key}': _scrubValue(e.value)};
    }
    return value;
  }

  static void _checkDepth(Object? value, int depth) {
    if (depth > 64) {
      throw const FormatException('备份文件结构异常（嵌套过深），已拒绝导入');
    }
    if (value is Map) {
      for (final e in value.values) {
        _checkDepth(e, depth + 1);
      }
    } else if (value is List) {
      for (final e in value) {
        _checkDepth(e, depth + 1);
      }
    }
  }

  static Map<String, dynamic> _asMap(Object? value) {
    if (value is Map) return Map<String, dynamic>.from(value);
    return {};
  }

  static Map<String, dynamic> _decodeMap(Object? value) {
    if (value is Map) return Map<String, dynamic>.from(value);
    if (value is String && value.isNotEmpty) {
      try {
        final decoded = jsonDecode(value);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return {};
  }

  static List<dynamic> _decodeList(Object? value) {
    if (value is List) return value;
    if (value is String && value.isNotEmpty) {
      try {
        final decoded = jsonDecode(value);
        if (decoded is List) return decoded;
      } catch (_) {}
    }
    return const [];
  }
}
