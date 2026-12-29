import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../live/live_models.dart';
import '../models/media_meta.dart';
import '../models/playback_models.dart';
import '../player/danmaku.dart';
import '../player/player_settings.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';

/// Cross-platform persistence and local JSON disk cache layer backed by
/// [SharedPreferences] + `path_provider` (`getApplicationSupportDirectory()`).
class StorageService {
  StorageService({SharedPreferences? preferences, Directory? supportDirectory})
    : _prefs = preferences,
      _supportDir = supportDirectory;

  static const int maxWatchHistory = 200;
  static const int maxSearchHistory = 30;
  static const String mediaMetaCacheFileName = 'media_meta_cache.json';
  static const String homeSnapshotFileName = 'home_snapshot.json';

  static const String _kSubscriptionUrl = 'cupox.subscription_url';
  static const String _kMultiRepoConfigJson = 'cupox.multi_repo_config_json';
  static const String _kSitesJson = 'cupox.sites_json';
  static const String _kActiveSiteKey = 'cupox.active_site_key';
  static const String _kWatchHistoryJson = 'cupox.watch_history_json';
  static const _kWatchHistoryTombstonesJson =
      'cupox.watch_history_tombstones_json';
  static const _kLanHistorySyncEnabled = 'cupox.lan_history_sync_enabled';
  static const _kLanSyncDeviceId = 'cupox.lan_sync_device_id';
  static const String _kFavoritesJson = 'cupox.favorites_json';
  static const String _kSearchHistory = 'cupox.search_history';
  static const String _kLiveSourcesJson = 'cupox.live_sources_json';
  static const String _kQuarkCookie = 'cupox.quark_cookie';
  static const String _kUcCookie = 'cupox.uc_cookie';
  static const String _kBaiduCookie = 'cupox.baidu_cookie';
  static const String _kDoubanScrapeEnabled = 'cupox.douban_scrape_enabled';
  static const String _kTmdbToken = 'cupox.tmdb_token';
  static const String _kHardwareDecode = 'cupox.player.hardware_decode';
  static const String _kPlayerKernel = 'cupox.player.kernel';
  static const _kVodSkipSettingsJson = 'cupox.player.vod_skip_settings_json';
  static const String _kDefaultSpeed = 'cupox.player.default_speed';
  static const String _kAspectRatioMode = 'cupox.player.aspect_ratio_mode';
  static const String _kPreferredAudioLang =
      'cupox.player.preferred_audio_lang';
  static const String _kPreferredSubtitleLang =
      'cupox.player.preferred_subtitle_lang';
  static const String _kSubtitleScale = 'cupox.player.subtitle_scale';
  static const String _kSubtitleBottomMargin =
      'cupox.player.subtitle_bottom_margin';
  static const String _kAudioChannelMode = 'cupox.player.audio_channel_mode';
  static const String _kDanmakuSettingsJson =
      'cupox.player.danmaku_settings_json';
  static const String _kNavAutoHide = 'cupox.nav_auto_hide';

  SharedPreferences? _prefs;
  Directory? _supportDir;
  Map<String, MediaMeta>? _metaCacheDisk;
  Future<Map<String, MediaMeta>>? _metaCacheLoadFuture;
  Map<String, dynamic>? _homeSnapshotsDisk;
  Future<Map<String, dynamic>>? _homeSnapshotsLoadFuture;
  final Map<String, Future<void>> _writeLocks = {};
  int _tmpCounter = 0;

  bool get isInitialized => _prefs != null && _supportDir != null;

  Future<void> init() async {
    _prefs ??= await SharedPreferences.getInstance();
    _supportDir ??= await getApplicationSupportDirectory();
    if (!_supportDir!.existsSync()) {
      _supportDir!.createSync(recursive: true);
    }
  }

  SharedPreferences get _requirePrefs {
    final p = _prefs;
    if (p == null) {
      throw StateError('StorageService.init() must be called before use.');
    }
    return p;
  }

  Future<Directory> _ensureSupportDir() async {
    _supportDir ??= await getApplicationSupportDirectory();
    if (!_supportDir!.existsSync()) {
      _supportDir!.createSync(recursive: true);
    }
    return _supportDir!;
  }

  // ---------------------------------------------------------------------------
  // Subscription & Sites
  // ---------------------------------------------------------------------------

  String get subscriptionUrl =>
      _requirePrefs.getString(_kSubscriptionUrl) ?? '';

  Future<void> setSubscriptionUrl(String url) async {
    await _requirePrefs.setString(_kSubscriptionUrl, url.trim());
  }

  MultiRepoConfig? getMultiRepoConfig() {
    final raw = _requirePrefs.getString(_kMultiRepoConfigJson);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final config = MultiRepoConfig.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      return config.isMultiRepo ? config : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveMultiRepoConfig(MultiRepoConfig? config) async {
    if (config == null || !config.isMultiRepo) {
      await _requirePrefs.remove(_kMultiRepoConfigJson);
      return;
    }
    await _requirePrefs.setString(
      _kMultiRepoConfigJson,
      jsonEncode(config.toJson()),
    );
  }

  List<SiteConfig> getSites() {
    final raw = _requirePrefs.getString(_kSitesJson);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((e) => SiteConfig.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveSites(List<SiteConfig> sites) async {
    final encoded = jsonEncode(sites.map((s) => s.toJson()).toList());
    await _requirePrefs.setString(_kSitesJson, encoded);
  }

  String get activeSiteKey => _requirePrefs.getString(_kActiveSiteKey) ?? '';

  Future<void> setActiveSiteKey(String key) async {
    await _requirePrefs.setString(_kActiveSiteKey, key.trim());
  }

  /// User site-management overrides （启停/改名/排序/删除墓碑）, keyed by a
  /// hash of the site identity (see SourceManager). Kept apart from
  /// [_kSitesJson] so a subscription refresh — which replaces the site
  /// list wholesale — cannot wipe the user's edits. Contains no
  /// credentials: identity keys are hashes, values are name/flags/order.
  static const String _kSiteOverridesJson = 'cupox.site_overrides_json';

  String get siteOverridesJson => _prefs?.getString(_kSiteOverridesJson) ?? '';

  Future<void> saveSiteOverridesJson(String json) async {
    if (json.isEmpty || json == '{}') {
      await _requirePrefs.remove(_kSiteOverridesJson);
      return;
    }
    await _requirePrefs.setString(_kSiteOverridesJson, json);
  }

  /// 跨订阅共享网盘 Cookie: free for everyone, default ON (the historic
  /// behaviour). ON: pan credentials saved in secure storage are reused
  /// by every imported subscription/bundle. OFF: each bundle only ever
  /// sees credentials saved while that same bundle was in use.
  static const String sharePanCookieSettingKey =
      'subscription.share_pan_cookie';

  bool get sharePanCookieAcrossSubscriptions =>
      boolSetting(sharePanCookieSettingKey, defaultValue: true);

  Future<void> setSharePanCookieAcrossSubscriptions(bool value) =>
      setBoolSetting(sharePanCookieSettingKey, value);

  // ---------------------------------------------------------------------------
  // Watch History (max 200, keyed by siteKey::vodId)
  // ---------------------------------------------------------------------------

  List<WatchHistoryItem> getWatchHistory() {
    final raw = _requirePrefs.getString(_kWatchHistoryJson);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final items = decoded
          .whereType<Map>()
          .map((e) => WatchHistoryItem.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      items.sort(_newestFirst);
      return items;
    } catch (_) {
      return const [];
    }
  }

  WatchHistoryItem? findWatchHistory(String siteKey, String vodId) {
    final targetKey = '$siteKey::$vodId';
    for (final item in getWatchHistory()) {
      if (item.vodKey == targetKey ||
          (item.siteKey == siteKey && item.vodId == vodId)) {
        return item;
      }
    }
    return null;
  }

  final watchHistoryRevision = ValueNotifier<int>(0);
  final localWatchHistoryRevision = ValueNotifier<int>(0);

  /// Mobile floating nav auto-hide on scroll (opt-in, default off so the
  /// bar stays put unless the user enables 滑动隐藏 in settings).
  bool get navAutoHide => _prefs?.getBool(_kNavAutoHide) ?? false;

  Future<void> setNavAutoHide(bool value) async {
    await _requirePrefs.setBool(_kNavAutoHide, value);
  }

  // Generic UZN-style preference settings (player/function/theme/homepage).
  // Stored under one prefix so backup/reset can treat them uniformly.
  static const String _kSettingPrefix = 'cupox.setting.';

  bool boolSetting(String key, {bool defaultValue = false}) =>
      _prefs?.getBool('$_kSettingPrefix$key') ?? defaultValue;

  Future<void> setBoolSetting(String key, bool value) =>
      _requirePrefs.setBool('$_kSettingPrefix$key', value);

  String stringSetting(String key, {String defaultValue = ''}) =>
      _prefs?.getString('$_kSettingPrefix$key') ?? defaultValue;

  Future<void> setStringSetting(String key, String value) =>
      _requirePrefs.setString('$_kSettingPrefix$key', value);

  bool hasSetting(String key) =>
      _prefs?.containsKey('$_kSettingPrefix$key') ?? false;

  // --- 播放器设置 (typed, consumed by PlayerPage; see PlayerSettingKeys) ---
  bool get playerPreferLandscape =>
      boolSetting(PlayerSettingKeys.preferLandscape, defaultValue: true);
  bool get playerBackgroundPause =>
      boolSetting(PlayerSettingKeys.backgroundPause, defaultValue: true);
  bool get playerResumePrompt =>
      boolSetting(PlayerSettingKeys.resumePrompt, defaultValue: false);
  bool get playerRememberProgress =>
      boolSetting(PlayerSettingKeys.rememberProgress, defaultValue: true);
  bool get playerAutoNextEpisode =>
      boolSetting(PlayerSettingKeys.autoNextEpisode, defaultValue: true);
  bool get playerAutoSkipIntroOutro =>
      boolSetting(PlayerSettingKeys.autoSkipIntroOutro, defaultValue: true);
  bool get playerSystemVolume =>
      boolSetting(PlayerSettingKeys.systemVolume, defaultValue: true);
  bool get playerPreloadNext =>
      boolSetting(PlayerSettingKeys.preloadNext, defaultValue: true);
  bool get playerPreloadWifiOnly =>
      boolSetting(PlayerSettingKeys.preloadWifiOnly, defaultValue: true);
  bool get playerShowInfo =>
      boolSetting(PlayerSettingKeys.showInfo, defaultValue: true);
  bool get playerShowMediaBadges =>
      boolSetting(PlayerSettingKeys.showMediaBadges, defaultValue: true);
  bool get playerShowTitleLogo =>
      boolSetting(PlayerSettingKeys.showTitleLogo, defaultValue: true);
  bool get playerMpvCache =>
      boolSetting(PlayerSettingKeys.mpvCache, defaultValue: true);
  bool get playerMpvDiskCache =>
      boolSetting(PlayerSettingKeys.mpvDiskCache, defaultValue: false);

  int get playerSeekSeconds =>
      PlayerSettings.seekSeconds(stringSetting(PlayerSettingKeys.seekSeconds));
  double get playerLongPressSpeed => PlayerSettings.longPressSpeed(
    stringSetting(PlayerSettingKeys.longPressSpeed),
  );
  int get playerPreloadTriggerPercent => PlayerSettings.preloadTriggerPercent(
    stringSetting(PlayerSettingKeys.preloadTrigger),
  );
  int? get playerBufferLimitSecs => PlayerSettings.bufferLimitSecs(
    stringSetting(PlayerSettingKeys.bufferLimit),
  );
  int? get playerBackBufferSecs => PlayerSettings.backBufferSecs(
    stringSetting(PlayerSettingKeys.backBuffer),
  );
  double get playerSubtitleOpacity => PlayerSettings.subtitleOpacity(
    stringSetting(PlayerSettingKeys.subtitleOpacity),
  );
  String get playerSubtitleColor =>
      stringSetting(PlayerSettingKeys.subtitleColor, defaultValue: 'white');
  String get playerSubtitleBorder =>
      stringSetting(PlayerSettingKeys.subtitleBorder, defaultValue: 'thin');
  String get playerSubtitleBackground =>
      stringSetting(PlayerSettingKeys.subtitleBackground, defaultValue: 'none');
  int get playerMpvNetworkTimeoutSecs => PlayerSettings.networkTimeoutSecs(
    stringSetting(PlayerSettingKeys.mpvNetworkTimeout),
  );
  String get playerMpvFramedrop =>
      PlayerSettings.framedrop(stringSetting(PlayerSettingKeys.mpvFramedrop));
  int get playerMpvVolumeMax =>
      PlayerSettings.volumeMax(stringSetting(PlayerSettingKeys.mpvVolumeMax));
  String get playerHwdecMode =>
      stringSetting(PlayerSettingKeys.hwdecMode, defaultValue: 'auto');

  /// Explicit 画面填充 choice mapped to a `PlayerAspectSpec.id`, or `null`
  /// when never set (player then falls back to [aspectRatioMode]).
  String? get playerAspectSpecIdOverride =>
      hasSetting(PlayerSettingKeys.aspectFill)
      ? PlayerSettings.aspectFillToSpecId(
          stringSetting(PlayerSettingKeys.aspectFill),
        )
      : null;

  /// Explicit 字幕大小 scale, or `null` when never set (player then uses
  /// the in-player sheet's [subtitleScale]).
  double? get playerSubtitleScaleOverride =>
      hasSetting(PlayerSettingKeys.subtitleSize)
      ? PlayerSettings.subtitleSizeScale(
          stringSetting(PlayerSettingKeys.subtitleSize),
        )
      : null;

  /// Explicit 字幕底部位置 margin, or `null` when never set.
  double? get playerSubtitleBottomMarginOverride =>
      hasSetting(PlayerSettingKeys.subtitleBottom)
      ? PlayerSettings.subtitleBottomMargin(
          stringSetting(PlayerSettingKeys.subtitleBottom),
        )
      : null;

  String? get supportDirectoryPath => _supportDir?.path;

  /// On-disk mpv cache directory (only used when 磁盘缓存 is enabled).
  Directory get mpvCacheDirectory =>
      Directory('${_supportDir?.path ?? ''}${Platform.pathSeparator}mpv-cache');

  // --- 缓冲文件管理 -------------------------------------------------------
  /// Files/dirs the 清理缓冲缓存 action really removes: media-meta disk
  /// cache, home snapshot, mpv on-disk cache and the poster image cache
  /// (`libCachedImageData`, flutter_cache_manager's directory under temp).
  Future<List<FileSystemEntity>> _playbackCacheEntries({
    Directory? tempDirectory,
  }) async {
    final support = await _ensureSupportDir();
    Directory? temp = tempDirectory;
    if (temp == null) {
      try {
        temp = await getTemporaryDirectory();
      } catch (_) {
        // path_provider unavailable (tests/headless): support caches only.
        temp = null;
      }
    }
    String join(Directory dir, String name) =>
        '${dir.path}${Platform.pathSeparator}$name';
    return [
      File(join(support, mediaMetaCacheFileName)),
      File(join(support, homeSnapshotFileName)),
      Directory(join(support, 'mpv-cache')),
      if (temp != null) Directory(join(temp, 'libCachedImageData')),
    ];
  }

  static Future<int> _entityBytes(FileSystemEntity entity) async {
    try {
      if (entity is File) {
        return entity.existsSync() ? await entity.length() : 0;
      }
      if (entity is Directory && entity.existsSync()) {
        var total = 0;
        await for (final child in entity.list(recursive: true)) {
          if (child is File) total += await child.length();
        }
        return total;
      }
    } catch (_) {
      // Unreadable cache entries count as 0 rather than failing settings.
    }
    return 0;
  }

  Future<int> playbackCacheUsageBytes({Directory? tempDirectory}) async {
    var total = 0;
    for (final entry in await _playbackCacheEntries(
      tempDirectory: tempDirectory,
    )) {
      total += await _entityBytes(entry);
    }
    return total;
  }

  /// Deletes the playback caches and returns the bytes freed. Also drops
  /// the in-memory meta/home caches so stale data cannot be re-flushed.
  Future<int> clearPlaybackCache({Directory? tempDirectory}) async {
    final entries = await _playbackCacheEntries(tempDirectory: tempDirectory);
    var freed = 0;
    for (final entry in entries) {
      freed += await _entityBytes(entry);
      try {
        if (entry.existsSync()) await entry.delete(recursive: true);
      } catch (_) {
        // A locked cache file must not fail the whole cleanup.
      }
    }
    _metaCacheDisk = <String, MediaMeta>{};
    _metaCacheLoadFuture = null;
    _homeSnapshotsDisk = <String, dynamic>{};
    _homeSnapshotsLoadFuture = null;
    return freed;
  }

  // --- Backup support (see backup_service.dart, format v2) -----------------
  // Raw pref access is deliberately narrow: BackupService classifies keys
  // into categories and never dumps credentials into plaintext sections.

  Set<String> get prefKeys => _requirePrefs.getKeys();
  bool hasPref(String key) => _requirePrefs.containsKey(key);
  Object? rawPref(String key) => _requirePrefs.get(key);

  Future<void> setRawPref(String key, Object? value) async {
    final prefs = _requirePrefs;
    if (value is bool) {
      await prefs.setBool(key, value);
    } else if (value is int) {
      await prefs.setInt(key, value);
    } else if (value is double) {
      await prefs.setDouble(key, value);
    } else if (value is String) {
      await prefs.setString(key, value);
    } else if (value is List) {
      await prefs.setStringList(key, [for (final e in value) '$e']);
    }
  }

  Future<void> removePref(String key) => _requirePrefs.remove(key);

  Future<void> saveFavorites(List<FavoriteItem> items) async {
    await _requirePrefs.setString(
      _kFavoritesJson,
      jsonEncode([for (final f in items) f.toJson()]),
    );
    watchHistoryRevision.value++;
  }

  /// Overwrite-mode history restore (backup wins wholesale). Merge mode
  /// goes through [mergeWatchHistory] / [reconcileWatchHistory] instead.
  Future<void> replaceWatchHistory(
    List<WatchHistoryItem> items,
    Map<String, int> tombstones,
  ) async {
    final sorted = [...items]..sort(_newestFirst);
    await Future.wait([
      _requirePrefs.setString(
        _kWatchHistoryJson,
        jsonEncode(sorted.take(maxWatchHistory).toList()),
      ),
      _requirePrefs.setString(
        _kWatchHistoryTombstonesJson,
        jsonEncode(tombstones),
      ),
    ]);
    watchHistoryRevision.value++;
    localWatchHistoryRevision.value++;
  }

  String get vodSkipSettingsJson =>
      _prefs?.getString(_kVodSkipSettingsJson) ?? '';

  Future<void> saveVodSkipSettingsJson(String json) async {
    if (json.isEmpty || json == '{}') {
      await _requirePrefs.remove(_kVodSkipSettingsJson);
    } else {
      await _requirePrefs.setString(_kVodSkipSettingsJson, json);
    }
  }

  /// Writes a pre-overwrite rollback snapshot into the app support
  /// directory (never shared automatically) and returns its path.
  Future<String> writeRollbackBackupFile(String content) async {
    final dir = await _ensureSupportDir();
    final stamp = DateTime.now()
        .toIso8601String()
        .replaceAll(RegExp(r'[^0-9]'), '')
        .substring(0, 14);
    final file = File(
      '${dir.path}${Platform.pathSeparator}backup-rollback-$stamp.json',
    );
    await _atomicWriteString(file, content);
    return file.path;
  }

  Future<void> clearFavorites() => _requirePrefs.remove(_kFavoritesJson);

  /// Approximate on-disk footprint per data category for 数据清理.
  Map<String, int> dataUsageBytes() {
    int len(String? v) => v?.length ?? 0;
    final prefs = _requirePrefs;
    var settings = 0;
    for (final key in prefs.getKeys()) {
      if (key.startsWith(_kSettingPrefix)) {
        settings += '${prefs.get(key)}'.length;
      }
    }
    return {
      '观看历史': len(prefs.getString(_kWatchHistoryJson)),
      '追剧收藏': len(prefs.getString(_kFavoritesJson)),
      '搜索历史': (prefs.getStringList(_kSearchHistory) ?? const []).join().length,
      '站源配置':
          len(prefs.getString(_kSitesJson)) +
          len(prefs.getString(_kMultiRepoConfigJson)),
      '直播源': len(prefs.getString(_kLiveSourcesJson)),
      '偏好设置': settings,
    };
  }

  Future<void> resetAllData() async {
    await _requirePrefs.clear();
    watchHistoryRevision.value++;
    localWatchHistoryRevision.value++;
  }

  bool get lanHistorySyncEnabled =>
      _requirePrefs.getBool(_kLanHistorySyncEnabled) ?? true;

  Future<void> setLanHistorySyncEnabled(bool value) async {
    await _requirePrefs.setBool(_kLanHistorySyncEnabled, value);
  }

  Future<String> getOrCreateLanSyncDeviceId() async {
    final existing = _requirePrefs.getString(_kLanSyncDeviceId);
    if (existing != null) return existing;
    final random = Random.secure();
    final id = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await _requirePrefs.setString(_kLanSyncDeviceId, id);
    return id;
  }

  static const _retentionMs = 30 * Duration.millisecondsPerDay;

  Map<String, int> _readTombstones() {
    final raw = _requirePrefs.getString(_kWatchHistoryTombstonesJson);
    if (raw == null) return {};
    final data = jsonDecode(raw) as Map<String, dynamic>;
    return data.cast<String, int>();
  }

  Map<String, int> getWatchHistoryTombstones({int? nowMs}) {
    final cutoff =
        (nowMs ?? DateTime.now().millisecondsSinceEpoch) - _retentionMs;
    return _readTombstones()..removeWhere((_, time) => time < cutoff);
  }

  static int _newestFirst(WatchHistoryItem a, WatchHistoryItem b) {
    final order = b.updatedAt.compareTo(a.updatedAt);
    return order != 0 ? order : a.vodKey.compareTo(b.vodKey);
  }

  static int _compareProgress(WatchHistoryItem a, WatchHistoryItem b) {
    final order = a.updatedAt.compareTo(b.updatedAt);
    if (order != 0) return order;
    final progress = a.positionMs.compareTo(b.positionMs);
    if (progress != 0) return progress;
    // Equal time and position can still refer to different episodes.
    final left = a.toJson(), right = b.toJson();
    return mapEquals(left, right)
        ? 0
        : jsonEncode(left).compareTo(jsonEncode(right));
  }

  static ({List<WatchHistoryItem> history, Map<String, int> tombstones})
  reconcileWatchHistory(
    Iterable<WatchHistoryItem> items,
    Map<String, int> localDeletes,
    Map<String, int> remoteDeletes,
    int nowMs,
  ) {
    final deleted = <String, int>{};
    for (final entry in localDeletes.entries.followedBy(
      remoteDeletes.entries,
    )) {
      if (entry.value >= nowMs - _retentionMs &&
          entry.value > (deleted[entry.key] ?? 0)) {
        deleted[entry.key] = entry.value;
      }
    }
    final winners = <String, WatchHistoryItem>{};
    for (final item in items) {
      final key = item.vodKey.isEmpty
          ? '${item.siteKey}::${item.vodId}'
          : item.vodKey;
      final removed = deleted[key];
      if (removed != null && removed >= item.updatedAt) continue;
      final previous = winners[key];
      if (previous == null || _compareProgress(item, previous) > 0) {
        winners[key] = item.vodKey == key ? item : item.copyWith(vodKey: key);
      }
    }
    for (final key in winners.keys) {
      deleted.remove(key);
    }
    final sorted = winners.values.toList()..sort(_newestFirst);
    return (
      history: sorted.take(maxWatchHistory).toList(),
      tombstones: deleted,
    );
  }

  Future<bool> mergeWatchHistory(
    List<WatchHistoryItem> remote, {
    Map<String, int> remoteTombstones = const {},
    int? nowMs,
  }) => _saveHistory(
    getWatchHistory(),
    remote,
    remoteTombstones,
    nowMs ?? DateTime.now().millisecondsSinceEpoch,
    fromRemote: true,
  );

  Future<bool> _saveHistory(
    List<WatchHistoryItem> local,
    List<WatchHistoryItem> incoming,
    Map<String, int> removals,
    int now, {
    bool fromRemote = false,
  }) async {
    final deleted = _readTombstones();
    final merged = reconcileWatchHistory(
      local.followedBy(incoming),
      deleted,
      removals,
      now,
    );
    // Reconciliation keeps the original objects on ties. SharedPreferences
    // updates its memory cache synchronously, before either write is awaited.
    final writes = [
      if (!listEquals(local, merged.history))
        _requirePrefs.setString(_kWatchHistoryJson, jsonEncode(merged.history)),
      if (!mapEquals(deleted, merged.tombstones))
        _requirePrefs.setString(
          _kWatchHistoryTombstonesJson,
          jsonEncode(merged.tombstones),
        ),
    ];
    if (writes.isEmpty) return false;
    await Future.wait(writes);
    watchHistoryRevision.value++;
    if (!fromRemote) localWatchHistoryRevision.value++;
    return true;
  }

  Future<void> upsertWatchHistory(WatchHistoryItem item) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final current = item.updatedAt > 0 ? item : item.copyWith(updatedAt: now);
    await _saveHistory(getWatchHistory(), [current], const {}, now);
  }

  Future<void> updateWatchProgress({
    required String siteKey,
    required String vodId,
    required int positionMs,
    required int durationMs,
    String? episodeName,
    int? episodeIndex,
    int? routeIndex,
  }) async {
    final existing = findWatchHistory(siteKey, vodId);
    if (existing == null) return;
    await upsertWatchHistory(
      existing.copyWith(
        positionMs: positionMs,
        durationMs: durationMs,
        episodeName: episodeName ?? existing.episodeName,
        episodeIndex: episodeIndex ?? existing.episodeIndex,
        routeIndex: routeIndex ?? existing.routeIndex,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  Future<void> removeWatchHistory(String vodKey) => _deleteHistory(vodKey);

  Future<void> clearWatchHistory() => _deleteHistory(null);

  Future<void> _deleteHistory(String? key) async {
    final local = getWatchHistory();
    final now = DateTime.now().millisecondsSinceEpoch;
    final removals = {?key: now};
    for (final item in local) {
      if (key == null || item.vodKey == key) {
        // A peer's clock may be ahead. Explicit deletion wins even then.
        removals[item.vodKey] = max(now, item.updatedAt);
      }
    }
    await _saveHistory(local, const [], removals, now);
  }

  // ---------------------------------------------------------------------------
  // Favorites
  // ---------------------------------------------------------------------------

  List<FavoriteItem> getFavorites() {
    final raw = _requirePrefs.getString(_kFavoritesJson);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final list = decoded
          .whereType<Map>()
          .map((e) => FavoriteItem.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      list.sort((a, b) => b.addedAt.compareTo(a.addedAt));
      return list;
    } catch (_) {
      return const [];
    }
  }

  bool isFavorite(String siteKey, String vodId) {
    final key = '$siteKey::$vodId';
    return getFavorites().any(
      (f) => f.vodKey == key || (f.siteKey == siteKey && f.vodId == vodId),
    );
  }

  Future<void> addFavorite(FavoriteItem item) async {
    final list = getFavorites().toList()
      ..removeWhere(
        (e) =>
            e.vodKey == item.vodKey ||
            (e.siteKey == item.siteKey && e.vodId == item.vodId),
      );
    list.insert(0, item);
    await _requirePrefs.setString(
      _kFavoritesJson,
      jsonEncode(list.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> removeFavorite(String siteKey, String vodId) async {
    final key = '$siteKey::$vodId';
    final list = getFavorites().toList()
      ..removeWhere(
        (e) => e.vodKey == key || (e.siteKey == siteKey && e.vodId == vodId),
      );
    await _requirePrefs.setString(
      _kFavoritesJson,
      jsonEncode(list.map((e) => e.toJson()).toList()),
    );
  }

  /// v1.4.8: persist an episode-count check for a favorited show.
  /// Returns true when an update was detected (count increased).
  Future<bool> recordFavoriteEpisodeCheck(
      String vodKey, int count, {int? nowMs, String? remarks}) async {
    final list = getFavorites().toList();
    final i = list.indexWhere((e) => e.vodKey == vodKey);
    if (i < 0) return false;
    final before = list[i];
    var after = before.withEpisodeCheck(
        count, nowMs ?? DateTime.now().millisecondsSinceEpoch);
    if (remarks != null && remarks.isNotEmpty) {
      after = after.copyWith(remarks: remarks);
    }
    list[i] = after;
    await _requirePrefs.setString(_kFavoritesJson,
        jsonEncode(list.map((e) => e.toJson()).toList()));
    return after.updateLog.length != before.updateLog.length ||
        (after.updateLog.isNotEmpty && before.updateLog.isNotEmpty &&
            after.updateLog.last.count != before.updateLog.last.count);
  }

  Future<bool> toggleFavorite(FavoriteItem item) async {
    if (isFavorite(item.siteKey, item.vodId)) {
      await removeFavorite(item.siteKey, item.vodId);
      return false;
    } else {
      await addFavorite(item);
      return true;
    }
  }

  // ---------------------------------------------------------------------------
  // Search History (max 30)
  // ---------------------------------------------------------------------------

  List<String> getSearchHistory() {
    return List<String>.from(
      _requirePrefs.getStringList(_kSearchHistory) ?? const [],
    );
  }

  Future<void> addSearchHistory(String keyword) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return;
    final list = getSearchHistory()..removeWhere((e) => e == kw);
    list.insert(0, kw);
    if (list.length > maxSearchHistory) {
      list.removeRange(maxSearchHistory, list.length);
    }
    await _requirePrefs.setStringList(_kSearchHistory, list);
  }

  Future<void> removeSearchHistory(String keyword) async {
    final list = getSearchHistory()..removeWhere((e) => e == keyword);
    await _requirePrefs.setStringList(_kSearchHistory, list);
  }

  Future<void> clearSearchHistory() async {
    await _requirePrefs.remove(_kSearchHistory);
  }

  // ---------------------------------------------------------------------------
  // Live sources (manual M3U imports + cat-config `lives`, locally persisted)
  // ---------------------------------------------------------------------------

  List<LiveSourceConfig> getLiveSources() {
    final raw = _prefs?.getString(_kLiveSourcesJson);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final item in decoded)
          if (item is Map)
            LiveSourceConfig.fromJson(Map<String, dynamic>.from(item)),
      ].where((s) => s.url.isNotEmpty).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveLiveSources(List<LiveSourceConfig> sources) async {
    await _requirePrefs.setString(
      _kLiveSourcesJson,
      jsonEncode([for (final s in sources) s.toJson()]),
    );
  }

  // ---------------------------------------------------------------------------
  // Cloud Drive Credentials & Scraper / Player Settings
  // ---------------------------------------------------------------------------

  String get quarkCookie => _requirePrefs.getString(_kQuarkCookie) ?? '';

  Future<void> setQuarkCookie(String cookie) async {
    await _requirePrefs.setString(_kQuarkCookie, cookie.trim());
  }

  String get ucCookie => _requirePrefs.getString(_kUcCookie) ?? '';

  Future<void> setUcCookie(String cookie) async {
    await _requirePrefs.setString(_kUcCookie, cookie.trim());
  }

  String get baiduCookie => _requirePrefs.getString(_kBaiduCookie) ?? '';

  Future<void> setBaiduCookie(String cookie) async {
    await _requirePrefs.setString(_kBaiduCookie, cookie.trim());
  }

  bool get doubanScrapeEnabled =>
      _requirePrefs.getBool(_kDoubanScrapeEnabled) ?? true;

  Future<void> setDoubanScrapeEnabled(bool enabled) async {
    await _requirePrefs.setBool(_kDoubanScrapeEnabled, enabled);
  }

  String get tmdbToken => _requirePrefs.getString(_kTmdbToken) ?? '';

  Future<void> setTmdbToken(String token) async {
    await _requirePrefs.setString(_kTmdbToken, token.trim());
  }

  bool get hardwareDecode => _requirePrefs.getBool(_kHardwareDecode) ?? true;

  Future<void> setHardwareDecode(bool enabled) async {
    await _requirePrefs.setBool(_kHardwareDecode, enabled);
  }

  /// Playback kernel: 'mpv' (default) or 'exoplayer' (Android
  /// Media3, via video_player) or 'ae' (Apple, conditional on
  /// iOS 17.4+ / macOS 14.4+, older systems resolve to mpv).
  String get playerKernel =>
      _requirePrefs.getString(_kPlayerKernel) ?? 'mpv';

  Future<void> setPlayerKernel(String kernel) async {
    await _requirePrefs.setString(_kPlayerKernel, kernel);
  }

  Map<String, dynamic> _vodSkipSettings() {
    final raw = _prefs?.getString(_kVodSkipSettingsJson);
    if (raw == null) return {};
    try {
      final settings = jsonDecode(raw);
      if (settings is Map<String, dynamic>) return settings;
    } on FormatException {
      return {};
    }
    return {};
  }

  ({int introSec, int outroSec}) getVodSkipSettings(String vodKey) {
    final entry = _vodSkipSettings()[vodKey];
    return (
      introSec: (entry?['introSec'] as int?) ?? 0,
      outroSec: (entry?['outroSec'] as int?) ?? 0,
    );
  }

  Future<void> setVodSkipSettings(
    String vodKey, {
    int? introSec,
    int? outroSec,
  }) async {
    final settings = _vodSkipSettings();
    final old = settings.remove(vodKey);
    final intro = (introSec ?? old?['introSec'] as int? ?? 0).clamp(0, 600);
    final outro = (outroSec ?? old?['outroSec'] as int? ?? 0).clamp(0, 600);
    if (intro != 0 || outro != 0) {
      settings[vodKey] = {'introSec': intro, 'outroSec': outro};
      if (settings.length > 120) settings.remove(settings.keys.first);
    }
    await _requirePrefs.setString(_kVodSkipSettingsJson, jsonEncode(settings));
  }

  Future<void> clearVodSkipSettings(String vodKey) =>
      setVodSkipSettings(vodKey, introSec: 0, outroSec: 0);

  double get defaultSpeed => _requirePrefs.getDouble(_kDefaultSpeed) ?? 1.0;

  Future<void> setDefaultSpeed(double speed) async {
    await _requirePrefs.setDouble(_kDefaultSpeed, speed.clamp(0.5, 4.0));
  }

  /// Supported values: `'fit'`, `'cover'`, `'fill'`, `'16:9'`, `'4:3'`.
  String get aspectRatioMode =>
      _requirePrefs.getString(_kAspectRatioMode) ?? 'fit';

  Future<void> setAspectRatioMode(String mode) async {
    await _requirePrefs.setString(_kAspectRatioMode, mode.trim());
  }

  String get preferredAudioLang =>
      _requirePrefs.getString(_kPreferredAudioLang) ?? '';

  Future<void> setPreferredAudioLang(String language) async {
    await _requirePrefs.setString(_kPreferredAudioLang, language.trim());
  }

  String get preferredSubtitleLang =>
      _requirePrefs.getString(_kPreferredSubtitleLang) ?? '';

  Future<void> setPreferredSubtitleLang(String language) async {
    await _requirePrefs.setString(_kPreferredSubtitleLang, language.trim());
  }

  double get subtitleScale => (_requirePrefs.getDouble(_kSubtitleScale) ?? 1.0)
      .clamp(0.75, 1.5)
      .toDouble();

  Future<void> setSubtitleScale(double scale) async {
    await _requirePrefs.setDouble(
      _kSubtitleScale,
      scale.clamp(0.75, 1.5).toDouble(),
    );
  }

  double get subtitleBottomMargin =>
      (_requirePrefs.getDouble(_kSubtitleBottomMargin) ?? 36.0)
          .clamp(12.0, 120.0)
          .toDouble();

  Future<void> setSubtitleBottomMargin(double margin) async {
    await _requirePrefs.setDouble(
      _kSubtitleBottomMargin,
      margin.clamp(12.0, 120.0).toDouble(),
    );
  }

  String get audioChannelMode {
    final mode = _requirePrefs.getString(_kAudioChannelMode);
    return mode == 'stereo' ? 'stereo' : 'auto-safe';
  }

  Future<void> setAudioChannelMode(String mode) async {
    await _requirePrefs.setString(
      _kAudioChannelMode,
      mode == 'stereo' ? 'stereo' : 'auto-safe',
    );
  }

  // ---------------------------------------------------------------------------
  // Danmaku Settings (开关 / 自定义API / 透明度 / 字号 / 速度 / 屏蔽词 / 区域)
  // ---------------------------------------------------------------------------

  /// Bumped on every danmaku-settings save so the player/settings UI
  /// can refresh without polling.
  final danmakuSettingsRevision = ValueNotifier<int>(0);

  /// Current danmaku settings. Returns defaults before [init] (the
  /// player may build before storage finishes initializing) and on
  /// corrupted stored JSON.
  DanmakuSettings get danmakuSettings {
    final raw = _prefs?.getString(_kDanmakuSettingsJson);
    Map<String, dynamic> json = const {};
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (_) {
        // Corrupted settings fall back to defaults (+ legacy overlay).
      }
    }
    var settings = DanmakuSettings.fromJson(json);
    // Legacy generic danmaku rows (danmaku.show_top / colorful /
    // line_spacing / stroke / font_weight / delay_seconds / source)
    // were persisted but never consumed. Honor values the user already
    // picked until the unified settings JSON carries the new fields;
    // the next save writes them into the JSON and this overlay stops
    // applying for those fields.
    bool legacyHas(String key) =>
        _prefs?.containsKey('$_kSettingPrefix$key') ?? false;
    if (!json.containsKey('sourceMode') && legacyHas('danmaku.source')) {
      settings = settings.copyWith(
        sourceMode: DanmakuSourceMode.fromValue(
          stringSetting('danmaku.source', defaultValue: 'auto'),
        ),
      );
    }
    if (!json.containsKey('showTop') && legacyHas('danmaku.show_top')) {
      settings = settings.copyWith(
        showTop: boolSetting('danmaku.show_top', defaultValue: true),
      );
    }
    if (!json.containsKey('showBottom') && legacyHas('danmaku.show_bottom')) {
      settings = settings.copyWith(
        showBottom: boolSetting('danmaku.show_bottom', defaultValue: true),
      );
    }
    if (!json.containsKey('colorMode') && legacyHas('danmaku.colorful')) {
      settings = settings.copyWith(
        colorMode: boolSetting('danmaku.colorful', defaultValue: true)
            ? DanmakuColorMode.original
            : DanmakuColorMode.white,
      );
    }
    if (!json.containsKey('lineSpacing') && legacyHas('danmaku.line_spacing')) {
      settings = settings.copyWith(
        lineSpacing: switch (stringSetting(
          'danmaku.line_spacing',
          defaultValue: 'normal',
        )) {
          'compact' => 0.85,
          'loose' => 1.3,
          _ => 1.0,
        },
      );
    }
    if (!json.containsKey('strokeLevel') && legacyHas('danmaku.stroke')) {
      settings = settings.copyWith(
        strokeLevel: DanmakuStrokeLevel.fromValue(
          stringSetting('danmaku.stroke', defaultValue: 'light'),
        ),
      );
    }
    if (!json.containsKey('bold') && legacyHas('danmaku.font_weight')) {
      settings = settings.copyWith(
        bold:
            stringSetting('danmaku.font_weight', defaultValue: 'normal') ==
            'bold',
      );
    }
    if (!json.containsKey('delaySeconds') &&
        legacyHas('danmaku.delay_seconds')) {
      settings = settings.copyWith(
        delaySeconds:
            double.tryParse(
              stringSetting('danmaku.delay_seconds', defaultValue: '0'),
            ) ??
            0,
      );
    }
    return settings;
  }

  Future<void> setDanmakuSettings(DanmakuSettings settings) async {
    await _requirePrefs.setString(
      _kDanmakuSettingsJson,
      jsonEncode(settings.normalized().toJson()),
    );
    danmakuSettingsRevision.value++;
  }

  bool get danmakuEnabled => danmakuSettings.enabled;

  Future<void> setDanmakuEnabled(bool enabled) =>
      setDanmakuSettings(danmakuSettings.copyWith(enabled: enabled));

  String get danmakuCustomApiUrl => danmakuSettings.customApiUrl;

  Future<void> setDanmakuCustomApiUrl(String url) =>
      setDanmakuSettings(danmakuSettings.copyWith(customApiUrl: url));

  double get danmakuOpacity => danmakuSettings.opacity;

  Future<void> setDanmakuOpacity(double opacity) =>
      setDanmakuSettings(danmakuSettings.copyWith(opacity: opacity));

  double get danmakuFontSize => danmakuSettings.fontSize;

  Future<void> setDanmakuFontSize(double fontSize) =>
      setDanmakuSettings(danmakuSettings.copyWith(fontSize: fontSize));

  double get danmakuSpeed => danmakuSettings.speed;

  Future<void> setDanmakuSpeed(double speed) =>
      setDanmakuSettings(danmakuSettings.copyWith(speed: speed));

  List<String> get danmakuBlockedWords => danmakuSettings.blockedWords;

  Future<void> setDanmakuBlockedWords(Iterable<String> words) =>
      setDanmakuSettings(
        danmakuSettings.copyWith(blockedWords: words.toList()),
      );

  /// Accepts comma / Chinese-comma / semicolon / newline separated input.
  Future<void> setDanmakuBlockedWordsText(String raw) =>
      setDanmakuBlockedWords(DanmakuSettings.parseBlockedWords(raw));

  DanmakuArea get danmakuArea => danmakuSettings.area;

  Future<void> setDanmakuArea(DanmakuArea area) =>
      setDanmakuSettings(danmakuSettings.copyWith(area: area));

  int get danmakuMaxOnScreen => danmakuSettings.maxOnScreen;

  Future<void> setDanmakuMaxOnScreen(int maxOnScreen) =>
      setDanmakuSettings(danmakuSettings.copyWith(maxOnScreen: maxOnScreen));

  // ---------------------------------------------------------------------------
  // 30-day MediaMeta Disk Cache (`media_meta_cache.json`)
  // ---------------------------------------------------------------------------

  Future<Map<String, MediaMeta>> _loadMetaCacheMap() {
    if (_metaCacheDisk != null) return Future.value(_metaCacheDisk!);
    return _metaCacheLoadFuture ??= _loadMetaCacheMapInternal();
  }

  Future<Map<String, MediaMeta>> _loadMetaCacheMapInternal() async {
    final dir = await _ensureSupportDir();
    final file = File(
      '${dir.path}${Platform.pathSeparator}$mediaMetaCacheFileName',
    );
    final map = <String, MediaMeta>{};
    if (file.existsSync()) {
      try {
        final raw = file.readAsStringSync();
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final now = DateTime.now().millisecondsSinceEpoch;
          decoded.forEach((key, value) {
            if (value is Map) {
              final meta = MediaMeta.fromJson(Map<String, dynamic>.from(value));
              if (!meta.isExpired(now)) {
                map[key.toString()] = meta;
              }
            }
          });
        }
      } catch (_) {
        // Ignore corrupted cache and rebuild cleanly.
      }
    }
    _metaCacheDisk = map;
    return map;
  }

  Future<void> _flushMetaCacheMap() async {
    final map = _metaCacheDisk;
    if (map == null) return;
    final dir = await _ensureSupportDir();
    final file = File(
      '${dir.path}${Platform.pathSeparator}$mediaMetaCacheFileName',
    );
    final payload = map.map((k, v) => MapEntry(k, v.toJson()));
    await _atomicWriteString(file, jsonEncode(payload));
  }

  Future<MediaMeta?> readMediaMeta(String cacheKey) async {
    final map = await _loadMetaCacheMap();
    final meta = map[cacheKey];
    if (meta == null) return null;
    if (meta.isExpired()) {
      map.remove(cacheKey);
      return null;
    }
    return meta;
  }

  Future<void> writeMediaMeta(String cacheKey, MediaMeta meta) async {
    if (meta.isTempFailure) return; // Never persist transient network failures.
    final map = await _loadMetaCacheMap();
    map[cacheKey] = meta;
    // Cap disk cache at 2000 entries by evicting oldest entries.
    if (map.length > 2000) {
      final entries = map.entries.toList()
        ..sort((a, b) => a.value.cachedAt.compareTo(b.value.cachedAt));
      final removeCount = map.length - 1800;
      for (var i = 0; i < removeCount; i++) {
        map.remove(entries[i].key);
      }
    }
    await _flushMetaCacheMap();
  }

  Future<int> getMediaMetaCacheCount() async {
    final map = await _loadMetaCacheMap();
    final now = DateTime.now().millisecondsSinceEpoch;
    map.removeWhere((_, v) => v.isExpired(now));
    return map.length;
  }

  Future<void> pruneExpiredMediaMeta() async {
    final map = await _loadMetaCacheMap();
    final now = DateTime.now().millisecondsSinceEpoch;
    final before = map.length;
    map.removeWhere((_, v) => v.isExpired(now));
    if (map.length != before) {
      await _flushMetaCacheMap();
    }
  }

  Future<void> clearMediaMetaCache() async {
    _metaCacheDisk = <String, MediaMeta>{};
    _metaCacheLoadFuture = null;
    final dir = await _ensureSupportDir();
    final file = File(
      '${dir.path}${Platform.pathSeparator}$mediaMetaCacheFileName',
    );
    await _runSerializedWrite(file.path, () async {
      if (file.existsSync()) {
        await file.delete();
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Home Stale-While-Revalidate Local Snapshot (`home_snapshot.json`)
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> _loadHomeSnapshots() {
    if (_homeSnapshotsDisk != null) return Future.value(_homeSnapshotsDisk!);
    return _homeSnapshotsLoadFuture ??= _loadHomeSnapshotsInternal();
  }

  Future<Map<String, dynamic>> _loadHomeSnapshotsInternal() async {
    final dir = await _ensureSupportDir();
    final file = File(
      '${dir.path}${Platform.pathSeparator}$homeSnapshotFileName',
    );
    final map = <String, dynamic>{};
    if (file.existsSync()) {
      try {
        final raw = file.readAsStringSync();
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) => map[k.toString()] = v);
        }
      } catch (_) {
        // Ignore corrupted snapshot.
      }
    }
    _homeSnapshotsDisk = map;
    return map;
  }

  Future<HomePageData?> readHomeSnapshot(
    String siteKey, {
    String? sourceId,
  }) async {
    if (siteKey.isEmpty) return null;
    final map = await _loadHomeSnapshots();
    final entry = map[siteKey];
    if (entry is! Map) return null;
    if (sourceId != null && entry['sourceId'] != sourceId) return null;
    final data = entry['data'];
    if (data is! Map) return null;
    try {
      return HomePageData.fromJson(Map<String, dynamic>.from(data));
    } catch (_) {
      return null;
    }
  }

  Future<void> writeHomeSnapshot(
    String siteKey,
    HomePageData data, {
    String? sourceId,
  }) async {
    if (siteKey.isEmpty) return;
    final map = await _loadHomeSnapshots();
    map[siteKey] = {
      'sourceId': ?sourceId,
      'savedAt': DateTime.now().millisecondsSinceEpoch,
      'data': data.toJson(),
    };
    final dir = await _ensureSupportDir();
    final file = File(
      '${dir.path}${Platform.pathSeparator}$homeSnapshotFileName',
    );
    await _atomicWriteString(file, jsonEncode(map));
  }

  Future<void> clearHomeSnapshots() async {
    _homeSnapshotsDisk = <String, dynamic>{};
    _homeSnapshotsLoadFuture = null;
    final dir = await _ensureSupportDir();
    final file = File(
      '${dir.path}${Platform.pathSeparator}$homeSnapshotFileName',
    );
    await _runSerializedWrite(file.path, () async {
      if (file.existsSync()) {
        await file.delete();
      }
    });
  }

  Future<void> _runSerializedWrite(
    String lockKey,
    Future<void> Function() action,
  ) {
    final prev = _writeLocks[lockKey] ?? Future<void>.value();
    final next = prev.catchError((_) {}).then((_) => action());
    _writeLocks[lockKey] = next;
    return next.whenComplete(() {
      if (identical(_writeLocks[lockKey], next)) {
        _writeLocks.remove(lockKey);
      }
    });
  }

  Future<void> _atomicWriteString(File target, String content) {
    return _runSerializedWrite(target.path, () async {
      final stamp = DateTime.now().microsecondsSinceEpoch;
      final tmp = File('${target.path}.$stamp.${_tmpCounter++}.tmp');
      try {
        await tmp.writeAsString(content, flush: true);
        if (target.existsSync()) {
          await target.delete();
        }
        await tmp.rename(target.path);
      } catch (_) {
        if (tmp.existsSync()) {
          try {
            await tmp.delete();
          } catch (_) {
            // Ignore temp cleanup failure.
          }
        }
        rethrow;
      }
    });
  }
}
