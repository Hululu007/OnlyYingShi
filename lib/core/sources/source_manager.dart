import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../cloud/local_stream_proxy.dart';
import '../live/live_models.dart';
import '../cloud/pan_resolver.dart';
import '../metadata/media_meta_service.dart';
import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../storage/storage_service.dart';
import '../sync/lan_history_sync.dart';
import '../update/update_service.dart';
import '../utils/crash_blackbox.dart';
import '../utils/http_client.dart';
import '../utils/poster_url_sanitizer.dart';
import '../utils/title_cleaner.dart';
import '../../host/bundle_credential_vault.dart';
import 'catpaw_bundle_host.dart';
import 'catvod_js_engine.dart';
import 'douban_discovery_engine.dart';
import 'pinyin_suggest_service.dart';
import 'parse_resolver.dart';
import 'play_source_parser.dart';
import 'subscription_loader.dart';

typedef _CatalogSnapshot = ({
  String url,
  MultiRepoConfig? manifest,
  String activeKey,
  List<SiteConfig> sites,
});

/// Unified application controller (`ChangeNotifier`) coordinating CatVod
/// subscriptions, instant 0.1s Stale-While-Revalidate home snapshots, category
/// paging, detail loading with automatic cloud share expansion, and concurrent
/// multi-site aggregate search (always ranking pan/wogg sites first).
class SourceManager extends ChangeNotifier {
  SourceManager({
    required this.storage,
    LanHistorySync? lanHistorySync,
    HttpClient? httpClient,
    CatVodJsEngine? catvodJsEngine,
    PanResolver? panResolver,
    SubscriptionLoader? subscriptionLoader,
    MediaMetaService? mediaMetaService,
    DoubanDiscoveryEngine? doubanDiscoveryEngine,
    PinyinSuggestService? pinyinSuggestService,
    UpdateService? updateService,
    this._credentialVault,
    this.singleBundleOnly = false,
  }) : lanHistorySync = lanHistorySync ?? LanHistorySync(storage),
       _http = httpClient ?? HttpClient() {
    _catvodJsEngine = catvodJsEngine ?? CatVodJsEngine(httpClient: _http);
    _panResolver =
        panResolver ??
        PanResolver(
          storage: storage,
          httpClient: _http,
          streamProxy: LocalStreamProxy(dohResolver: _http.dohResolver),
        );
    _subscriptionLoader =
        subscriptionLoader ?? SubscriptionLoader(httpClient: _http);
    _mediaMetaService =
        mediaMetaService ??
        MediaMetaService(storage: storage, httpClient: _http);
    _doubanDiscovery =
        doubanDiscoveryEngine ?? DoubanDiscoveryEngine(httpClient: _http);
    _pinyinSuggest =
        pinyinSuggestService ?? PinyinSuggestService(httpClient: _http);
    _updateService = updateService ?? UpdateService();
  }

  final StorageService storage;

  bool get navAutoHide => storage.navAutoHide;

  Future<void> setNavAutoHide(bool value) async {
    await storage.setNavAutoHide(value);
    notifyListeners();
  }

  final LanHistorySync lanHistorySync;

  /// Android: the :node process runs one CatPawNode bundle at a
  /// time, so an import keeps only the first bundle's sites (plus
  /// non-bundle JS sites) instead of thrashing between bundles
  /// during aggregate search. Desktop leaves this false.
  final bool singleBundleOnly;
  final BundleCredentialVault? _credentialVault;
  final HttpClient _http;
  late final CatVodJsEngine _catvodJsEngine;
  late final PanResolver _panResolver;
  late final SubscriptionLoader _subscriptionLoader;
  late final MediaMetaService _mediaMetaService;
  late final DoubanDiscoveryEngine _doubanDiscovery;
  late final PinyinSuggestService _pinyinSuggest;
  late final UpdateService _updateService;

  List<SiteConfig> _sites = const [];
  List<ParseConfig> _parses = const [];
  List<ParseConfig> get parseConfigs => _parses;
  static const _kParses = 'parse_configs_v1';
  List<LiveSourceConfig> _storedLiveSources = const [];
  MultiRepoConfig? _multiRepoConfig;
  bool _isSwitchingRepo = false;
  int _operation = 0;
  int _homeRequest = 0;
  int _catalogRevision = 0;
  final _searches = <void Function()>{};

  void _cancelSearches() {
    for (final stop in _searches.toList()) {
      stop();
    }
  }

  void _catalogChanged() {
    _catalogRevision++;
    _cancelSearches();
  }

  int get catalogRevision => _catalogRevision;
  int get selectionRevision => _operation;
  String get activeSourceId => activeSite?.sourceId ?? '';
  String _subscriptionUrl = '';
  final _inspections = <String, StoreHouseInspectionResult>{};
  String _activeSiteKey = '';
  HomePageData _homeData = const HomePageData();
  bool _isLoadingHome = false;
  String _homeError = '';
  bool _initialized = false;

  CatVodJsEngine get catvodJsEngine => _catvodJsEngine;

  /// Distinct CatPawNode bundle URLs referenced by current sites,
  /// in site order (stripped of credentials; host restores them).
  List<String> get bundleUrls {
    final seen = <String>{};
    final out = <String>[];
    for (final site in _sites) {
      final parsed = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
      if (parsed != null && seen.add(parsed.bundleUrl)) {
        out.add(parsed.bundleUrl);
      }
    }
    return out;
  }

  /// Bundle URL of the active site when it is a bundle site, else
  /// the first imported bundle, else null (no config center).
  String? get activeBundleUrl {
    final active = activeSite;
    if (active != null) {
      final parsed = CatPawBundleHost.parseBundleSiteUrl(active.apiUrl);
      if (parsed != null) return parsed.bundleUrl;
    }
    final urls = bundleUrls;
    return urls.isEmpty ? null : urls.first;
  }

  PanResolver get panResolver => _panResolver;
  MediaMetaService get mediaMetaService => _mediaMetaService;
  SubscriptionLoader get subscriptionLoader => _subscriptionLoader;
  UpdateService get updateService => _updateService;

  List<SiteConfig> get sites => _sites;

  /// All live playlists: persisted manual/subscription sources plus any
  /// 直播站 entries among imported sites, deduped by URL.
  List<LiveSourceConfig> get liveSources {
    final byUrl = <String, LiveSourceConfig>{};
    for (final s in _storedLiveSources) {
      byUrl[s.url] = s;
    }
    for (final site in _sites) {
      if (site.isLiveSite) {
        byUrl.putIfAbsent(
          site.apiUrl,
          () => LiveSourceConfig(
            name: site.name,
            url: site.apiUrl,
            origin: LiveSourceOrigin.site,
            siteKey: site.isLiveSpiderSite ? site.key : '',
          ),
        );
      }
    }
    return List.unmodifiable(byUrl.values);
  }

  Future<void> addLiveSource(String name, String url) async {
    final trimmedUrl = HttpClient.normalizeUrl(url.trim());
    if (trimmedUrl.isEmpty) return;
    final next = [
      for (final s in _storedLiveSources)
        if (s.url != trimmedUrl) s,
      LiveSourceConfig(
        name: name.trim().isEmpty ? '直播源' : name.trim(),
        url: trimmedUrl,
      ),
    ];
    _storedLiveSources = List.unmodifiable(next);
    await storage.saveLiveSources(next);
    notifyListeners();
  }

  Future<void> removeLiveSource(String url) async {
    final next = [
      for (final s in _storedLiveSources)
        if (s.url != url) s,
    ];
    if (next.length == _storedLiveSources.length) return;
    _storedLiveSources = List.unmodifiable(next);
    await storage.saveLiveSources(next);
    notifyListeners();
  }

  /// Fetches and parses a live playlist (M3U/TXT) into channels.
  /// Cat-bundle `lives` URLs point at the bundle's loopback proxy with
  /// the port from import time; ports change every restart, so fetching
  /// the stored URL verbatim hits connection-refused on a dead port
  /// (v1.3.5 Mac live). Rewrite loopback to the running bundle's fresh
  /// port, booting the bundle first. Plain m3u/txt URLs pass through.
  Future<String> resolveLiveUrl(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.host != '127.0.0.1' && uri.host != 'localhost')) {
      return url;
    }
    final bundleUrl = activeBundleUrl;
    if (bundleUrl == null || bundleUrl.isEmpty) return url;
    final port = await _catvodJsEngine.catPawHost.ensureBundlePort(bundleUrl);
    return uri.replace(host: '127.0.0.1', port: port).toString();
  }

  /// Rewrites a bundle-advertised loopback URL (danmuSearchUrl, live
  /// playlist, config page: nominal port from config time) onto the
  /// running bundle's fresh port, booting it first. Non-loopback
  /// URLs pass through untouched.
  Future<String> resolveBundleLoopbackUrl(String url) => resolveLiveUrl(url);

  /// v1.4.13: bundle built-in danmaku search page derived from the
  /// RUNNING bundle, for bundles whose /config does not advertise
  /// danmuSearchUrl (or whose stored sites predate it). Without
  /// this the player's danmaku loader never even created the
  /// bundle candidate — 猫源自带弹幕源没被识别, auto + manual
  /// search both reported 未搜到. Returns '' when no bundle site
  /// is imported; a bundle without danmu fails its setting probe
  /// in the loader and no dead search page is advertised.
  Future<String> bundleDanmuSearchUrl() async {
    final bundleUrl = activeBundleUrl;
    if (bundleUrl == null || bundleUrl.isEmpty) return '';
    final port = await _catvodJsEngine.catPawHost.ensureBundlePort(bundleUrl);
    return 'http://127.0.0.1:$port/website/danmu/fe';
  }

  /// v1.4.1 poster regression: bundle-served poster URLs are loopback
  /// proxy URLs carrying the port from fetch/snapshot time. A bundle
  /// restart (auto-update, local-package import, switch) changes the
  /// port and every home cover dies while titles remain. Rewrite
  /// loopback posters onto the running bundle's current port whenever
  /// home/category items are published.
  String rewriteLoopbackPoster(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.host != '127.0.0.1' && uri.host != 'localhost')) {
      return url;
    }
    final bundleUrl = activeBundleUrl;
    if (bundleUrl == null || bundleUrl.isEmpty) return url;
    final port = _catvodJsEngine.catPawHost.runningPort(bundleUrl);
    if (port == null || port == uri.port) return url;
    return uri.replace(host: '127.0.0.1', port: port).toString();
  }

  List<VodItem> _rewriteLoopbackPosters(List<VodItem> items) => [
    for (final item in items)
      item.posterUrl.isEmpty
          ? item
          : item.copyWith(posterUrl: rewriteLoopbackPoster(item.posterUrl)),
  ];

  HomePageData _rewriteHomePosters(HomePageData data) =>
      data.copyWith(items: _rewriteLoopbackPosters(data.items));

  /// Channels of a live SPIDER site (bundle has no `lives` array):
  /// home items first, else walk its categories. Each channel keeps
  /// siteKey+vodId so tap resolves detail->play instead of treating
  /// the spider route as an m3u playlist.
  Future<List<LiveChannel>> _fetchLiveSpiderChannels(SiteConfig site) async {
    final home = await _catvodJsEngine.fetchHome(site);
    final channels = <LiveChannel>[];
    final seen = <String>{};
    void addItems(List<VodItem> items, String group) {
      for (final item in items) {
        if (item.title.trim().isEmpty || item.id.trim().isEmpty) continue;
        if (!seen.add('${site.key}|${item.id}')) continue;
        channels.add(
          LiveChannel(
            name: item.title.trim(),
            url: '',
            group: group.isNotEmpty ? group : item.remarks.trim(),
            logoUrl: item.posterUrl,
            siteKey: site.key,
            vodId: item.id,
          ),
        );
      }
    }

    addItems(home.items, '');
    if (channels.isEmpty) {
      for (final cat in home.categories.take(8)) {
        try {
          final items = await _catvodJsEngine.fetchCategory(site, cat.typeId);
          addItems(items, cat.typeName);
        } catch (_) {
          // One dead category must not sink the whole live source.
        }
      }
    }
    return channels;
  }

  /// Resolves a spider live channel to a playable stream URL via
  /// detail -> first episode -> play. Playlist channels return
  /// their URL unchanged.
  Future<String> resolveLiveChannelUrl(LiveChannel channel) async {
    if (!channel.isSpiderChannel) return channel.url;
    final site = _findSiteByKey(channel.siteKey);
    if (site == null) throw StateError('直播站源已不存在，请重新导入猫源');
    final detail = await _catvodJsEngine.fetchDetail(
      site,
      channel.vodId,
      fallbackTitle: channel.name,
    );
    final episodes = <PlayEpisode>[
      for (final s in detail?.playSources ?? const <PlaySource>[])
        ...s.episodes,
    ];
    if (episodes.isEmpty) {
      throw StateError('该频道未返回播放线路');
    }
    final stream = await resolveEpisodeStream(
      episodes.first,
      siteKey: site.key,
    );
    if (stream.url.trim().isEmpty) throw StateError('该频道解析不到播放地址');
    return resolveLiveUrl(stream.url);
  }

  Future<List<LiveChannel>> fetchLiveChannels(LiveSourceConfig source) async {
    if (source.isSpiderSite) {
      final site = _findSiteByKey(source.siteKey);
      if (site == null) throw StateError('直播站源已不存在，请重新导入猫源');
      return _fetchLiveSpiderChannels(site);
    }
    final url = await resolveLiveUrl(source.url);
    final text = await _http.getTextSmartEncoding(url);
    final channels = LivePlaylistParser.parse(text, baseUrl: url);
    // Channel URLs may also carry the stale loopback port.
    final out = <LiveChannel>[];
    for (final ch in channels) {
      out.add(
        LiveChannel(
          name: ch.name,
          url: await resolveLiveUrl(ch.url),
          group: ch.group,
          logoUrl: ch.logoUrl,
        ),
      );
    }
    return out;
  }

  /// Built-in Douban Discovery virtual site pinned #1 followed by every
  /// enabled bundle site in settings order, including info (`indexs`)
  /// sites such as the bundle's own recommendation / calendar entries
  /// (v1.3.2: cat-bundle sites must all show unless the user disabled
  /// them). Only config-center and live pseudo-sites stay out (they have
  /// their own pinned entries / tab).
  List<SiteConfig> get allBrowsableSites => List<SiteConfig>.unmodifiable([
    DoubanDiscoveryEngine.virtualSite,
    ..._sites.where(
      (s) =>
          s.enabled &&
          !s.isConfigCenterSite &&
          !s.isLiveSite &&
          !s.isPushSite &&
          !s.isWebPageSite,
    ),
  ]);

  /// Cover-tap routing by site TYPE, never by name (v1.3.2): info/index
  /// sites (built-in Douban wall, bundle `indexs` recommendation /
  /// calendar, whatever a given bundle calls them) aggregate-search;
  /// content sites go straight to detail.
  bool shouldAggregateOnTap(String siteKey) {
    if (DoubanDiscoveryEngine.isDoubanSiteKey(siteKey)) return true;
    final site = _findSiteByKey(siteKey);
    return site != null && site.isInfoSite && !site.isConfigCenterSite;
  }

  MultiRepoConfig? get multiRepoConfig => _multiRepoConfig;
  bool get isMultiRepo => _multiRepoConfig?.isMultiRepo ?? false;
  bool get isSwitchingRepo => _isSwitchingRepo;
  List<StoreHouseItem> get storeHouses =>
      _multiRepoConfig?.storeHouses ?? const [];
  List<RepoRouteItem> get repoRoutes => _multiRepoConfig?.routes ?? const [];
  String get activeRepoDisplayName => _multiRepoConfig?.displayLabel ?? '';
  String get activeSiteKey => _activeSiteKey;
  HomePageData get homeData => _homeData;
  bool get isLoadingHome => _isLoadingHome;
  String get homeError => _homeError;
  bool get isInitialized => _initialized;

  /// Returns true once the user has bound Quark, UC, or Baidu cloud drive Cookie.
  bool get hasCloudDriveBound =>
      storage.isInitialized &&
      (storage.quarkCookie.trim().isNotEmpty ||
          storage.ucCookie.trim().isNotEmpty ||
          storage.baiduCookie.trim().isNotEmpty);

  /// Returns `true` when [siteKey] corresponds to a cloud-drive pan site
  /// (wogg / 玩偶 style CatVod site), `false` for a direct streaming site, or
  /// `null` when unknown / Douban discovery meta wall.
  bool? isPanSiteKey(String siteKey) {
    final trimmed = siteKey.trim();
    if (trimmed.isEmpty || DoubanDiscoveryEngine.isDoubanSiteKey(trimmed)) {
      return null;
    }
    for (final s in _sites) {
      if (s.key == trimmed) return isPanPrioritySite(s);
    }
    if (isWoggPrioritySite(siteName: trimmed, siteKey: trimmed)) {
      return true;
    }
    return null;
  }

  SiteConfig? get activeSite {
    if (_activeSiteKey.isEmpty ||
        DoubanDiscoveryEngine.isDoubanSiteKey(_activeSiteKey)) {
      return DoubanDiscoveryEngine.virtualSite;
    }
    for (final s in _sites) {
      if (s.key == _activeSiteKey &&
          s.enabled &&
          (s.isContentSite || s.isInfoSite)) {
        return s;
      }
    }
    return DoubanDiscoveryEngine.virtualSite;
  }

  bool _disposed = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    lanHistorySync.dispose();
    _cancelSearches();
    _operation++;
    _homeRequest++;
    unawaited(_catvodJsEngine.dispose());
    super.dispose();
  }

  /// Initializes storage, restores persisted sites, and synchronously loads
  /// the cached home snapshot for instant 0.1s SWR startup.
  Future<void> init() async {
    if (!storage.isInitialized) {
      await storage.init();
    }
    _loadSiteOverrides();
    _sites = List.unmodifiable(
      _sortSitesByOrder(
        _applySiteOverrides(
          storage
              .getSites()
              .where((s) => !DoubanDiscoveryEngine.isDoubanSiteKey(s.key))
              .toList(),
        ),
      ),
    );
    _subscriptionUrl = storage.subscriptionUrl;
    try {
      final rawParses = storage.stringSetting(_kParses);
      if (rawParses.isNotEmpty) {
        final d = jsonDecode(rawParses);
        if (d is List) {
          _parses = [
            for (final e in d)
              if (ParseConfig.fromJson(e) != null) ParseConfig.fromJson(e)!,
          ];
        }
      }
    } catch (_) {}
    _storedLiveSources = storage.getLiveSources();
    _multiRepoConfig = _freezeManifest(storage.getMultiRepoConfig());
    _activeSiteKey = storage.activeSiteKey;
    await _migratePlaintextCredentials();
    if (_sites.isEmpty) {
      _activeSiteKey = DoubanDiscoveryEngine.siteKey;
    } else if (_activeSiteKey.isEmpty ||
        DoubanDiscoveryEngine.isDoubanSiteKey(_activeSiteKey) ||
        !_sites.any(
          (s) =>
              s.key == _activeSiteKey &&
              s.enabled &&
              (s.isContentSite || s.isInfoSite),
        )) {
      _activeSiteKey = _defaultHomeKey();
    }

    _written = _snapshot;
    final request = _homeRequest;
    final current = activeSite;
    if (current != null) {
      final cached = await _cachedHome(current);
      if (request == _homeRequest && cached != null && !cached.isEmpty) {
        _homeData = cached;
      }
    }

    _initialized = true;
    notifyListeners();
  }

  /// One-time migration: pre-graft builds persisted credential-bearing
  /// subscription/bundle/warehouse URLs in plaintext
  /// shared_preferences. Move the secrets into secure storage and
  /// rewrite the plaintext copies stripped. No-op without a vault
  /// (tests) or when nothing carries userInfo.
  Future<void> _migratePlaintextCredentials() async {
    final vault = _credentialVault;
    if (vault == null) return;
    final scrubbedUrl = BundleCredentialVault.hasUserInfo(_subscriptionUrl)
        ? await vault.remember(_subscriptionUrl)
        : _subscriptionUrl;
    final scrubbedSites = await vault.scrubSites(_sites.toList());
    final scrubbedManifest = await vault.scrubManifest(_multiRepoConfig);
    final sitesChanged =
        scrubbedSites.length != _sites.length ||
        scrubbedSites.asMap().entries.any(
          (e) => !mapEquals(e.value.toJson(), _sites[e.key].toJson()),
        );
    final manifestChanged =
        scrubbedManifest?.toJson().toString() !=
        _multiRepoConfig?.toJson().toString();
    if (scrubbedUrl == _subscriptionUrl && !sitesChanged && !manifestChanged) {
      return;
    }
    _subscriptionUrl = scrubbedUrl;
    _sites = List.unmodifiable(_sortSitesByOrder(scrubbedSites));
    _multiRepoConfig = _freezeManifest(scrubbedManifest);
    await Future.wait([
      storage.setSubscriptionUrl(_subscriptionUrl),
      storage.saveSites(_sites),
      storage.saveMultiRepoConfig(_multiRepoConfig),
    ]);
  }

  static MultiRepoConfig? _freezeManifest(MultiRepoConfig? config) {
    if (config == null || !config.isMultiRepo) return null;
    return config.copyWith(
      storeHouses: List.unmodifiable(config.storeHouses),
      routes: List.unmodifiable(config.routes),
    );
  }

  int _beginSelection({bool busy = false}) {
    if (busy) _cancelSearches();
    final id = ++_operation;
    if (_isSwitchingRepo != busy) {
      _isSwitchingRepo = busy;
      if (busy) notifyListeners();
    }
    return id;
  }

  static const _obsolete = SubscriptionImportResult(warnings: ['已切换到其他选择']);

  Future<SubscriptionImportResult> _select(
    Future<SubscriptionImportResult> Function() load, {
    String? url,
    bool refresh = false,
    int? operation,
  }) async {
    final id = operation ?? _beginSelection(busy: true);
    try {
      final result = await load();
      if (id != _operation) return _obsolete;
      if (!result.usable &&
          (refresh || url == null || result.multiRepo?.isMultiRepo != true)) {
        return result;
      }
      final keep = refresh && result.sites.any((s) => s.key == _activeSiteKey);
      _isSwitchingRepo = false;
      final applied = await _applyImportResult(
        result,
        subscriptionUrl: url,
        activateFirstSite: !keep,
        updateMultiRepo: true,
        scheduleHome: true,
      );
      return id == _operation ? applied : _obsolete;
    } catch (_) {
      if (id != _operation) return _obsolete;
      rethrow;
    } finally {
      if (id == _operation && _isSwitchingRepo) {
        _isSwitchingRepo = false;
        notifyListeners();
      }
    }
  }

  Future<SubscriptionImportResult> importSubscription(String url) => _select(
    () => _subscriptionLoader.loadFromUrl(url),
    url: HttpClient.normalizeUrl(url),
  );

  Future<SubscriptionImportResult> importSubscriptionText(
    String rawText, {
    String? baseUrl,
  }) => _select(
    () => _subscriptionLoader.loadFromText(rawText, baseUrl: baseUrl),
    url: HttpClient.normalizeUrl(baseUrl ?? ''),
  );

  static const _kBundleMd5ByUrl = 'bundle_md5_by_url_v1';
  bool _checkingCatUpdate = false;

  /// `index.js.md5` manifest URL for the current cat source, derived
  /// from the subscription link or the bundle sites it produced.
  String get catSourceMd5ManifestUrl {
    String derive(String url) {
      final u = url.trim();
      if (u.isEmpty) return '';
      final lower = u.toLowerCase().split('?').first;
      if (lower.endsWith('.js.md5') || lower.endsWith('.mjs.md5')) return u;
      if (lower.endsWith('.js') || lower.endsWith('.mjs')) return '$u.md5';
      return '';
    }

    final fromSub = derive(_multiRepoConfig?.rootUrl ?? _subscriptionUrl);
    if (fromSub.isNotEmpty) return fromSub;
    for (final url in _extractCatPawBundleUrls(_sites)) {
      final d = derive(url);
      if (d.isNotEmpty) return d;
    }
    return '';
  }

  Map<String, String> _knownBundleMd5() {
    try {
      final raw = storage.stringSetting(_kBundleMd5ByUrl);
      if (raw.isEmpty) return {};
      final d = jsonDecode(raw);
      if (d is Map) {
        return {
          for (final e in d.entries) '${e.key}': '${e.value}'.toLowerCase(),
        };
      }
    } catch (_) {}
    return {};
  }

  Future<void> _recordBundleMd5(String md5) async {
    final manifest = catSourceMd5ManifestUrl;
    if (manifest.isEmpty || md5.isEmpty) return;
    final map = _knownBundleMd5()
      ..[HttpClient.stripUserInfoForDisplay(manifest)] = md5
          .trim()
          .toLowerCase();
    await storage.setStringSetting(_kBundleMd5ByUrl, jsonEncode(map));
  }

  /// Auto-sync author fixes (v1.3.9): compare the author's current
  /// `index.js.md5` with the md5 we last imported; when it changed
  /// (or is unknown for an existing source), refresh the subscription
  /// so the new bundle + sites + homepage replace the stale cache
  /// without the user re-importing by hand. Returns true when an
  /// update was applied. Failures keep the old source untouched.
  Future<bool> checkCatSourceUpdate() async {
    if (_checkingCatUpdate || _sites.isEmpty) return false;
    // Local packages update by re-importing a new file, never by
    // fetching a file:// manifest over HTTP.
    if (_subscriptionUrl.startsWith('file://')) return false;
    final manifest = catSourceMd5ManifestUrl;
    if (manifest.isEmpty) return false;
    _checkingCatUpdate = true;
    try {
      var fetchUrl = manifest;
      final vault = _credentialVault;
      if (vault != null) fetchUrl = await vault.resolve(manifest);
      final text = await _http.getText(
        fetchUrl,
        headers: const {'User-Agent': 'okhttp/3.15'},
        receiveTimeout: const Duration(seconds: 10),
      );
      final remoteMd5 = SubscriptionLoader.parseMd5Manifest(text);
      if (remoteMd5.isEmpty) return false;
      final known =
          _knownBundleMd5()[HttpClient.stripUserInfoForDisplay(manifest)] ?? '';
      if (known == remoteMd5) return false;
      final result = await refreshSubscription();
      if (result == null || !result.usable) return false;
      await _recordBundleMd5(remoteMd5);
      return true;
    } catch (_) {
      return false;
    } finally {
      _checkingCatUpdate = false;
    }
  }

  Future<SubscriptionImportResult?> refreshSubscription() async {
    final current = _multiRepoConfig;
    final url = current?.rootUrl ?? _subscriptionUrl;
    if (url.isEmpty) return null;
    _inspections.clear();
    return _select(
      () => _subscriptionLoader.loadFromUrl(
        url,
        preferredStoreHouseUrl: current?.activeStoreHouseUrl,
        preferredStoreHouseName: current?.activeStoreHouseName,
        preferredRouteUrl: current?.activeRouteUrl,
        preferredRouteName: current?.activeRouteName,
      ),
      url: url,
      refresh: true,
    );
  }

  Future<StoreHouseInspectionResult> inspectStoreHouse(
    int storeHouseIndex,
  ) async {
    final current = _multiRepoConfig;
    if (current == null) throw RangeError('无效的仓库索引: $storeHouseIndex');
    final sh = current.storeHouses[storeHouseIndex];
    final cached = _inspections[sh.url];
    if (cached != null) return cached;
    final id = _operation;
    final inspected = await _subscriptionLoader.inspectStoreHouse(sh);
    if (id == _operation &&
        identical(current, _multiRepoConfig) &&
        (inspected.hasRoutes || inspected.directResult?.usable == true)) {
      _inspections[sh.url] = inspected;
    }
    return inspected;
  }

  // Keep the intent alive even when the dialog closes during inspection.
  Future<StoreHouseInspectionResult> openStoreHouse(int index) async {
    final sh = _multiRepoConfig!.storeHouses[index];
    final id = _beginSelection(busy: true);
    try {
      final inspected = await inspectStoreHouse(index);
      if (id != _operation) {
        return StoreHouseInspectionResult(
          storeHouse: sh,
          directResult: _obsolete,
        );
      }
      if (inspected.hasRoutes) return inspected;
      final result = await _select(
        () async => _warehouseResult(
          index,
          inspected.directResult ??
              const SubscriptionImportResult(warnings: ['该仓库未包含有效站源']),
        ),
        operation: id,
      );
      return StoreHouseInspectionResult(storeHouse: sh, directResult: result);
    } catch (_) {
      if (id == _operation) rethrow;
      return StoreHouseInspectionResult(
        storeHouse: sh,
        directResult: _obsolete,
      );
    } finally {
      if (id == _operation && _isSwitchingRepo) {
        _isSwitchingRepo = false;
        notifyListeners();
      }
    }
  }

  SubscriptionImportResult _warehouseResult(
    int index,
    SubscriptionImportResult result,
  ) {
    final current = _multiRepoConfig!;
    final sh = current.storeHouses[index];
    return result.withSelection(
      result.usable
          ? current.copyWith(
              activeStoreHouseIndex: index,
              activeStoreHouseName: sh.name,
              activeStoreHouseUrl: sh.url,
              routes: const [],
              activeRouteIndex: -1,
              activeRouteName: '',
              activeRouteUrl: '',
            )
          : current,
    );
  }

  Future<SubscriptionImportResult> switchStoreHouse(
    int storeHouseIndex, {
    int? preferredRouteIndex,
  }) => _select(() async {
    final id = _operation;
    final inspected = await inspectStoreHouse(storeHouseIndex);
    if (id != _operation) return _obsolete;
    final routes = inspected.routes;
    if (routes.isEmpty) {
      return _warehouseResult(
        storeHouseIndex,
        inspected.directResult ??
            const SubscriptionImportResult(warnings: ['该仓库未包含有效站源']),
      );
    }
    final warnings = <String>[];
    var skipped = 0;
    var skippedPython = 0;
    if (preferredRouteIndex != null) {
      RangeError.checkValidIndex(preferredRouteIndex, routes);
    }
    final indices = preferredRouteIndex == null
        ? Iterable<int>.generate(routes.length)
        : [preferredRouteIndex];
    for (final index in indices) {
      final route = routes[index];
      try {
        final result = await _loadRoute(route, index, routes, storeHouseIndex);
        if (id != _operation) return _obsolete;
        if (result.usable) {
          return result.withSelection(
            result.multiRepo,
            messages: [...warnings, ...result.warnings],
            skippedPython: skippedPython + result.skippedPythonCount,
          );
        }
        skipped += result.skippedJarCount;
        skippedPython += result.skippedPythonCount;
        warnings.addAll(result.warnings);
      } on Exception catch (e) {
        if (id != _operation) return _obsolete;
        warnings.add(
          '线路「${route.name}」加载失败：${HttpClient.redactCredentialsInText('$e')}',
        );
      }
    }
    return SubscriptionImportResult(
      warnings: warnings,
      skippedJarCount: skipped,
      skippedPythonCount: skippedPython,
      multiRepo: _multiRepoConfig,
    );
  });

  Future<SubscriptionImportResult> _loadRoute(
    RepoRouteItem route,
    int index,
    List<RepoRouteItem> routes,
    int warehouse,
  ) async {
    final current = _multiRepoConfig!;
    final sh = warehouse >= 0 ? current.storeHouses[warehouse] : null;
    final loaded = await _subscriptionLoader.loadFromUrl(
      route.url,
      depth: sh == null ? 1 : 2,
    );
    if (!loaded.usable) return loaded.withSelection(current);
    return loaded.withSelection(
      current.copyWith(
        activeStoreHouseIndex: warehouse,
        activeStoreHouseName: sh?.name ?? '',
        activeStoreHouseUrl: sh?.url ?? '',
        routes: routes,
        activeRouteIndex: index,
        activeRouteName: route.name,
        activeRouteUrl: route.url,
      ),
    );
  }

  Future<SubscriptionImportResult> switchRepoRoute(
    RepoRouteItem route, {
    int? routeIndex,
    StoreHouseItem? storeHouse,
    int? storeHouseIndex,
    List<RepoRouteItem>? routesOverride,
  }) => _select(() {
    final current = _multiRepoConfig;
    if (current == null) throw StateError('当前不是多仓订阅，无法切换线路');
    final routes = routesOverride ?? current.routes;
    final index =
        routeIndex != null &&
            routeIndex >= 0 &&
            routes.elementAtOrNull(routeIndex)?.url == route.url
        ? routeIndex
        : routes.indexWhere((r) => r.url == route.url);
    if (index < 0) throw StateError('线路清单已变更，请重新选择');
    final warehouse = storeHouse == null
        ? storeHouseIndex ?? current.activeStoreHouseIndex
        : current.storeHouses.indexWhere((s) => s.url == storeHouse.url);
    if (storeHouse != null && warehouse < 0) {
      throw StateError('仓库清单已变更，请重新选择');
    }
    return _loadRoute(route, index, routes, warehouse);
  });

  Future<void> applySubscriptionResult(
    SubscriptionImportResult result, {
    String? subscriptionUrl,
    bool activateFirstSite = false,
    bool updateMultiRepo = false,
  }) {
    _beginSelection();
    return _applyImportResult(
      result,
      subscriptionUrl: subscriptionUrl,
      activateFirstSite: activateFirstSite,
      updateMultiRepo: updateMultiRepo,
    );
  }

  // ---------------------------------------------------------------------------
  // Site management （站源管理）: enable/disable, rename, drag reorder, delete.
  //
  // Every edit is recorded in a persisted override layer keyed by site
  // identity (hash of key + credential-stripped apiUrl), separate from
  // the site list itself. A subscription refresh replaces the site list
  // wholesale; overrides are re-applied on top (see _applyImportResult),
  // so user edits — including deletions (tombstones) — survive refresh,
  // re-import of the same subscription, and app restarts. Aggregate
  // search reads the resulting list: disabled/deleted sites are out,
  // drag order schedules sites inside each priority group.
  // ---------------------------------------------------------------------------

  final Map<String, _SiteOverride> _siteOverrides = {};

  /// Stable identity for override keying. The apiUrl is stripped of
  /// userInfo first so the identity is identical before/after the
  /// credential vault scrubs it, and only the hash is persisted.
  static String siteIdentityKey(SiteConfig site) {
    final raw =
        '${site.key}\n${HttpClient.stripUserInfoForDisplay(site.apiUrl)}';
    var fnv = 0xcbf29ce484222325;
    var djb = 5381;
    for (final unit in raw.codeUnits) {
      fnv = ((fnv ^ unit) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
      djb = ((djb * 33) ^ unit) & 0xFFFFFFFFFFFFFFFF;
    }
    return '${fnv.toRadixString(16)}-${djb.toRadixString(16)}';
  }

  void _loadSiteOverrides() {
    _siteOverrides.clear();
    final raw = storage.siteOverridesJson;
    if (raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        if (entry.value is Map) {
          _siteOverrides[entry.key.toString()] = _SiteOverride.fromJson(
            Map<String, dynamic>.from(entry.value as Map),
          );
        }
      }
    } catch (_) {
      // Corrupt override layer must never block startup; sites fall
      // back to subscription defaults.
      _siteOverrides.clear();
    }
  }

  Future<void> _saveSiteOverrides() => storage.saveSiteOverridesJson(
    jsonEncode({
      for (final e in _siteOverrides.entries)
        if (!e.value.isEmpty) e.key: e.value.toJson(),
    }),
  );

  _SiteOverride _overrideFor(SiteConfig site) =>
      _siteOverrides.putIfAbsent(siteIdentityKey(site), _SiteOverride.new);

  /// Applies the override layer to a freshly imported/restored list:
  /// tombstoned sites drop out, enabled/name/order are restored.
  /// Sites the user never ordered keep subscription order, appended
  /// after the user-ordered block so a refresh cannot reshuffle a
  /// hand-arranged list (new sites land at the end).
  List<SiteConfig> _applySiteOverrides(List<SiteConfig> input) {
    if (_siteOverrides.isEmpty) return input;
    var maxOverrideOrder = -1;
    for (final o in _siteOverrides.values) {
      if (o.order != null && o.order! > maxOverrideOrder) {
        maxOverrideOrder = o.order!;
      }
    }
    final out = <SiteConfig>[];
    for (final site in input) {
      final o = _siteOverrides[siteIdentityKey(site)];
      if (o == null) {
        out.add(
          maxOverrideOrder >= 0
              ? site.copyWith(order: maxOverrideOrder + 1 + site.order)
              : site,
        );
        continue;
      }
      if (o.deleted) continue;
      out.add(
        site.copyWith(
          enabled: o.enabled,
          name: o.name,
          nameOverridden: o.name != null ? true : null,
          order:
              o.order ??
              (maxOverrideOrder >= 0
                  ? maxOverrideOrder + 1 + site.order
                  : null),
        ),
      );
    }
    return _sortSitesByOrder(out);
  }

  /// 定版首页：未添加猫源显示自带豆瓣推荐；添加猫源后默认猫源
  /// 自带推荐页（indexs 资讯站，优先豆瓣/推荐命名），无推荐页时
  /// 用第一个内容站。
  String _defaultHomeKey() {
    if (_sites.isEmpty) return DoubanDiscoveryEngine.siteKey;
    for (final s in _sites) {
      if (s.enabled &&
          s.isInfoSite &&
          (s.name.contains('豆瓣') || s.name.contains('推荐'))) {
        return s.key;
      }
    }
    for (final s in _sites) {
      if (s.enabled && s.isInfoSite) return s.key;
    }
    return _fallbackActiveKey();
  }

  String _fallbackActiveKey() {
    for (final s in _sites) {
      if (s.enabled && s.isContentSite) return s.key;
    }
    return DoubanDiscoveryEngine.siteKey;
  }

  /// Renumbers [list] 0..n-1 and records each position as an order
  /// override, so the arrangement survives refresh.
  List<SiteConfig> _renormalizeOrders(List<SiteConfig> list) {
    final out = <SiteConfig>[];
    for (var i = 0; i < list.length; i++) {
      final site = list[i].copyWith(order: i);
      _overrideFor(site).order = i;
      out.add(site);
    }
    return out;
  }

  Future<void> _commitSiteEdit({bool cleanupBundles = false}) async {
    _catalogChanged();
    await _saveSiteOverrides();
    await _publish(
      cleanup: cleanupBundles
          ? _catvodJsEngine.stopUnusedCatPawBundles(
              keepBundleUrls: _extractCatPawBundleUrls(_sites),
            )
          : null,
    );
  }

  /// Number of tombstoned (user-deleted) sites awaiting restore.
  int get deletedSiteCount =>
      _siteOverrides.values.where((o) => o.deleted).length;

  /// Original subscription name for a renamed site, else null.
  String? originalSiteName(SiteConfig site) =>
      _siteOverrides[siteIdentityKey(site)]?.originalName;

  /// Enables/disables a site. Disabled sites leave aggregate search,
  /// the browse switcher and the active-site slot (falling back to
  /// the first enabled content site, else Douban discovery).
  Future<void> setSiteEnabled(String siteKey, bool enabled) async {
    final index = _sites.indexWhere((s) => s.key == siteKey);
    if (index < 0 || _sites[index].enabled == enabled) return;
    _beginSelection();
    final updated = List<SiteConfig>.from(_sites);
    updated[index] = updated[index].copyWith(enabled: enabled);
    _overrideFor(updated[index]).enabled = enabled;
    _sites = List.unmodifiable(updated);
    if (!enabled && _activeSiteKey == siteKey) {
      _activeSiteKey = _fallbackActiveKey();
      _resetHome();
    }
    await _commitSiteEdit();
  }

  /// Renames a site (display name everywhere, incl. search chunks).
  /// Renaming back to the subscription name clears the override.
  /// Returns false for an empty/unchanged name.
  Future<bool> renameSite(String siteKey, String newName) async {
    final name = newName.trim();
    final index = _sites.indexWhere((s) => s.key == siteKey);
    if (name.isEmpty || index < 0) return false;
    final site = _sites[index];
    // Pseudo-site detection keys off the name （配置中心/资讯站）: renaming
    // one would turn it into a content site, and renaming a content
    // site to a pseudo name would do the reverse. Both are refused.
    if (!site.isContentSite) return false;
    if (site.copyWith(name: name).isContentSite == false) return false;
    if (site.name == name) return false;
    _beginSelection();
    final override = _overrideFor(site);
    override.originalName ??= site.nameOverridden ? null : site.name;
    final backToOriginal = name == override.originalName;
    override.name = backToOriginal ? null : name;
    if (backToOriginal) override.originalName = null;
    final updated = List<SiteConfig>.from(_sites);
    updated[index] = site.copyWith(name: name, nameOverridden: !backToOriginal);
    _sites = List.unmodifiable(updated);
    await _commitSiteEdit();
    return true;
  }

  /// Restores the subscription-shipped name for a renamed site.
  Future<bool> restoreSiteName(String siteKey) async {
    final index = _sites.indexWhere((s) => s.key == siteKey);
    if (index < 0) return false;
    final original = originalSiteName(_sites[index]);
    if (original == null) return false;
    return renameSite(siteKey, original);
  }

  /// Persists a drag-reordered site list. [ordered] is the full list
  /// in its new sequence (as displayed in 站源管理）.
  Future<void> reorderSites(List<SiteConfig> ordered) async {
    if (ordered.length != _sites.length) return;
    // Reorder the current site objects (the caller's copies may be a
    // stale snapshot); identity sequence is all we take from them.
    final byIdentity = {for (final s in _sites) siteIdentityKey(s): s};
    final next = <SiteConfig>[];
    for (final s in ordered) {
      final current = byIdentity.remove(siteIdentityKey(s));
      if (current == null) return;
      next.add(current);
    }
    _beginSelection();
    _sites = List.unmodifiable(_renormalizeOrders(next));
    await _commitSiteEdit();
  }

  /// Clears delete tombstones. The sites themselves return on the
  /// next subscription refresh/re-import (callers trigger it); this
  /// only lifts the ban. Returns how many tombstones were cleared.
  Future<int> restoreDeletedSites() async {
    var cleared = 0;
    for (final o in _siteOverrides.values) {
      if (o.deleted) {
        o.deleted = false;
        cleared++;
      }
    }
    if (cleared == 0) return 0;
    _siteOverrides.removeWhere((_, o) => o.isEmpty);
    await _saveSiteOverrides();
    notifyListeners();
    return cleared;
  }

  /// Adds or replaces a single custom site manually.
  Future<void> addCustomSite(SiteConfig site) async {
    if (_sites.isNotEmpty && mapEquals(_sites.first.toJson(), site.toJson())) {
      return;
    }
    // Re-adding a previously deleted site lifts its tombstone.
    final override = _siteOverrides[siteIdentityKey(site)];
    if (override != null && override.deleted) {
      override.deleted = false;
      if (override.isEmpty) {
        _siteOverrides.remove(siteIdentityKey(site));
      }
    }
    final updated = List<SiteConfig>.from(_sites)
      ..removeWhere((s) => s.key == site.key);
    updated.insert(0, site);
    _beginSelection();
    final old = activeSourceId;
    _sites = List.unmodifiable(_renormalizeOrders(updated));
    if (DoubanDiscoveryEngine.isDoubanSiteKey(_activeSiteKey) ||
        _activeSiteKey.isEmpty) {
      _activeSiteKey = site.key;
    }
    if (old != activeSourceId) _resetHome();
    await _commitSiteEdit(cleanupBundles: true);
  }

  /// Deletes a site and tombstones it, so subscription refresh does
  /// not resurrect it. Restore via [restoreDeletedSites] + refresh.
  Future<void> removeSite(String siteKey) async {
    final target = _sites.where((s) => s.key == siteKey).firstOrNull;
    if (target == null) return;
    _beginSelection();
    _overrideFor(target).deleted = true;
    _sites = List.unmodifiable(_sites.where((s) => s.key != siteKey).toList());
    if (_activeSiteKey == siteKey) {
      _activeSiteKey = _fallbackActiveKey();
      _resetHome();
    }
    await _commitSiteEdit(cleanupBundles: true);
  }

  /// Suggests Chinese movie/TV titles for Pinyin-initial queries (e.g. `QYN`),
  /// combining loaded Douban/site catalogs, history, favorites, and live
  /// public suggest endpoints.
  Future<List<String>> suggestTitles(String query, {int limit = 8}) async {
    final candidates = <String>[for (final item in _homeData.items) item.title];
    if (storage.isInitialized) {
      for (final item in storage.getWatchHistory()) {
        candidates.add(item.title);
      }
      for (final item in storage.getFavorites()) {
        candidates.add(item.title);
      }
      candidates.addAll(storage.getSearchHistory());
      final doubanSnap = await storage.readHomeSnapshot(
        DoubanDiscoveryEngine.siteKey,
      );
      if (doubanSnap != null) {
        for (final item in doubanSnap.items) {
          candidates.add(item.title);
        }
      }
    }
    return _pinyinSuggest.suggest(query, localTitles: candidates, limit: limit);
  }

  /// Convenience alias for [aggregateSearch].
  Stream<SearchChunk> searchStream(
    String keyword, {
    int concurrency = 16,
    List<SiteConfig>? sitesOverride,
  }) => aggregateSearch(
    keyword,
    concurrency: concurrency,
    sitesOverride: sitesOverride,
  );

  Future<void> setActiveSite(String siteKey, {bool refreshHome = true}) async {
    // Config-center / info pseudo-sites can never become the active content
    // site (that path aggregate-searched the literal title `配置中心`).
    if (!DoubanDiscoveryEngine.isDoubanSiteKey(siteKey)) {
      final target = _sites.where((s) => s.key == siteKey).firstOrNull;
      if (target != null &&
          ((!target.isContentSite && !target.isInfoSite) || !target.enabled)) {
        return;
      }
    }
    if (siteKey == _activeSiteKey && !_homeData.isEmpty && !refreshHome) return;
    _beginSelection();
    _activeSiteKey = siteKey;
    _resetHome();
    final request = _homeRequest;
    final site = activeSite!;
    final persisted = _publish();
    final cached = await _cachedHome(site);
    if (request == _homeRequest && site.sourceId == activeSourceId) {
      if (cached != null) _homeData = cached;
      if (refreshHome) {
        await loadHome(forceRefresh: true);
      } else if (cached != null) {
        notifyListeners();
      }
    }
    await persisted;
  }

  void _resetHome() {
    _homeRequest++;
    _isLoadingHome = false;
    _homeData = const HomePageData();
    _homeError = '';
  }

  String? _owner(SiteConfig site) =>
      DoubanDiscoveryEngine.isDoubanSiteKey(site.key) ? null : site.sourceId;

  Future<HomePageData?> _cachedHome(SiteConfig site) =>
      storage.readHomeSnapshot(site.key, sourceId: _owner(site));

  Future<HomePageData> loadHome({bool forceRefresh = false}) async {
    final site = activeSite!;
    final request = ++_homeRequest;
    final source = site.sourceId;
    bool current() => request == _homeRequest && source == activeSourceId;
    _isLoadingHome = true;
    _homeError = '';
    notifyListeners();
    try {
      if (!forceRefresh && _homeData.isEmpty) {
        final cached = await _cachedHome(site);
        if (!current()) return _homeData;
        if (cached != null && !cached.isEmpty) {
          _homeData = _rewriteHomePosters(cached);
          notifyListeners();
        }
      }
      HomePageData fresh;
      if (DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
        fresh = await _doubanDiscovery.fetchHome();
      } else {
        try {
          fresh = await _catvodJsEngine.fetchHome(site);
        } catch (e) {
          // Bundle 豆瓣推荐 home 500s on some bundles (aaaaa/9280
          // measured): fall back to the built-in Douban wall instead
          // of a blank home. Other sites keep their real error.
          if (!site.isInfoSite) rethrow;
          fresh = await _doubanDiscovery.fetchHome();
        }
        if (fresh.isEmpty && site.isInfoSite) {
          final fallback = await _doubanDiscovery.fetchHome();
          if (!fallback.isEmpty) fresh = fallback;
        }
      }
      if (current() &&
          fresh.isEmpty &&
          isPanPrioritySite(site) &&
          !hasCloudDriveBound) {
        _homeError = '「${site.name}」是网盘站，未登录网盘时内容为空。请到设置 → 源配置中心扫码登录网盘后再试。';
      }
      if (current() && !fresh.isEmpty) {
        fresh = _rewriteHomePosters(fresh);
        _homeData = fresh;
        await storage.writeHomeSnapshot(
          site.key,
          fresh,
          sourceId: _owner(site),
        );
      }
      return _homeData;
    } catch (e) {
      if (current()) {
        // Pan sites 500/empty until the drive is logged in: say so
        // and point at the config center instead of a raw bundle log.
        _homeError = isPanPrioritySite(site) && !hasCloudDriveBound
            ? '「${site.name}」是网盘站，未登录网盘时内容为空。请到设置 → 源配置中心扫码登录网盘后再试。'
            : '加载站源「${site.name}」首页失败: ${HttpClient.redactCredentialsInText('$e')}';
      }
      return _homeData;
    } finally {
      if (current()) {
        _isLoadingHome = false;
        notifyListeners();
      }
    }
  }

  Future<List<BrowseFilterGroup>> loadCategoryFilters(
    VodCategory category, {
    SiteConfig? siteOverride,
  }) async {
    final site = siteOverride ?? activeSite;
    if (site == null) return BrowseFilterSelection.defaultGroups;
    if (!DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
      final groups = _catvodJsEngine.getCategoryFilters(
        site.key,
        category.typeId,
      );
      if (groups.isNotEmpty) return groups;
      if (category.filters.isNotEmpty) {
        return [
          for (final entry in category.filters.entries)
            BrowseFilterGroup(
              key: entry.key,
              label: entry.key,
              options: [
                for (final opt in entry.value)
                  BrowseFilterOption(
                    label: opt['n'] ?? opt['name'] ?? '',
                    value: opt['v'] ?? opt['value'] ?? '',
                  ),
              ],
            ),
        ];
      }
      return BrowseFilterSelection.defaultGroups;
    }
    return BrowseFilterSelection.defaultGroups;
  }

  Future<List<VodItem>> loadCategory(
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
    SiteConfig? siteOverride,
  }) async {
    final site = siteOverride ?? activeSite;
    if (site == null) return const [];
    if (DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
      return _doubanDiscovery.fetchCategory(
        typeId,
        page: page,
        filters: filters,
      );
    }
    return _rewriteLoopbackPosters(
      await _catvodJsEngine.fetchCategory(
        site,
        typeId,
        page: page,
        filters: filters,
      ),
    );
  }

  /// Fetches complete detail info for [item]. When [expandPanShares] is true,
  /// any unexpanded Quark / UC share link episode is automatically expanded
  /// into its full sorted episode list.
  Future<VodItem> loadDetail(
    VodItem item, {
    bool expandPanShares = true,
  }) async {
    final site = _findSiteByKey(item.siteKey);
    VodItem detailed = item;
    if (site != null) {
      final fetched = await _catvodJsEngine.fetchDetail(
        site,
        item.id,
        fallbackTitle: item.title,
      );
      if (fetched != null) {
        detailed = fetched.copyWith(
          title: fetched.title.isNotEmpty ? fetched.title : item.title,
          posterUrl: fetched.posterUrl.isNotEmpty
              ? fetched.posterUrl
              : item.posterUrl,
          remarks: fetched.remarks.isNotEmpty ? fetched.remarks : item.remarks,
        );
      }
    }

    if (!expandPanShares || detailed.playSources.isEmpty) {
      return detailed;
    }

    final expandedSources = <PlaySource>[];
    for (final source in detailed.playSources) {
      final expandedEpisodes = <PlayEpisode>[];
      for (final ep in source.episodes) {
        if (ep.isPanLink && !ep.isExpandedPanFile) {
          try {
            final children = await _panResolver.expandShareEpisodes(ep);
            expandedEpisodes.addAll(children);
          } catch (_) {
            // Keep unexpanded share link so user still sees it and gets a clear message on play.
            expandedEpisodes.add(ep);
          }
        } else {
          expandedEpisodes.add(ep);
        }
      }
      expandedSources.add(source.copyWith(episodes: expandedEpisodes));
    }

    return detailed.copyWith(playSources: expandedSources);
  }

  static const List<String> _cloudDriveDirectHostSuffixes = [
    'quark.cn',
    'uc.cn',
    'ucweb.com',
    'baidupcs.com',
    'pcs.baidu.com',
    'pan.baidu.com',
    'aliyundrive.com',
    'alipan.com',
  ];

  /// Returns `true` when [url] points directly to a known domestic cloud-drive
  /// download/CDN host (e.g. `*.pds.quark.cn`, `drive.uc.cn`, `*.pcs.baidu.com`)
  /// returned directly by a CatVod spider so it is automatically accelerated
  /// through [LocalStreamProxy] instead of single-connection `libmpv` direct.
  static bool isCloudDriveDirectStreamUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    final host = uri.host.trim().toLowerCase();
    if (host.isEmpty) return false;
    for (final suffix in _cloudDriveDirectHostSuffixes) {
      if (host == suffix || host.endsWith('.$suffix')) {
        return true;
      }
    }
    return false;
  }

  Future<PlayableStream> resolveEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) async {
    final unwrappedUrl = PlaySourceParser.unwrapPushUrl(episode.url);
    final directPan = PanResolver.parsePanUrl(
      unwrappedUrl,
      fallbackPasscode: episode.passcode,
    );
    if (directPan != null) {
      return _panResolver.resolvePlayableStream(
        episode.copyWith(
          url: directPan.canonicalUrl,
          passcode: directPan.passcode,
          panProvider: directPan.provider.id,
        ),
      );
    }

    final effectiveSiteKey = (siteKey != null && siteKey.trim().isNotEmpty)
        ? siteKey.trim()
        : episode.siteKey;
    final site = effectiveSiteKey.isNotEmpty
        ? _findSiteByKey(effectiveSiteKey)
        : null;
    if (site != null) {
      final effectiveFlag = (playFlag != null && playFlag.trim().isNotEmpty)
          ? playFlag.trim()
          : episode.playFlag;
      final playRes = await _catvodJsEngine.resolvePlay(
        site,
        flag: effectiveFlag,
        id: unwrappedUrl,
        flags: [effectiveFlag, for (final p in _parses) ...p.flags],
      );
      final resolvedPan = PanResolver.parsePanUrl(
        playRes.url,
        fallbackPasscode: episode.passcode,
      );
      if (resolvedPan != null) {
        final panStream = await _panResolver.resolvePlayableStream(
          PlayEpisode(
            name: episode.name,
            url: resolvedPan.canonicalUrl,
            passcode: resolvedPan.passcode,
            panProvider: resolvedPan.provider.id,
            siteKey: site.key,
            playFlag: effectiveFlag,
          ),
        );
        if (playRes.subtitles.isEmpty && playRes.danmakuUrl.isEmpty) {
          return panStream;
        }
        final mergedSubtitles = <SubtitleTrack>[...panStream.subtitles];
        final seenUrls = mergedSubtitles.map((s) => s.url).toSet();
        for (final sub in playRes.subtitles) {
          if (sub.url.isNotEmpty && seenUrls.add(sub.url)) {
            mergedSubtitles.add(sub);
          }
        }
        return panStream.copyWith(
          subtitles: mergedSubtitles,
          danmakuUrl: playRes.danmakuUrl,
          danmakuHeaders: playRes.danmakuHeaders,
        );
      }
      final needsParse =
          playRes.parse == 1 ||
          playRes.jx == 1 ||
          (playRes.url.isNotEmpty &&
              (!PanResolver.isDirectlyPlayableUrl(playRes.url) ||
                  PanResolver.looksLikeParsePageUrl(playRes.url))) ||
          (playRes.url.isEmpty &&
              playRes.variants.any(
                (v) =>
                    v.url.isNotEmpty &&
                    !PanResolver.isDirectlyPlayableUrl(v.url),
              ));
      if (needsParse) {
        // v1.3.8 parse=1/jx 网盘免登录线路: token/webpage -> direct via
        // webpage sniff, config parses APIs, bundle-local proxy.
        String? bundleBase;
        final bundleSite = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
        if (bundleSite != null) {
          try {
            final port = await _catvodJsEngine.catPawHost.ensureBundlePort(
              bundleSite.bundleUrl,
            );
            bundleBase = 'http://127.0.0.1:$port';
          } catch (_) {}
        }
        // Try main url then every variant token; some免登录 routes
        // put the token only in variants or leave url empty.
        ParsedStream? parsed;
        final parseCandidates = <String>{
          if (playRes.url.isNotEmpty) playRes.url,
          for (final v in playRes.variants)
            if (v.url.isNotEmpty &&
                (!PanResolver.isDirectlyPlayableUrl(v.url) ||
                    PanResolver.looksLikeParsePageUrl(v.url)))
              v.url,
        };
        for (final candidate in parseCandidates) {
          parsed = await ParseResolver(_http).resolve(
            rawUrl: candidate,
            flag: effectiveFlag,
            siteKey: site.key,
            siteName: site.name,
            headers: playRes.headers,
            parses: _parses,
            bundleBase: bundleBase,
          );
          if (parsed != null) break;
        }
        if (parsed != null) {
          return PlayableStream(
            url: parsed.url,
            headers: parsed.headers,
            title: episode.name,
            subtitles: playRes.subtitles,
            useLocalProxy: isCloudDriveDirectStreamUrl(parsed.url),
            danmakuUrl: playRes.danmakuUrl,
            danmakuHeaders: playRes.danmakuHeaders,
          );
        }
        // Parse failed but a directly playable variant exists: use it
        // instead of erroring (player auto-switches route otherwise).
        if (!playRes.variants.any(
          (v) =>
              PanResolver.isDirectlyPlayableUrl(v.url) &&
              !PanResolver.looksLikeParsePageUrl(v.url),
        )) {
          throw StateError('该线路解析失败（parse=${playRes.parse}），请切换线路');
        }
      }
      if (playRes.url.isNotEmpty) {
        final directCloudStream = isCloudDriveDirectStreamUrl(playRes.url);
        final enrichedVariants = playRes.variants
            .where((v) => PanResolver.isDirectlyPlayableUrl(v.url))
            .map(
              (v) => (v.useLocalProxy || isCloudDriveDirectStreamUrl(v.url))
                  ? (v.useLocalProxy ? v : v.copyWith(useLocalProxy: true))
                  : v,
            )
            .toList();
        return PlayableStream(
          url:
              PanResolver.isDirectlyPlayableUrl(playRes.url) &&
                  !PanResolver.looksLikeParsePageUrl(playRes.url)
              ? PanResolver.normalizePlayableUrl(playRes.url)
              : PanResolver.normalizePlayableUrl(
                  playRes.variants
                      .firstWhere(
                        (v) =>
                            PanResolver.isDirectlyPlayableUrl(v.url) &&
                            !PanResolver.looksLikeParsePageUrl(v.url),
                      )
                      .url,
                ),
          headers: playRes.headers,
          title: episode.name,
          variants: enrichedVariants,
          subtitles: playRes.subtitles,
          useLocalProxy: directCloudStream,
          danmakuUrl: playRes.danmakuUrl,
          danmakuHeaders: playRes.danmakuHeaders,
        );
      }
    }

    return _panResolver.resolvePlayableStream(episode);
  }

  /// Re-resolves a playable episode after an expiring direct link or share
  /// token. The normal resolver signature stays unchanged for source mocks.
  Future<PlayableStream> refreshEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) async {
    final unwrappedUrl = PlaySourceParser.unwrapPushUrl(episode.url);
    final directPan = PanResolver.parsePanUrl(
      unwrappedUrl,
      fallbackPasscode: episode.passcode,
    );
    if (directPan != null) {
      return _panResolver.resolvePlayableStream(
        episode.copyWith(
          url: directPan.canonicalUrl,
          passcode: directPan.passcode,
          panProvider: directPan.provider.id,
        ),
        forceRefresh: true,
      );
    }
    return resolveEpisodeStream(
      episode.copyWith(
        panStoken: '',
        panFileToken: episode.panProvider == 'baidu'
            ? ''
            : episode.panFileToken,
      ),
      siteKey: siteKey,
      playFlag: playFlag,
    );
  }

  /// Concurrent multi-site real-time aggregate search.
  /// Pan / Wogg cloud-drive sites are ALWAYS scheduled first and marked with
  /// `isPanSite: true` so the UI keeps them pinned at the top of search results.
  Stream<SearchChunk> aggregateSearch(
    String keyword, {
    int concurrency = 16,
    List<SiteConfig>? sitesOverride,
  }) {
    return SearchPosterIndex().search(
      this,
      keyword,
      concurrency: concurrency,
      sitesOverride: sitesOverride,
    );
  }

  Stream<SearchChunk> _search(
    String keyword,
    SearchPosterIndex posters,
    int concurrency,
    List<SiteConfig>? sitesOverride,
  ) {
    final kw = keyword.trim();
    if (kw.isEmpty || concurrency < 1) {
      return const Stream<SearchChunk>.empty();
    }

    final preferPanFirst = hasCloudDriveBound;
    final candidates = _sortSitesForSearch(
      (sitesOverride ?? _sites)
          .where(
            (s) =>
                s.enabled &&
                s.searchable &&
                s.isContentSite &&
                !DoubanDiscoveryEngine.isDoubanSiteKey(s.key),
          )
          .toList(),
      panFirst: preferPanFirst,
    );

    if (candidates.isEmpty) {
      return const Stream<SearchChunk>.empty();
    }

    final wogg = Queue<SiteConfig>();
    final pan = Queue<SiteConfig>();
    final normal = Queue<SiteConfig>();
    for (final site in candidates) {
      if (isWoggPrioritySite(siteName: site.name, siteKey: site.key)) {
        wogg.add(site);
      } else {
        (isPanPrioritySite(site) ? pan : normal).add(site);
      }
    }
    // With two slots, keep one open for an instant-play site even when
    // cloud sources are pinned first in the results.
    final groups = preferPanFirst && concurrency != 2
        ? [wogg, pan, normal]
        : [wogg, normal, pan];
    var turn = 0;
    SiteConfig? nextSite() {
      for (var i = 0; i < groups.length; i++) {
        final group = groups[turn++ % groups.length];
        if (group.isNotEmpty) return group.removeFirst();
      }
      return null;
    }

    final controller = StreamController<SearchChunk>();
    final active = <SearchRequest>{};
    void stop() {
      _searches.remove(stop);
      for (final request in active) {
        request.cancel();
      }
      controller.close();
    }

    Future<void> worker() async {
      while (!controller.isClosed) {
        final site = nextSite();
        if (site == null) return;
        final request = SearchRequest();
        active.add(request);
        final isPan =
            isPanPrioritySite(site) ||
            isWoggPrioritySite(siteName: site.name, siteKey: site.key);
        try {
          // v1.2.8: many sites never returned results — single
          // 12s shot, no retry, slow Node sites always timed out.
          // Retry once with a longer budget before giving up.
          List<VodItem> raw;
          try {
            raw = await request
                .run(() => _catvodJsEngine.search(site, kw), shared: true)
                .timeout(const Duration(seconds: 12));
          } catch (_) {
            if (controller.isClosed) return;
            raw = await request
                .run(() => _catvodJsEngine.search(site, kw), shared: true)
                .timeout(const Duration(seconds: 20));
          }
          if (controller.isClosed) return;
          controller.add(
            SearchChunk(
              siteKey: site.key,
              siteName: site.name,
              isPanSite: isPan,
              siteOrder: site.order,
              items: posters.add(raw),
            ),
          );
        } catch (e) {
          if (controller.isClosed) return;
          controller.add(
            SearchChunk(
              siteKey: site.key,
              siteName: site.name,
              isPanSite: isPan,
              siteOrder: site.order,
              error: e.toString(),
            ),
          );
        } finally {
          active.remove(request);
        }
      }
    }

    final revision = _catalogRevision;
    controller.onListen = () async {
      if (_disposed || revision != _catalogRevision) return stop();
      _searches.add(stop);
      await Future.wait(
        List.generate(concurrency.clamp(1, candidates.length), (_) => worker()),
      );
      if (controller.isClosed) return;
      _searches.remove(stop);
      controller.add(
        const SearchChunk(
          siteKey: '',
          siteName: '',
          isPanSite: false,
          completed: true,
        ),
      );
      await controller.close();
    };
    controller.onCancel = () {
      if (!controller.isClosed) stop();
    };
    return controller.stream;
  }

  /// Canonical normalized title key used to match sibling entries of the same
  /// movie/series across sites (e.g. `小城良方（臻彩）` and `小城良方` both map
  /// to `小城良方`).
  static String posterLookupKey(String rawTitle) {
    final cleaned = TitleCleaner.cleanTitle(rawTitle);
    return TitleCleaner.normalizeKey(cleaned.isNotEmpty ? cleaned : rawTitle);
  }

  static int _posterQualityScore(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('doubanio.com') || lower.contains('tmdb.org')) {
      return 3;
    }
    if (lower.contains('gimg0.baidu.com') ||
        lower.contains('gimg1.baidu.com') ||
        lower.contains('gimg2.baidu.com')) {
      return 1;
    }
    return 2;
  }

  static bool _isUsablePosterUrl(String url, Set<String> blockedUrls) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return false;
    if (blockedUrls.contains(trimmed)) return false;
    return !PosterUrlSanitizer.isPlaceholderUrl(trimmed);
  }

  /// Cross-chunk sibling poster backfill for aggregated search results:
  /// whenever any card has an empty, placeholder, or runtime-broken poster URL,
  /// it inherits the best valid poster from any same-title entry across all
  /// accumulated [chunks] (or [externalPosters] from Douban fallback).
  static List<SearchChunk> backfillMissingPosters(
    List<SearchChunk> chunks, {
    Set<String> blockedUrls = const {},
    Map<String, String> externalPosters = const {},
  }) {
    if (chunks.isEmpty) return chunks;

    final bestByKey = <String, String>{};
    void registerCandidate(String key, String rawUrl) {
      if (key.isEmpty) return;
      final url = PosterUrlSanitizer.sanitize(rawUrl);
      if (url.isEmpty || blockedUrls.contains(url)) return;
      final existing = bestByKey[key];
      if (existing == null ||
          _posterQualityScore(url) > _posterQualityScore(existing)) {
        bestByKey[key] = url;
      }
    }

    for (final entry in externalPosters.entries) {
      registerCandidate(entry.key, entry.value);
    }
    for (final chunk in chunks) {
      for (final item in chunk.items) {
        if (_isUsablePosterUrl(item.posterUrl, blockedUrls)) {
          registerCandidate(posterLookupKey(item.title), item.posterUrl);
        }
      }
    }

    var anyChanged = false;
    final updatedChunks = <SearchChunk>[];
    for (final chunk in chunks) {
      var chunkChanged = false;
      final updatedItems = <VodItem>[];
      for (final item in chunk.items) {
        final usable = _isUsablePosterUrl(item.posterUrl, blockedUrls);
        if (usable) {
          updatedItems.add(item);
          continue;
        }
        final key = posterLookupKey(item.title);
        final borrowed = bestByKey[key] ?? '';
        if (borrowed != item.posterUrl) {
          chunkChanged = true;
          updatedItems.add(item.copyWith(posterUrl: borrowed));
        } else {
          updatedItems.add(item);
        }
      }
      if (chunkChanged) {
        anyChanged = true;
        updatedChunks.add(
          SearchChunk(
            siteKey: chunk.siteKey,
            siteName: chunk.siteName,
            isPanSite: chunk.isPanSite,
            items: updatedItems,
            completed: chunk.completed,
            error: chunk.error,
          ),
        );
      } else {
        updatedChunks.add(chunk);
      }
    }
    return anyChanged ? updatedChunks : chunks;
  }

  /// Deterministically sorts accumulated search chunks:
  /// - `wogg` / `玩偶` priority pan sites ALWAYS pin #1 regardless of Cookie.
  /// - When [panFirst] is true (cloud drive bound): remaining pan sites next.
  /// - When [panFirst] is false (no cloud drive bound): instant-play CMS next.
  static List<SearchChunk> sortSearchChunks(
    List<SearchChunk> chunks, {
    bool panFirst = true,
  }) {
    final indexed = chunks.asMap().entries.toList()
      ..sort((a, b) {
        final woggA = isWoggPrioritySite(
          siteName: a.value.siteName,
          siteKey: a.value.siteKey,
        );
        final woggB = isWoggPrioritySite(
          siteName: b.value.siteName,
          siteKey: b.value.siteKey,
        );
        if (woggA != woggB) return woggA ? -1 : 1;
        if (a.value.isPanSite != b.value.isPanSite) {
          if (panFirst) return a.value.isPanSite ? -1 : 1;
          return a.value.isPanSite ? 1 : -1;
        }
        final byOrder = a.value.siteOrder.compareTo(b.value.siteOrder);
        return byOrder != 0 ? byOrder : a.key.compareTo(b.key);
      });
    return [for (final e in indexed) e.value];
  }

  static bool isWoggPrioritySite({
    required String siteName,
    required String siteKey,
  }) {
    final lowerName = siteName.toLowerCase();
    final lowerKey = siteKey.toLowerCase();
    return lowerName.contains('玩偶') ||
        lowerKey.contains('wogg') ||
        lowerKey.contains('wanou');
  }

  static bool isPanPrioritySite(SiteConfig site) {
    return TitleCleaner.isPanPreferredSite(site.name, site.key);
  }

  // --- Multi-subscription: several imported subscriptions coexist,
  // each with a site snapshot; switching restores the snapshot
  // instantly (no re-download), importing a new URL adds a record
  // instead of replacing the previous subscription. ---
  static const String _kSavedSubscriptions = 'subscriptions.saved_json';

  List<Map<String, dynamic>> _savedSubscriptionRecords() {
    final raw = storage.stringSetting(_kSavedSubscriptions);
    if (raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return [
        for (final e in decoded)
          if (e is Map) Map<String, dynamic>.from(e),
      ];
    } catch (_) {
      return [];
    }
  }

  /// Saved subscriptions for the settings list (url masked by UI).
  List<({String url, String name, int siteCount, bool isCurrent})>
  get savedSubscriptions => [
    for (final r in _savedSubscriptionRecords())
      (
        url: '${r['url'] ?? ''}',
        name: '${r['name'] ?? ''}',
        siteCount: (r['sites'] as List?)?.length ?? 0,
        isCurrent:
            '${r['url'] ?? ''}' ==
            ((Uri.tryParse(_subscriptionUrl)?.userInfo.isNotEmpty ?? false)
                ? Uri.parse(_subscriptionUrl).replace(userInfo: '').toString()
                : _subscriptionUrl),
      ),
  ];

  Future<void> _recordSavedSubscription() async {
    final rawUrl = _subscriptionUrl;
    if (rawUrl.isEmpty || _sites.isEmpty) return;
    // Never persist URL credentials: strip userInfo before saving.
    final parsed = Uri.tryParse(rawUrl);
    final url = (parsed != null && parsed.userInfo.isNotEmpty)
        ? parsed.replace(userInfo: '').toString()
        : rawUrl;
    final records = _savedSubscriptionRecords()
      ..removeWhere((r) => '${r['url'] ?? ''}' == url);
    final host = Uri.tryParse(url)?.host ?? '';
    var displayName = host.isNotEmpty ? host : '订阅';
    if (url.startsWith('file://')) {
      // .../local_packages/dist__2_9df15bce/index.js -> dist__2
      final segs = Uri.parse(url).pathSegments
          .where((e) => e.isNotEmpty)
          .toList();
      if (segs.length >= 2) {
        displayName = segs[segs.length - 2].replaceFirst(
          RegExp(r'_[0-9a-f]{8}$'),
          '',
        );
      } else {
        displayName = '本地包';
      }
    }
    records.insert(0, {
      'url': url,
      'name': displayName,
      'sites': [for (final s in _sites) s.toJson()],
      'multiRepo': _multiRepoConfig?.toJson(),
    });
    await storage.setStringSetting(
      _kSavedSubscriptions,
      jsonEncode(records.take(12).toList()),
    );
  }

  Future<bool> switchSavedSubscription(String url) async {
    final record = _savedSubscriptionRecords()
        .where((r) => '${r['url'] ?? ''}' == url)
        .firstOrNull;
    if (record == null) return false;
    final sites = [
      for (final e in (record['sites'] as List? ?? const []))
        if (e is Map) SiteConfig.fromJson(Map<String, dynamic>.from(e)),
    ];
    if (sites.isEmpty) {
      final res = await importSubscription(url);
      return res.usable;
    }
    await applySubscriptionResult(
      SubscriptionImportResult(
        sites: sites,
        multiRepo: record['multiRepo'] is Map
            ? MultiRepoConfig.fromJson(
                Map<String, dynamic>.from(record['multiRepo'] as Map),
              )
            : null,
      ),
      subscriptionUrl: url,
      activateFirstSite: true,
      updateMultiRepo: true,
    );
    // v1.3.9: force-load the new source's home so the homepage is
    // populated immediately after switching.
    // v1.4.9 root-cause fix for 切换卡住读秒不成功: the switch used
    // to serially await checkCatSourceUpdate() (which can re-download
    // and restart the whole bundle) and then loadHome() (bundle boot
    // + spider init + home fetch) inside the non-cancellable loading
    // dialog. A slow/dead bundle made the seconds counter run
    // forever and the switch never reported success, even though
    // the subscription had already been applied above. Now:
    // * the author-update check runs in the background (it refreshes
    //   sites/home itself when it finds a newer bundle);
    // * home loading is bounded — on timeout the switch still
    //   succeeds and the home page's own self-heal reload finishes
    //   the job instead of trapping the user in the dialog.
    unawaited(checkCatSourceUpdate());
    try {
      await loadHome(forceRefresh: true).timeout(const Duration(seconds: 25));
    } catch (_) {
      // Timed out / home failed: subscription switch itself worked.
    }
    notifyListeners();
    return true;
  }

  Future<void> deleteSavedSubscription(String url) async {
    final record = _savedSubscriptionRecords()
        .where((r) => '${r['url'] ?? ''}' == url)
        .firstOrNull;
    final records = _savedSubscriptionRecords()
      ..removeWhere((r) => '${r['url'] ?? ''}' == url);
    await storage.setStringSetting(_kSavedSubscriptions, jsonEncode(records));
    // Stop its bundle so a deleted local package does not keep
    // serving sites from the cache copy after its files are gone.
    final sites = [
      for (final e in (record?['sites'] as List? ?? const []))
        if (e is Map) SiteConfig.fromJson(Map<String, dynamic>.from(e)),
    ];
    for (final bundleUrl in _extractCatPawBundleUrls(sites)) {
      await _catvodJsEngine.catPawHost.stopBundle(bundleUrl);
    }
    if (url == _subscriptionUrl) {
      await clearSubscription();
    }
    notifyListeners();
  }

  Future<void> clearSubscription() async {
    _beginSelection();
    _siteOverrides.clear();
    await storage.saveSiteOverridesJson('');
    if (_sites.isNotEmpty) _catalogChanged();
    _sites = const [];
    _multiRepoConfig = null;
    _inspections.clear();
    _subscriptionUrl = '';
    _activeSiteKey = DoubanDiscoveryEngine.siteKey;
    _resetHome();
    await _publish(cleanup: _catvodJsEngine.clearCache());
  }

  static Set<String> _extractCatPawBundleUrls(Iterable<SiteConfig> sites) {
    final out = <String>{};
    for (final s in sites) {
      final parsed = CatPawBundleHost.parseBundleSiteUrl(s.apiUrl);
      if (parsed != null) {
        out.add(parsed.bundleUrl);
      }
    }
    return out;
  }

  _CatalogSnapshot get _snapshot => (
    url: _subscriptionUrl,
    manifest: _multiRepoConfig,
    sites: _sites,
    activeKey: _activeSiteKey,
  );
  _CatalogSnapshot? _written, _pending;
  Future<void>? _writing;

  Future<void> _drainWrites() async {
    try {
      while (_pending != null) {
        final next = _pending!;
        _pending = null;
        final last = _written;
        // Plaintext persistence never carries URL credentials: the
        // vault remembers real URLs in secure storage and hands back
        // stripped forms. In-memory state keeps the real URLs for
        // this session; loader/host restore them after a restart.
        final vault = _credentialVault;
        final persistedUrl = vault == null
            ? next.url
            : await vault.remember(next.url);
        final persistedManifest = vault == null
            ? next.manifest
            : await vault.scrubManifest(next.manifest);
        final persistedSites = vault == null
            ? next.sites
            : await vault.scrubSites(next.sites.toList());
        await Future.wait([
          if (last?.url != next.url) storage.setSubscriptionUrl(persistedUrl),
          if (last?.manifest != next.manifest)
            storage.saveMultiRepoConfig(persistedManifest),
          if (last?.sites != next.sites) storage.saveSites(persistedSites),
          if (last?.activeKey != next.activeKey)
            storage.setActiveSiteKey(next.activeKey),
        ]);
        _written = next;
      }
    } finally {
      _writing = null;
    }
  }

  Future<void> _publish({
    Future<void>? cleanup,
    bool scheduleHome = false,
  }) async {
    _pending = _snapshot;
    final persisted = _writing ??= _drainWrites();
    if (scheduleHome) {
      // loadHome publishes the new catalog and loading state together.
      unawaited(loadHome(forceRefresh: true));
    } else {
      notifyListeners();
    }
    if (cleanup == null) return persisted;
    await Future.wait([persisted, cleanup]);
  }

  Future<SubscriptionImportResult> _applyImportResult(
    SubscriptionImportResult result, {
    String? subscriptionUrl,
    bool activateFirstSite = false,
    bool updateMultiRepo = false,
    bool scheduleHome = false,
  }) async {
    final oldSource = activeSourceId;
    final selection = result.multiRepo;
    if (result.parses.isNotEmpty) {
      _parses = List.unmodifiable(result.parses);
      unawaited(
        storage.setStringSetting(
          _kParses,
          jsonEncode([for (final e in _parses) e.toJson()]),
        ),
      );
    }
    // Cat-config `lives` replace previous subscription live sources;
    // manual imports survive.
    final nextLive = [
      for (final s in _storedLiveSources)
        if (s.origin == LiveSourceOrigin.manual) s,
      ...result.liveSources,
    ];
    if (nextLive.length != _storedLiveSources.length ||
        nextLive.asMap().entries.any(
          (e) => e.value.url != _storedLiveSources[e.key].url,
        )) {
      _storedLiveSources = List.unmodifiable(nextLive);
      unawaited(storage.saveLiveSources(nextLive));
    }
    if (subscriptionUrl != null) {
      _subscriptionUrl = HttpClient.normalizeUrl(subscriptionUrl);
    }
    if (updateMultiRepo) {
      _inspections.clear();
      _multiRepoConfig = _freezeManifest(selection);
    }
    Future<void>? cleanup;
    var next = _sortSitesByOrder([
      for (final site in result.sites)
        if (!DoubanDiscoveryEngine.isDoubanSiteKey(site.key))
          if (!updateMultiRepo)
            site
          else
            site.copyWith(
              warehouseUrl: selection == null
                  ? ''
                  : selection.hasStoreHouses
                  ? selection.activeStoreHouseUrl
                  : selection.rootUrl,
              routeUrl: selection?.activeRouteUrl ?? _subscriptionUrl,
            ),
    ]);
    // Android single-bundle constraint: one :node process can serve
    // one CatPawNode bundle; keeping several bundles' sites would
    // make aggregate search kill/restart Node per site. Keep the
    // first bundle's sites plus non-bundle JS sites, and say so.
    String? singleBundleWarning;
    if (singleBundleOnly && next.isNotEmpty) {
      String? firstBundleUrl;
      for (final site in next) {
        final parsed = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
        if (parsed != null) {
          firstBundleUrl = parsed.bundleUrl;
          break;
        }
      }
      if (firstBundleUrl != null) {
        final filtered = [
          for (final site in next)
            if (CatPawBundleHost.parseBundleSiteUrl(site.apiUrl) == null ||
                CatPawBundleHost.parseBundleSiteUrl(site.apiUrl)!.bundleUrl ==
                    firstBundleUrl)
              site,
        ];
        if (filtered.length != next.length) {
          singleBundleWarning =
              '安卓端同一时间只能运行一个猫源整包，已保留第一个整包的 '
              '${filtered.length} 个站源，其余整包站源未启用（桌面端不受此限制）';
          next = filtered;
        }
      }
    }
    // User edits （启停/改名/排序/删除） survive refresh/re-import: the
    // subscription list is replaced wholesale, so overrides keyed by
    // site identity are re-applied on top of the fresh list.
    next = _applySiteOverrides(next);
    if (next.isNotEmpty) {
      if (next.length != _sites.length ||
          next.asMap().entries.any(
            (e) => !mapEquals(e.value.toJson(), _sites[e.key].toJson()),
          )) {
        _sites = List.unmodifiable(next);
        _catalogChanged();
      }
      final keep = _extractCatPawBundleUrls(_sites);
      cleanup = _catvodJsEngine.clearCache(keepBundleUrls: keep);
      if (activateFirstSite) {
        _activeSiteKey = _defaultHomeKey();
      } else if (!_sites.any((s) => s.key == _activeSiteKey)) {
        _activeSiteKey = DoubanDiscoveryEngine.siteKey;
      }
      if (oldSource != activeSourceId) _resetHome();
    }
    await _publish(
      cleanup: cleanup,
      scheduleHome: scheduleHome && next.isNotEmpty,
    );
    if (next.isNotEmpty && _subscriptionUrl.isNotEmpty) {
      await _recordSavedSubscription();
    }
    if (next.isNotEmpty && result.bundleMd5.isNotEmpty) {
      await _recordBundleMd5(result.bundleMd5);
    }
    if (next.isNotEmpty) {
      CrashBlackBox.instance.recordBreadcrumb('REPO', 'sites=${_sites.length}');
    }
    if (next.length == result.sites.length && singleBundleWarning == null) {
      return result;
    }
    return result.withSelection(
      selection,
      effectiveSites: next,
      messages: [?singleBundleWarning, ...result.warnings],
    );
  }

  SiteConfig? _findSiteByKey(String key) {
    for (final s in _sites) {
      if (s.key == key) return s;
    }
    return null;
  }

  static List<SiteConfig> _sortSitesByOrder(List<SiteConfig> list) {
    final indexed = list.asMap().entries.toList()
      ..sort((a, b) {
        final byOrder = a.value.order.compareTo(b.value.order);
        return byOrder != 0 ? byOrder : a.key.compareTo(b.key);
      });
    return [for (final e in indexed) e.value];
  }

  static List<SiteConfig> _sortSitesForSearch(
    List<SiteConfig> list, {
    required bool panFirst,
  }) {
    // Priority groups first (wogg pinned, pan per cloud binding), then
    // the user's drag order inside each group; stable for equal orders.
    final indexed = list.asMap().entries.toList()
      ..sort((a, b) {
        final woggA = isWoggPrioritySite(
          siteName: a.value.name,
          siteKey: a.value.key,
        );
        final woggB = isWoggPrioritySite(
          siteName: b.value.name,
          siteKey: b.value.key,
        );
        if (woggA != woggB) return woggA ? -1 : 1;
        final panA = isPanPrioritySite(a.value);
        final panB = isPanPrioritySite(b.value);
        if (panA != panB) {
          if (panFirst) return panA ? -1 : 1;
          return panA ? 1 : -1;
        }
        final byOrder = a.value.order.compareTo(b.value.order);
        return byOrder != 0 ? byOrder : a.key.compareTo(b.key);
      });
    return [for (final e in indexed) e.value];
  }
}

/// Positions are stable within a site even when another group takes priority.
typedef _PosterSlot = ({List<VodItem> items, int index, String key});

class SearchPosterIndex {
  final _keys = <String, String>{};
  final _best = <String, String>{};
  final _choices = <String, Set<String>>{};
  final _pending = <String, List<_PosterSlot>>{};
  final _byUrl = <String, List<_PosterSlot>>{};
  final _blocked = <String>{};

  Stream<SearchChunk> search(
    SourceManager manager,
    String keyword, {
    int concurrency = 16,
    List<SiteConfig>? sitesOverride,
  }) => manager._search(keyword, this, concurrency, sitesOverride);

  bool needsPoster(String key) => _pending.containsKey(key);

  Iterable<MapEntry<String, VodItem>> get missing sync* {
    for (final entry in _pending.entries) {
      final slot = entry.value.first;
      yield MapEntry(entry.key, slot.items[slot.index]);
    }
  }

  List<VodItem> add(List<VodItem> raw) {
    final items = raw.toList(growable: false);
    final touched = <String>{};
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final key = _keys.putIfAbsent(
        item.title,
        () => SourceManager.posterLookupKey(item.title),
      );
      final url = PosterUrlSanitizer.sanitize(item.posterUrl);
      final slot = (items: items, index: i, key: key);
      if (url.isNotEmpty && !_blocked.contains(url)) {
        _register(key, url);
        _assign(slot, url);
      } else {
        _assign(slot, '');
      }
      touched.add(key);
    }
    for (final key in touched) {
      _fill(key);
    }
    return items;
  }

  void _assign(_PosterSlot slot, String url) {
    final item = slot.items[slot.index];
    if (url != item.posterUrl) {
      slot.items[slot.index] = item.copyWith(posterUrl: url);
    }
    if (url.isNotEmpty) {
      (_byUrl[url] ??= []).add(slot);
    } else if (slot.key.isNotEmpty) {
      (_pending[slot.key] ??= []).add(slot);
    }
  }

  void _register(String key, String url) {
    if (key.isEmpty) return;
    (_choices[key] ??= {}).add(url);
    _consider(key, url);
  }

  void _consider(String key, String url) {
    final best = _best[key];
    if (best == null ||
        SourceManager._posterQualityScore(url) >
            SourceManager._posterQualityScore(best)) {
      _best[key] = url;
    }
  }

  bool _fill(String key) {
    final url = _best[key];
    if (url == null) return false;
    final waiting = _pending.remove(key);
    if (waiting == null) return false;
    for (final slot in waiting) {
      _assign(slot, url);
    }
    return true;
  }

  bool supply(String key, String raw) {
    final url = PosterUrlSanitizer.sanitize(raw);
    if (url.isEmpty || _blocked.contains(url)) return false;
    _register(key, url);
    return _fill(key);
  }

  bool reject(String url) {
    final affected = _byUrl.remove(url);
    if (affected == null) return false;
    _blocked.add(url);
    final keys = <String>{};
    for (final slot in affected) {
      keys.add(slot.key);
      _assign(slot, '');
    }
    for (final key in keys) {
      final choices = _choices[key];
      choices?.remove(url);
      if (_best[key] == url) {
        _best.remove(key);
        for (final other in choices!) {
          _consider(key, other);
        }
      }
      _fill(key);
    }
    return true;
  }
}

/// One persisted user edit for a site (see SourceManager site
/// management). All fields optional; an all-null override is pruned.
class _SiteOverride {
  _SiteOverride({
    this.enabled,
    this.name,
    this.originalName,
    this.order,
    this.deleted = false,
  });

  bool? enabled;
  String? name;
  String? originalName;
  int? order;
  bool deleted;

  bool get isEmpty =>
      enabled == null && name == null && order == null && !deleted;

  Map<String, dynamic> toJson() => {
    if (enabled != null) 'e': enabled,
    if (name != null) 'n': name,
    if (originalName != null) 'orig': originalName,
    if (order != null) 'o': order,
    if (deleted) 'd': true,
  };

  factory _SiteOverride.fromJson(Map<String, dynamic> json) => _SiteOverride(
    enabled: json['e'] is bool ? json['e'] as bool : null,
    name: (json['n'] as String?)?.trim().isNotEmpty == true
        ? json['n'] as String
        : null,
    originalName: json['orig'] as String?,
    order: json['o'] is num ? (json['o'] as num).toInt() : null,
    deleted: json['d'] == true,
  );
}
