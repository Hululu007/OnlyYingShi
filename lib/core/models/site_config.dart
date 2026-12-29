import 'dart:convert';

import '../live/live_models.dart';
import '../sources/parse_resolver.dart';

/// Only影视 only supports CatVod （猫源） sites: single-site JS spiders and
/// Node aggregate bundles. The upstream multi-source `SiteType` enum
/// (single remaining value) was removed in v1.2.1; old persisted JSON
/// `type` fields are simply ignored on read.
class SiteConfig {
  const SiteConfig({
    required this.key,
    required this.name,
    required this.apiUrl,
    this.searchable = true,
    this.quickSearch = true,
    this.ext = '',
    this.warehouseUrl = '',
    this.routeUrl = '',
    this.order = 0,
    this.enabled = true,
    this.danmuSearchUrl = '',
    this.indexs = false,
    this.nameOverridden = false,
    this.siteType = '',
  });

  final String key;
  final String name;
  final String apiUrl;
  final bool searchable;
  final bool quickSearch;
  final String ext;
  final String warehouseUrl;
  final String routeUrl;
  String get sourceId =>
      jsonEncode([warehouseUrl, routeUrl, key, 'catvodJs', apiUrl, ext]);
  final int order;
  final bool enabled;
  final String danmuSearchUrl;

  /// Raw `indexs` marker from the subscription/bundle config. Index/info
  /// entries (配置中心 / 资讯站) carry it and are not content sites.
  final bool indexs;

  /// True when [name] is a user rename (站源管理改名), not the name the
  /// subscription shipped. Subscription refresh keeps the user name
  /// instead of overwriting it with the upstream one.
  final bool nameOverridden;

  /// Raw CatPaw `type` marker when it is a string (`push` / `webpage` /
  /// `live` ...). Numeric TVBox types are not stored. Classification
  /// keys off this type field first, never the display name alone
  /// (v1.3.6: push/webpage sites home-404 as VOD content).
  final String siteType;

  String get _typeNorm => siteType.trim().toLowerCase();

  /// Push pseudo-site: user pushes a link to play, not browsable VOD.
  bool get isPushSite =>
      _typeNorm == 'push' ||
      key.trim().toLowerCase() == 'push' ||
      apiUrl.contains('#catpaw_api=/spider/push');

  /// Webpage pseudo-site: opens the bundle web page, not VOD content.
  bool get isWebPageSite =>
      _typeNorm == 'webpage' ||
      _typeNorm == 'web' ||
      key.trim().toLowerCase() == 'webpage' ||
      apiUrl.contains('#catpaw_api=/spider/webpage');

  /// Live spider hosted inside a bundle (综合直播/虎牙直播 style):
  /// channels come from spider home/category/detail/play, NOT from
  /// fetching [apiUrl] as an m3u playlist (that was the v1.3.5 bug:
  /// four tested bundles have no `lives` array at all).
  bool get isLiveSpiderSite =>
      isLiveSite && apiUrl.contains('#catpaw_api=');

  static final RegExp _configCenterPattern = RegExp(
    r'配置中心|源配置|config[_\- ]?center',
    caseSensitive: false,
  );
  static final RegExp _infoSitePattern = RegExp(r'资讯|公告|更新日志|使用说明|帮助中心|免责声明');

  /// The bundle's config-center pseudo-site: tapping it must open the
  /// config-center web page (pan QR login), never browse/search it as
  /// content (it used to aggregate-search the literal title `配置中心`).
  bool get isConfigCenterSite =>
      _configCenterPattern.hasMatch(name) || _configCenterPattern.hasMatch(key);

  /// Info/index pseudo-site (`indexs` marker, or an info-style name).
  bool get isInfoSite =>
      indexs ||
      _infoSitePattern.hasMatch(name) ||
      _infoSitePattern.hasMatch(key);

  /// Live-TV pseudo-site: a playlist URL (`.m3u`/`.txt`) or a 直播-named
  /// non-JS entry from a cat config. Surfaced on the Live tab, never
  /// browsed/searched as VOD content.
  bool get isLiveSite {
    if (_typeNorm == 'live') return true;
    final path = apiUrl.split(RegExp('[?#]')).first.toLowerCase();
    if (path.endsWith('.m3u') || path.endsWith('.txt')) return true;
    // Bundle live spiders: apiUrl is index.js#catpaw_api=/spider/...
    // so the old !.js guard rejected every one of them (four tested
    // bundles have no `lives` array; live never auto-recognized).
    if (apiUrl.contains('#catpaw_api=')) return name.contains('直播');
    return name.contains('直播') && !path.endsWith('.js');
  }

  /// Real content site that can be browsed and aggregate-searched.
  bool get isContentSite =>
      !isConfigCenterSite &&
      !isInfoSite &&
      !isLiveSite &&
      !isPushSite &&
      !isWebPageSite;

  SiteConfig copyWith({
    String? key,
    String? name,
    String? apiUrl,
    bool? searchable,
    bool? quickSearch,
    String? ext,
    String? warehouseUrl,
    String? routeUrl,
    int? order,
    bool? enabled,
    String? danmuSearchUrl,
    bool? indexs,
    bool? nameOverridden,
    String? siteType,
  }) {
    return SiteConfig(
      key: key ?? this.key,
      name: name ?? this.name,
      apiUrl: apiUrl ?? this.apiUrl,
      searchable: searchable ?? this.searchable,
      quickSearch: quickSearch ?? this.quickSearch,
      ext: ext ?? this.ext,
      warehouseUrl: warehouseUrl ?? this.warehouseUrl,
      routeUrl: routeUrl ?? this.routeUrl,
      order: order ?? this.order,
      enabled: enabled ?? this.enabled,
      danmuSearchUrl: danmuSearchUrl ?? this.danmuSearchUrl,
      indexs: indexs ?? this.indexs,
      nameOverridden: nameOverridden ?? this.nameOverridden,
      siteType: siteType ?? this.siteType,
    );
  }

  Map<String, dynamic> toJson() => {
    'key': key,
    'name': name,
    'apiUrl': apiUrl,
    'searchable': searchable,
    'quickSearch': quickSearch,
    'ext': ext,
    if (warehouseUrl.isNotEmpty) 'warehouseUrl': warehouseUrl,
    if (routeUrl.isNotEmpty) 'routeUrl': routeUrl,
    'order': order,
    'enabled': enabled,
    if (danmuSearchUrl.isNotEmpty) 'danmuSearchUrl': danmuSearchUrl,
    if (indexs) 'indexs': true,
    if (nameOverridden) 'nameOverridden': true,
    if (siteType.isNotEmpty) 'siteType': siteType,
  };

  factory SiteConfig.fromJson(Map<String, dynamic> json) {
    return SiteConfig(
      key: (json['key'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      apiUrl: (json['apiUrl'] ?? '').toString(),
      searchable: json['searchable'] is bool
          ? json['searchable'] as bool
          : true,
      quickSearch: json['quickSearch'] is bool
          ? json['quickSearch'] as bool
          : true,
      warehouseUrl: (json['warehouseUrl'] ?? '').toString(),
      routeUrl: (json['routeUrl'] ?? '').toString(),
      ext: (json['ext'] ?? '').toString(),
      order: json['order'] is num ? (json['order'] as num).toInt() : 0,
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      danmuSearchUrl: (json['danmuSearchUrl'] ?? '').toString(),
      indexs: json['indexs'] == true || json['indexs'] == 1,
      nameOverridden: json['nameOverridden'] == true,
      siteType: (json['siteType'] ??
              (json['type'] is String &&
                      int.tryParse(json['type'].toString()) == null
                  ? json['type']
                  : ''))
          .toString(),
    );
  }
}

class RepoRouteItem {
  const RepoRouteItem({
    required this.name,
    required this.url,
    this.storeHouseName = '',
  });

  final String name;
  final String url;
  final String storeHouseName;

  RepoRouteItem copyWith({String? name, String? url, String? storeHouseName}) {
    return RepoRouteItem(
      name: name ?? this.name,
      url: url ?? this.url,
      storeHouseName: storeHouseName ?? this.storeHouseName,
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'url': url,
    if (storeHouseName.isNotEmpty) 'storeHouseName': storeHouseName,
  };

  factory RepoRouteItem.fromJson(Map<String, dynamic> json) {
    return RepoRouteItem(
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      storeHouseName: (json['storeHouseName'] ?? '').toString(),
    );
  }
}

class StoreHouseItem {
  const StoreHouseItem({required this.name, required this.url});

  final String name;
  final String url;

  StoreHouseItem copyWith({String? name, String? url}) {
    return StoreHouseItem(name: name ?? this.name, url: url ?? this.url);
  }

  Map<String, dynamic> toJson() => {'name': name, 'url': url};

  factory StoreHouseItem.fromJson(Map<String, dynamic> json) {
    return StoreHouseItem(
      name: (json['name'] ?? json['sourceName'] ?? '').toString(),
      url: (json['url'] ?? json['sourceUrl'] ?? '').toString(),
    );
  }
}

class MultiRepoConfig {
  const MultiRepoConfig({
    this.rootUrl = '',
    this.storeHouses = const [],
    this.activeStoreHouseIndex = -1,
    this.activeStoreHouseName = '',
    this.activeStoreHouseUrl = '',
    this.routes = const [],
    this.activeRouteIndex = -1,
    this.activeRouteName = '',
    this.activeRouteUrl = '',
  });

  final String rootUrl;
  final List<StoreHouseItem> storeHouses;
  final int activeStoreHouseIndex;
  final String activeStoreHouseName;
  final String activeStoreHouseUrl;
  final List<RepoRouteItem> routes;
  final int activeRouteIndex;
  final String activeRouteName;
  final String activeRouteUrl;

  bool get hasStoreHouses => storeHouses.isNotEmpty;

  /// True when the subscription exposes selectable warehouses (`storeHouse`)
  /// or 2+ routes (`urls`). Single-route configs stay invisible to avoid UI clutter.
  bool get isMultiRepo => routes.length >= 2 || storeHouses.isNotEmpty;

  int get totalOptionCount =>
      routes.isNotEmpty ? routes.length : storeHouses.length;

  StoreHouseItem? get activeStoreHouse {
    if (activeStoreHouseIndex >= 0 &&
        activeStoreHouseIndex < storeHouses.length) {
      return storeHouses[activeStoreHouseIndex];
    }
    if (activeStoreHouseUrl.isNotEmpty) {
      for (final item in storeHouses) {
        if (item.url == activeStoreHouseUrl) return item;
      }
    }
    return null;
  }

  RepoRouteItem? get activeRoute {
    if (activeRouteIndex >= 0 && activeRouteIndex < routes.length) {
      return routes[activeRouteIndex];
    }
    if (activeRouteUrl.isNotEmpty) {
      for (final item in routes) {
        if (item.url == activeRouteUrl) return item;
      }
    }
    return null;
  }

  String get displayLabel {
    final sh = activeStoreHouseName.trim();
    final route = activeRouteName.trim();
    if (sh.isNotEmpty && route.isNotEmpty && sh != route) {
      return '$sh · $route';
    }
    if (route.isNotEmpty) return route;
    if (sh.isNotEmpty) return sh;
    return '多仓订阅（尚未启用）';
  }

  MultiRepoConfig copyWith({
    String? rootUrl,
    List<StoreHouseItem>? storeHouses,
    int? activeStoreHouseIndex,
    String? activeStoreHouseName,
    String? activeStoreHouseUrl,
    List<RepoRouteItem>? routes,
    int? activeRouteIndex,
    String? activeRouteName,
    String? activeRouteUrl,
  }) {
    return MultiRepoConfig(
      rootUrl: rootUrl ?? this.rootUrl,
      storeHouses: storeHouses ?? this.storeHouses,
      activeStoreHouseIndex:
          activeStoreHouseIndex ?? this.activeStoreHouseIndex,
      activeStoreHouseName: activeStoreHouseName ?? this.activeStoreHouseName,
      activeStoreHouseUrl: activeStoreHouseUrl ?? this.activeStoreHouseUrl,
      routes: routes ?? this.routes,
      activeRouteIndex: activeRouteIndex ?? this.activeRouteIndex,
      activeRouteName: activeRouteName ?? this.activeRouteName,
      activeRouteUrl: activeRouteUrl ?? this.activeRouteUrl,
    );
  }

  Map<String, dynamic> toJson() => {
    'rootUrl': rootUrl,
    'storeHouses': storeHouses.map((e) => e.toJson()).toList(),
    'activeStoreHouseIndex': activeStoreHouseIndex,
    'activeStoreHouseName': activeStoreHouseName,
    'activeStoreHouseUrl': activeStoreHouseUrl,
    'routes': routes.map((e) => e.toJson()).toList(),
    'activeRouteIndex': activeRouteIndex,
    'activeRouteName': activeRouteName,
    'activeRouteUrl': activeRouteUrl,
  };

  factory MultiRepoConfig.fromJson(Map<String, dynamic> json) {
    final storeHouses = <StoreHouseItem>[];
    if (json['storeHouses'] is List) {
      for (final item in json['storeHouses'] as List) {
        if (item is Map) {
          final parsed = StoreHouseItem.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (parsed.url.isNotEmpty) {
            storeHouses.add(parsed);
          }
        }
      }
    }
    final routes = <RepoRouteItem>[];
    if (json['routes'] is List) {
      for (final item in json['routes'] as List) {
        if (item is Map) {
          final parsed = RepoRouteItem.fromJson(
            Map<String, dynamic>.from(item),
          );
          if (parsed.url.isNotEmpty) {
            routes.add(parsed);
          }
        }
      }
    }
    return MultiRepoConfig(
      rootUrl: (json['rootUrl'] ?? '').toString(),
      storeHouses: storeHouses,
      activeStoreHouseIndex: json['activeStoreHouseIndex'] is num
          ? (json['activeStoreHouseIndex'] as num).toInt()
          : -1,
      activeStoreHouseName: (json['activeStoreHouseName'] ?? '').toString(),
      activeStoreHouseUrl: (json['activeStoreHouseUrl'] ?? '').toString(),
      routes: routes,
      activeRouteIndex: json['activeRouteIndex'] is num
          ? (json['activeRouteIndex'] as num).toInt()
          : -1,
      activeRouteName: (json['activeRouteName'] ?? '').toString(),
      activeRouteUrl: (json['activeRouteUrl'] ?? '').toString(),
    );
  }
}

class SubscriptionImportResult {
  const SubscriptionImportResult({
    this.sites = const [],
    this.liveSources = const [],
    this.skippedJarCount = 0,
    this.skippedPythonCount = 0,
    this.warnings = const [],
    this.multiRepo,
    this.parses = const [],
    this.bundleMd5 = '',
  });

  SubscriptionImportResult withSelection(
    MultiRepoConfig? config, {
    List<String>? messages,
    int? skippedPython,
    List<SiteConfig>? effectiveSites,
  }) => SubscriptionImportResult(
    sites: effectiveSites ?? sites,
    liveSources: liveSources,
    skippedJarCount: skippedJarCount,
    skippedPythonCount: skippedPython ?? skippedPythonCount,
    warnings: messages ?? warnings,
    multiRepo: config,
    parses: parses,
    bundleMd5: bundleMd5,
  );

  final List<SiteConfig> sites;

  /// Live playlists auto-detected from the config (`lives` array / 直播站).
  final List<LiveSourceConfig> liveSources;
  final int skippedJarCount;
  final int skippedPythonCount;
  bool get usable => sites.isNotEmpty;
  String get loadSummary {
    final skipped = skippedJarCount > 0
        ? '（跳过 $skippedJarCount 个安卓 .jar 源）'
        : '';
    if (sites.isEmpty) {
      return '当前线路无可用猫源站$skipped，已保留原有点播列表';
    }
    return '加载 ${sites.length} 个站源$skipped';
  }

  final List<String> warnings;
  final MultiRepoConfig? multiRepo;
  final List<ParseConfig> parses;

  /// Author-declared bundle md5 (`index.js.md5`) when known; used to
  /// auto-sync author fixes by comparing on startup.
  final String bundleMd5;

  /// True when the subscription contained Android-only `.jar` spiders and zero
  /// cross-platform playable sites.
  bool get isAndroidJarOnly => !usable && skippedJarCount > 0;

  Map<String, dynamic> toJson() => {
    'sites': sites.map((s) => s.toJson()).toList(),
    if (liveSources.isNotEmpty)
      'liveSources': liveSources.map((s) => s.toJson()).toList(),
    'skippedJarCount': skippedJarCount,
    'skippedPythonCount': skippedPythonCount,
    'warnings': warnings,
    if (multiRepo != null) 'multiRepo': multiRepo!.toJson(),
  };

  factory SubscriptionImportResult.fromJson(Map<String, dynamic> json) {
    final sites = <SiteConfig>[];
    if (json['sites'] is List) {
      for (final item in json['sites'] as List) {
        if (item is Map) {
          sites.add(SiteConfig.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final warnings = <String>[];
    if (json['warnings'] is List) {
      for (final item in json['warnings'] as List) {
        warnings.add(item.toString());
      }
    }
    MultiRepoConfig? multiRepo;
    if (json['multiRepo'] is Map) {
      multiRepo = MultiRepoConfig.fromJson(
        Map<String, dynamic>.from(json['multiRepo'] as Map),
      );
    }
    final liveSources = <LiveSourceConfig>[];
    if (json['liveSources'] is List) {
      for (final item in json['liveSources'] as List) {
        if (item is Map) {
          liveSources.add(
            LiveSourceConfig.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return SubscriptionImportResult(
      sites: sites,
      liveSources: liveSources,
      skippedPythonCount: (json['skippedPythonCount'] as num?)?.toInt() ?? 0,
      skippedJarCount: json['skippedJarCount'] is num
          ? (json['skippedJarCount'] as num).toInt()
          : 0,
      warnings: warnings,
      multiRepo: multiRepo,
    );
  }
}
