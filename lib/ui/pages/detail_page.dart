import 'dart:async';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/cloud/pan_resolver.dart';
import '../../core/models/media_meta.dart';
import '../../core/models/playback_models.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/cupo_snackbar.dart';
import '../widgets/cinema_backdrop.dart';
import '../widgets/episode_picker_widgets.dart';
import '../widgets/tv_focusable.dart';
import 'player_page.dart';

/// Full-bleed immersive detail page (zero mini-player window!) featuring
/// `CinemaBackdrop`, metadata & expandable synopsis, primary red Play/Resume
/// CTA, Favorite / Search-same-title / Reverse-order controls, route pills
/// with automatic cloud-drive share expansion, and paginated episode grid.
class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.sourceManager,
    required this.initialItem,
    this.onSearchSameTitle,
    this.onOpenCloudSettings,
    this.onOpenBundleConfigCenter,
  });

  final SourceManager sourceManager;
  final VodItem initialItem;
  final ValueChanged<String>? onSearchSameTitle;
  final VoidCallback? onOpenCloudSettings;

  /// Opens the bundle config center (pan login) from the player's
  /// not-configured dialog.
  final VoidCallback? onOpenBundleConfigCenter;

  /// Resolves the cloud drive provider for a single episode.
  static PanProvider? detectPanProviderForEpisode(PlayEpisode ep) {
    switch (ep.panProvider.trim().toLowerCase()) {
      case 'quark':
        return PanProvider.quark;
      case 'uc':
        return PanProvider.uc;
      case 'baidu':
        return PanProvider.baidu;
    }
    return PanResolver.detectProvider(ep.url);
  }

  /// Resolves the cloud drive provider representing [source], if any.
  static PanProvider? detectPanProviderForSource(PlaySource source) {
    for (final ep in source.episodes) {
      final p = detectPanProviderForEpisode(ep);
      if (p != null) return p;
    }
    return _nameProvider(source.name);
  }

  static PanProvider? _nameProvider(String name) {
    final lower = name.toLowerCase();
    if (lower.contains('百度')) return PanProvider.baidu;
    if (lower.contains('夸克')) return PanProvider.quark;
    if (lower.contains('uc')) return PanProvider.uc;
    return null;
  }

  /// Formats an episode/resource chip with an unmistakable `[夸克]` / `[UC]` /
  /// `[百度]` source badge plus purified quality/episode spec so cluttered raw
  /// release names or bare `#1` labels never confuse the user.
  static String formatEpisodeChipLabel(
    PlayEpisode ep, {
    PlaySource? source,
    int index = 0,
    int maxLen = 34,
  }) {
    final provider =
        detectPanProviderForEpisode(ep) ??
        (source != null ? detectPanProviderForSource(source) : null);
    return _resolvedLabel(ep, provider, index, maxLen);
  }

  static String _resolvedLabel(
    PlayEpisode ep,
    PanProvider? provider,
    int index,
    int maxLen,
  ) {
    if (provider == null) {
      return _formatEpisodeLabel(ep.name, maxLen: maxLen);
    }

    final prefix = switch (provider) {
      PanProvider.quark => '[夸克]',
      PanProvider.uc => '[UC]',
      PanProvider.baidu => '[百度]',
    };
    final bodyMaxLen = (maxLen - prefix.length - 1).clamp(10, maxLen);
    final rawCandidate = _chooseCleanCandidate(ep, provider);
    final purified = _purifyPanResourceSpec(
      rawCandidate,
      index: index,
      maxLen: bodyMaxLen,
    );
    if (RegExp(r'^第\d+集').hasMatch(purified)) return purified;
    return '$prefix $purified';
  }

  static String _chooseCleanCandidate(PlayEpisode ep, PanProvider provider) {
    final name = ep.name.trim();
    final fileName = ep.panFileName.trim();
    final isGenericName =
        name.isEmpty ||
        RegExp(
          r'^(?:夸克|UC|百度)?(?:网盘)?\s*#?\d+$',
          caseSensitive: false,
        ).hasMatch(name) ||
        name == provider.displayName;
    if (isGenericName && fileName.isNotEmpty) return fileName;
    if (name.isNotEmpty) return name;
    return fileName;
  }

  static String _purifyPanResourceSpec(
    String raw, {
    required int index,
    required int maxLen,
  }) {
    var s = raw
        .replaceAll(RegExp(r'https?://\S+'), ' ')
        .replaceAll(
          RegExp(
            r'\.(?:mp4|mkv|avi|mov|flv|ts|m4v|webm|rmvb|wmv|mpg|mpeg|iso)$',
            caseSensitive: false,
          ),
          '',
        )
        .replaceAll(
          RegExp(r'[【\[](?:更多|关注|微信|资源|分享|首发|压制|字幕组)[^】\]]*[】\]]'),
          ' ',
        )
        .replaceAll(
          RegExp(
            r'(?:百度网盘|夸克网盘|UC\s*网盘|网盘资源|转存观看|复制链接|立即下载)',
            caseSensitive: false,
          ),
          ' ',
        )
        .trim();

    if (s.isEmpty || RegExp(r'^#?\d+$').hasMatch(s)) {
      return '资源${index + 1}';
    }

    // Preserve full descriptive variety/dated cloud filenames (e.g.
    // `2026.10.29_第3期（下）加更版_4K`) so different editions under the same
    // episode never collapse into duplicate `第03集 · 4K` chips. Bare movie
    // qualifiers like `加长版`/`完整版` are excluded so movies such as
    // `指环王.2001.加长版.2160p.REMUX.mkv` still purify cleanly below.
    final isDescriptiveVariety = RegExp(
      r'(?:20\d{2}[.\-_]\d{1,2}[.\-_]\d{1,2}|第\s*\d+\s*期|正片|加更|沉浸|纯享|抢鲜|先导|幕后|衍生|花絮|未播|彩蛋|特辑|番外|会员版|直拍|陪看)',
    ).hasMatch(s);
    if (isDescriptiveVariety) {
      final cleanedVariety = s.replaceAll(RegExp(r'\s+'), ' ').trim();
      return _formatEpisodeLabel(cleanedVariety, maxLen: maxLen);
    }

    // Extract explicit episode marker (S01E01 / EP01 / E01 / 第01集 / SP01).
    String? epToken;
    final seMatch = RegExp(
      r'\b(S\d{1,2}E\d{1,3})\b',
      caseSensitive: false,
    ).firstMatch(s);
    if (seMatch != null) {
      epToken = seMatch.group(1)!.toUpperCase();
    } else {
      final zhEpMatch = RegExp(r'第\s*0*(\d{1,4})\s*[集话期]').firstMatch(s);
      if (zhEpMatch != null) {
        final numStr = zhEpMatch.group(1)!.padLeft(2, '0');
        epToken = '第$numStr集';
      } else {
        final eMatch = RegExp(
          r'(?:^|[\s._\-\[\(【\]】])(EP?\d{1,4}|SP\d{1,2}|OVA\d{1,2})(?:$|[\s._\-\]\)】])',
          caseSensitive: false,
        ).firstMatch(s);
        if (eMatch != null) {
          final token = eMatch.group(1)!.toUpperCase();
          final num = RegExp(r'\d+').firstMatch(token)?.group(0);
          epToken = (token.startsWith('E') && num != null)
              ? '第${int.parse(num)}集'
              : token;
        }
      }
    }

    // Extract standardized quality & edition tags.
    final specs = <String>[];
    void addSpec(String tag) {
      if (!specs.contains(tag)) specs.add(tag);
    }

    final upper = s.toUpperCase();
    if (upper.contains('4K') || upper.contains('2160P')) {
      addSpec('4K');
    } else if (upper.contains('1080P')) {
      addSpec('1080P');
    } else if (upper.contains('720P')) {
      addSpec('720P');
    }

    if (s.contains('杜比视界') ||
        upper.contains('DOLBY VISION') ||
        RegExp(r'(?:^|[\s._\-])DV(?:$|[\s._\-])').hasMatch(upper)) {
      addSpec('杜比视界');
    }
    if (upper.contains('HDR10+')) {
      addSpec('HDR10+');
    } else if (upper.contains('HDR')) {
      addSpec('HDR');
    }
    if (s.contains('原盘') || upper.contains('REMUX') || upper.contains('BDMV')) {
      addSpec('原盘');
    } else if (s.contains('蓝光') || upper.contains('BLURAY')) {
      addSpec('蓝光');
    }
    if (upper.contains('60FPS') || s.contains('高帧率') || s.contains('高码')) {
      addSpec('高码');
    }
    if (s.contains('特效字幕')) {
      addSpec('特效字幕');
    } else if (s.contains('国粤双语') || s.contains('双语')) {
      addSpec('双语');
    } else if (s.contains('中字') || s.contains('内嵌字幕')) {
      addSpec('中字');
    }

    if (epToken != null) {
      if (specs.isEmpty) return epToken;
      return '$epToken · ${specs.take(2).join(' ')}';
    }

    if (specs.isNotEmpty) {
      // Preserve short edition qualifiers if present (e.g. IMAX / 导剪版).
      if (upper.contains('IMAX')) addSpec('IMAX');
      if (s.contains('导剪版') || s.contains('导演剪辑版')) addSpec('导剪版');
      if (s.contains('加长版')) addSpec('加长版');
      return _formatEpisodeLabel(specs.take(3).join(' '), maxLen: maxLen);
    }

    // No standard spec token matched (e.g. custom named folder/edition):
    // clean separators & release-group clutter into a concise readable label.
    final normalized = s
        .replaceAll(
          RegExp(
            r'\b(?:WEB-?DL|WEBRip|x26[45]|H\.?26[45]|HEVC|AVC|AAC|DDP?5\.1|Atmos|DTS(?:-HD)?)\b',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'[._]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (normalized.isEmpty) return '资源${index + 1}';
    return _formatEpisodeLabel(normalized, maxLen: maxLen);
  }

  /// Preserves both leading title and trailing quality/edition tokens when
  /// displaying long cloud-drive filenames so different 4K versions remain distinct.
  static String _formatEpisodeLabel(String raw, {int maxLen = 32}) {
    final s = raw.trim();
    if (s.length <= maxLen) return s;
    final head = (maxLen * 0.56).floor();
    final tail = maxLen - head - 1;
    if (head <= 4 || tail <= 4) return s;
    return '${s.substring(0, head)}…${s.substring(s.length - tail)}';
  }

  @override
  State<DetailPage> createState() => _DetailPageState();
}

/// One immutable route object owns one set of labels, in original order.
class EpisodeRouteLabels {
  EpisodeRouteLabels._(PlaySource source) {
    providers = source.episodes
        .map(DetailPage.detectPanProviderForEpisode)
        .toList(growable: false);
    requiredProviders = providers.nonNulls.toSet();
    provider =
        requiredProviders.firstOrNull ?? DetailPage._nameProvider(source.name);
    labels = List.generate(
      providers.length,
      (i) => DetailPage._resolvedLabel(
        source.episodes[i],
        providers[i] ?? provider,
        i,
        160,
      ),
      growable: false,
    );
    hasLongNames = EpisodePickerHelper.hasLongTitles(labels);
  }

  static final _cache = Expando<EpisodeRouteLabels>();
  factory EpisodeRouteLabels(PlaySource source) =>
      _cache[source] ??= EpisodeRouteLabels._(source);

  late final List<PanProvider?> providers;
  late final Set<PanProvider> requiredProviders;
  late final PanProvider? provider;
  late final List<String> labels;
  late final bool hasLongNames;

  int originalIndex(int displayIndex, bool reversed) =>
      reversed ? labels.length - 1 - displayIndex : displayIndex;
}

class _DetailPageState extends State<DetailPage> {
  static const int _pageChunkSize = 20;

  late VodItem _vod;
  MediaMeta? _meta;
  WatchHistoryItem? _history;
  bool _isFavorite = false;
  bool _isOpeningPlayer = false;
  bool _isLoadingDetail = true;
  String _detailError = '';
  bool _synopsisExpanded = false;
  bool _reversedOrder = false;
  int _selectedRouteIndex = 0;
  int _selectedChunkIndex = 0;

  /// Episode the user is currently on (history resume point or last
  /// tapped tile). Switching routes re-matches this episode in the new
  /// route instead of resetting to episode 1 / chunk 1 (UZN behaviour).
  int _currentEpisodeIndex = 0;

  /// All aggregated same-title candidates with relevance scores against this
  /// page's title. The old `title.contains(keyword)` filter kept every
  /// longer title containing the name (and arrival order buried the exact
  /// matches); now exact + high-relevance show by default, sorted first,
  /// and low-relevance rows wait behind an expand toggle with counts.
  final List<({VodItem item, double score, int seq})> _sameTitleResults = [];
  int _sameTitleCardSeq = 0;
  bool _sameTitleShowAll = false;
  bool _sameTitleSearching = false;
  bool _sameTitleDone = false;
  StreamSubscription<SearchChunk>? _sameTitleSub;
  int _sameTitleSeq = 0;

  @override
  void initState() {
    super.initState();
    _vod = _withOrderedRoutes(widget.initialItem);
    _refreshLocalState();
    _loadMetadataAndDetail();
  }

  void _refreshLocalState() {
    final storage = widget.sourceManager.storage;
    _history = storage.findWatchHistory(_vod.siteKey, _vod.id);
    _isFavorite = storage.isFavorite(_vod.siteKey, _vod.id);
    if (_history != null && _vod.playSources.isNotEmpty) {
      _selectedRouteIndex = _history!.routeIndex.clamp(
        0,
        _vod.playSources.length - 1,
      );
      final episodes = _vod.playSources[_selectedRouteIndex].episodes;
      if (episodes.isNotEmpty) {
        _currentEpisodeIndex = _history!.episodeIndex.clamp(
          0,
          episodes.length - 1,
        );
        _selectedChunkIndex = _chunkForEpisode(
          _currentEpisodeIndex,
          episodes.length,
        );
      }
    }
  }

  int _chunkForEpisode(int episodeIndex, int total) {
    if (total <= 0) return 0;
    final displayIndex = _reversedOrder
        ? total - 1 - episodeIndex.clamp(0, total - 1)
        : episodeIndex.clamp(0, total - 1);
    return displayIndex ~/ _pageChunkSize;
  }

  void _switchRoute(int nextRouteIndex) {
    if (nextRouteIndex == _selectedRouteIndex ||
        nextRouteIndex < 0 ||
        nextRouteIndex >= _vod.playSources.length) {
      return;
    }
    final from = _vod.playSources[_selectedRouteIndex];
    final to = _vod.playSources[nextRouteIndex];
    final matched = EpisodePickerHelper.matchEpisodeIndex(
      from: from.episodes,
      to: to.episodes,
      currentIndex: _currentEpisodeIndex,
    );
    setState(() {
      _selectedRouteIndex = nextRouteIndex;
      _currentEpisodeIndex = matched;
      _selectedChunkIndex = _chunkForEpisode(matched, to.episodes.length);
    });
  }

  Future<void> _loadMetadataAndDetail() async {
    if (mounted) {
      setState(() {
        _isLoadingDetail = true;
        _detailError = '';
      });
    }
    final metaFuture = widget.sourceManager.mediaMetaService.fetchMeta(
      _vod.title,
      rawYear: _vod.year,
    );
    final detailFuture = widget.sourceManager.loadDetail(
      _vod,
      expandPanShares: true,
    );

    metaFuture
        .then((meta) {
          if (mounted && meta != null) {
            setState(() => _meta = meta);
          }
        })
        .catchError((_) {});

    try {
      final detailed = _withOrderedRoutes(await detailFuture);
      if (!mounted) return;
      setState(() {
        _vod = detailed;
        _isLoadingDetail = false;
        _detailError = '';
        if (_history != null && _vod.playSources.isNotEmpty) {
          _selectedRouteIndex = _history!.routeIndex.clamp(
            0,
            _vod.playSources.length - 1,
          );
          final episodes = _vod.playSources[_selectedRouteIndex].episodes;
          if (episodes.isNotEmpty) {
            _currentEpisodeIndex = _history!.episodeIndex.clamp(
              0,
              episodes.length - 1,
            );
            _selectedChunkIndex = _chunkForEpisode(
              _currentEpisodeIndex,
              episodes.length,
            );
          }
        } else {
          _selectedRouteIndex = 0;
          _currentEpisodeIndex = 0;
          _selectedChunkIndex = 0;
        }
      });
      // v1.4.8: opening a favorited show's detail also runs the
      // episode-count check, so updates are caught outside 追剧 too.
      if (widget.sourceManager.storage.isFavorite(_vod.siteKey, _vod.id)) {
        final count = FavoriteItem.episodeCountOf(_vod);
        if (count > 0) {
          widget.sourceManager.storage.recordFavoriteEpisodeCheck(
              _vod.vodKey, count, remarks: _vod.remarks);
        }
      }
      if (_vod.playSources.isEmpty) _startSameTitleSearch();
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoadingDetail = false;
          _detailError = '详情加载失败：$e';
        });
        _startSameTitleSearch();
      }
    }
  }

  @override
  void dispose() {
    _sameTitleSub?.cancel();
    super.dispose();
  }

  void _startSameTitleSearch() {
    if (widget.onSearchSameTitle != null) return;
    if (_sameTitleSearching || _sameTitleDone) return;
    final kw = TitleCleaner.cleanTitle(_vod.title);
    if (kw.isEmpty) return;
    final seq = ++_sameTitleSeq;
    setState(() => _sameTitleSearching = true);
    _sameTitleSub?.cancel();
    _sameTitleSub = widget.sourceManager
        .searchStream(kw, concurrency: 16)
        .listen(
          (chunk) {
            if (!mounted || seq != _sameTitleSeq) return;
            if (chunk.completed) {
              setState(() {
                _sameTitleSearching = false;
                _sameTitleDone = true;
              });
              return;
            }
            final fresh = <({VodItem item, double score, int seq})>[];
            for (final item in chunk.items) {
              if (item.siteKey == _vod.siteKey && item.id == _vod.id) continue;
              if (_sameTitleResults.any(
                    (e) =>
                        e.item.siteKey == item.siteKey && e.item.id == item.id,
                  ) ||
                  fresh.any(
                    (e) =>
                        e.item.siteKey == item.siteKey && e.item.id == item.id,
                  )) {
                continue;
              }
              fresh.add((
                item: item,
                score: TitleCleaner.titleRelevanceScore(kw, item.title),
                seq: _sameTitleCardSeq++,
              ));
            }
            if (fresh.isNotEmpty) {
              setState(() => _sameTitleResults.addAll(fresh));
            }
          },
          onDone: () {
            if (!mounted || seq != _sameTitleSeq) return;
            setState(() {
              _sameTitleSearching = false;
              _sameTitleDone = true;
            });
          },
          onError: (_) {
            if (!mounted || seq != _sameTitleSeq) return;
            setState(() {
              _sameTitleSearching = false;
              _sameTitleDone = true;
            });
          },
        );
  }

  int get _sameTitleHighCount => _sameTitleResults
      .where((e) => e.score >= TitleCleaner.highRelevanceThreshold)
      .length;

  int get _sameTitleExactCount => _sameTitleResults
      .where((e) => e.score >= TitleCleaner.exactRelevanceThreshold)
      .length;

  int get _sameTitleHiddenCount =>
      _sameTitleResults.length - _sameTitleHighCount;

  /// Exact 同名 first, then high relevance; low-relevance rows only when the
  /// user expanded. Arrival order breaks ties.
  List<({VodItem item, double score, int seq})> get _sameTitleVisible {
    final visible = _sameTitleResults
        .where(
          (e) =>
              _sameTitleShowAll ||
              e.score >= TitleCleaner.highRelevanceThreshold,
        )
        .toList();
    visible.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0 ? byScore : a.seq.compareTo(b.seq);
    });
    return visible;
  }

  Widget? _buildSameTitleToggle() {
    if (_sameTitleHiddenCount == 0) return null;
    return CupoFocusPill(
      key: const ValueKey('detail_same_title_toggle'),
      label: _sameTitleShowAll
          ? '只看精确/高相关（$_sameTitleHighCount 条）'
          : '展开全部（另有 $_sameTitleHiddenCount 条低相关）',
      selected: _sameTitleShowAll,
      autoSelectOnFocus: false,
      fontSize: 12.5,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      borderRadius: 10,
      leading: Icon(
        _sameTitleShowAll
            ? Icons.filter_alt_rounded
            : Icons.unfold_more_rounded,
        size: 14,
        color: CupoColors.gold,
      ),
      onSelect: () => setState(() => _sameTitleShowAll = !_sameTitleShowAll),
    );
  }

  Future<void> _openSameTitleResult(VodItem item) async {
    _sameTitleSub?.cancel();
    setState(() {
      _vod = _withOrderedRoutes(item);
      _sameTitleResults.clear();
      _sameTitleCardSeq = 0;
      _sameTitleShowAll = false;
      _sameTitleSearching = false;
      _sameTitleDone = false;
      _selectedRouteIndex = 0;
      _selectedChunkIndex = 0;
      _currentEpisodeIndex = 0;
      _refreshLocalState();
    });
    await _loadMetadataAndDetail();
  }

  Future<void> _toggleFavorite() async {
    final added = await widget.sourceManager.storage.toggleFavorite(
      FavoriteItem(
        vodKey: _vod.vodKey,
        siteKey: _vod.siteKey,
        siteName: _vod.siteName,
        vodId: _vod.id,
        title: TitleCleaner.cleanTitle(_vod.title),
        posterUrl: _vod.posterUrl,
        remarks: _vod.remarks,
        year: _vod.year,
        addedAt: DateTime.now().millisecondsSinceEpoch,
        // v1.4.8 baseline snapshot at favorite time; later increases
        // are detected as update days (no fake update today).
        episodeCount: FavoriteItem.episodeCountOf(_vod),
        episodeCheckedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (!mounted) return;
    setState(() => _isFavorite = added);
    showCupoSnackBar(context, added ? '已加入追剧' : '已从追剧移除');
  }

  Future<void> _openPlayer({
    required int routeIndex,
    required int episodeIndex,
    int positionMs = 0,
  }) async {
    if (_isOpeningPlayer) return;
    _isOpeningPlayer = true;
    try {
      if (_vod.playSources.isEmpty) {
        showCupoSnackBar(context, '当前影片暂无可播放线路');
        return;
      }
      await Navigator.of(context).push(
        PlayerPage.route(
          PlayerPage.vod(
            sourceManager: widget.sourceManager,
            vod: _vod,
            initialRouteIndex: routeIndex,
            initialEpisodeIndex: episodeIndex,
            initialPositionMs: positionMs,
            onOpenCloudSettings: () {
              Navigator.of(context).maybePop();
              widget.onOpenCloudSettings?.call();
            },
            onOpenBundleConfigCenter: () {
              Navigator.of(context).maybePop();
              widget.onOpenBundleConfigCenter?.call();
            },
          ),
        ),
      );
      if (mounted) {
        setState(_refreshLocalState);
      }
    } finally {
      _isOpeningPlayer = false;
    }
  }

  PanProvider? _detectSourcePanProvider(PlaySource source) =>
      EpisodeRouteLabels(source).provider;

  bool _routeNeedsCloudBinding(PlaySource source) {
    final storage = widget.sourceManager.storage;
    for (final provider in EpisodeRouteLabels(source).requiredProviders) {
      if (provider == PanProvider.quark && storage.quarkCookie.trim().isEmpty) {
        return true;
      }
      if (provider == PanProvider.uc && storage.ucCookie.trim().isEmpty) {
        return true;
      }
      if (provider == PanProvider.baidu && storage.baiduCookie.trim().isEmpty) {
        return true;
      }
    }
    return false;
  }

  VodItem _withOrderedRoutes(VodItem item) {
    if (item.playSources.length <= 1) return item;
    final indexed = item.playSources.asMap().entries.toList();
    int tierFor(PlaySource source) {
      final pan = _detectSourcePanProvider(source);
      if (pan == null) return 1; // Direct HTTP / HLS immediately playable
      return _routeNeedsCloudBinding(source) ? 2 : 0; // Bound pan routes #1!
    }

    indexed.sort((a, b) {
      final cmp = tierFor(a.value).compareTo(tierFor(b.value));
      return cmp != 0 ? cmp : a.key.compareTo(b.key);
    });
    return item.copyWith(playSources: [for (final e in indexed) e.value]);
  }

  /// Resource badges for a route, UZN/AinanPlayer-style: type （直连/网盘）,
  /// quality （原画/4K/HDR/1080P...), episode count and binding state, so
  /// the right line is recognisable at a glance without opening it.
  List<String> _routeBadges(PlaySource source) {
    final pan = _detectSourcePanProvider(source);
    final haystack = StringBuffer(source.name);
    for (final ep in source.episodes.take(6)) {
      haystack.write(' ${ep.name} ${ep.panFileName}');
    }
    final text = haystack.toString().toLowerCase();
    final badges = <String>[
      if (pan != null) pan.displayName else '直连',
      if (text.contains('原画')) '原画',
      if (text.contains('4k') || text.contains('2160')) '4K',
      if (text.contains('hdr') || text.contains('杜比视界')) 'HDR',
      if (text.contains('杜比全景声') || text.contains('atmos')) '全景声',
      if (!text.contains('4k') &&
          !text.contains('2160') &&
          text.contains('1080'))
        '1080P',
      if (text.contains('720') && !text.contains('1080')) '720P',
      '${source.episodes.length}集',
      if (pan != null) (_routeNeedsCloudBinding(source) ? '未绑·点此扫码' : '已绑定'),
    ];
    return badges;
  }

  String _buildRoutePillLabel(PlaySource source) {
    final pan = _detectSourcePanProvider(source);
    final badges = _routeBadges(source).join(' · ');
    if (pan != null) return badges;
    final clean = source.name.trim();
    // Direct routes keep their own name first; badges follow unless the
    // name already says it all.
    return clean.isEmpty ? badges : '$clean · $badges';
  }

  String _bindingPromptForRoute(PlaySource source) {
    final pan = _detectSourcePanProvider(source);
    return switch (pan) {
      PanProvider.baidu =>
        '该线路为百度网盘资源（自动适配 SVIP 原画 / 普通 1080P 免限速），扫码或粘贴 Cookie 绑定后即可秒播。',
      PanProvider.quark => '该线路为夸克网盘 4K 原画资源，扫码登录或粘贴 Cookie 后即可免转码秒播。',
      PanProvider.uc => '该线路为 UC 网盘 4K 原画资源，绑定 UC Cookie 后即可免转码秒播。',
      null => '该线路为 4K 原画网盘资源，绑定夸克 / UC / 百度账号后即可免转码秒播。',
    };
  }

  List<String> _detailTags({
    required String effectiveYear,
    required String cleanRemark,
  }) {
    final seen = <String>{};
    final tags = <String>[];
    void add(String raw) {
      for (final part in raw.split(RegExp(r'[/／,，、|·]'))) {
        final tag = part.trim();
        if (tag.isEmpty) continue;
        final key = tag.toLowerCase().replaceAll(RegExp(r'\s+'), '');
        if (seen.add(key)) tags.add(tag);
      }
    }

    add(effectiveYear);
    add(_vod.area);
    add(_vod.typeName);
    for (final genre in _meta?.genres ?? const <String>[]) {
      add(genre);
    }
    add(_vod.siteName);
    add(cleanRemark);
    return tags;
  }

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final viewPadding = MediaQuery.paddingOf(context);
    final cleanTitle = TitleCleaner.cleanTitle(_vod.title);
    final effectiveYear = _vod.year.isNotEmpty
        ? _vod.year
        : (_meta?.year ?? '');
    final parsedScore =
        TitleCleaner.extractScore(_vod.score) ??
        TitleCleaner.extractScore(_vod.remarks) ??
        ((_meta != null && _meta!.hasValidRating) ? _meta!.rating : null);
    final overview = _vod.content.isNotEmpty
        ? _vod.content
        : (_meta?.overview ?? '');
    final metaGenres = _meta?.genres ?? const <String>[];
    final existingGenreTags = <String>[
      if (_vod.typeName.isNotEmpty) _vod.typeName,
      ...metaGenres,
    ];
    final cleanRemark = TitleCleaner.cleanRemarks(_vod.remarks);
    final showRemarkPill =
        cleanRemark.isNotEmpty &&
        !TitleCleaner.isDuplicateRemarks(cleanRemark, existingGenreTags);

    final cleanDirector = TitleCleaner.cleanPeopleList(_vod.director);
    final cleanActor = TitleCleaner.cleanPeopleList(_vod.actor);

    final activeSource = _vod.playSources.isNotEmpty
        ? _vod.playSources[_selectedRouteIndex.clamp(
            0,
            _vod.playSources.length - 1,
          )]
        : null;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        // Keep Escape / browserBack for desktop keyboards; Android TV hardware
        // KEYCODE_BACK natively pops this route once via didPopRoute without
        // leaking a second back event to the underlying CupoShell.
        const SingleActivator(LogicalKeyboardKey.escape): () {
          Navigator.of(context).maybePop();
        },
        const SingleActivator(LogicalKeyboardKey.browserBack): () {
          Navigator.of(context).maybePop();
        },
      },
      child: Focus(
        canRequestFocus: false,
        child: Scaffold(
          backgroundColor: CupoColors.canvas,
          body: Stack(
            children: [
              CustomScrollView(
                slivers: [
                  SliverToBoxAdapter(
                    child: CinemaBackdrop(
                      title: cleanTitle,
                      posterUrl: _vod.posterUrl,
                      meta: _meta,
                      height:
                          (_vod.posterUrl.trim().isEmpty &&
                              (_meta?.backdropUrl.trim().isEmpty ?? true) &&
                              (_meta?.posterUrl.trim().isEmpty ?? true))
                          ? (isWide ? 260 : 220)
                          : (isWide ? 440 : 336),
                      overlay: SafeArea(
                        bottom: false,
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            isWide ? 36 : 18,
                            isWide ? 84 : 64,
                            isWide ? 36 : 18,
                            16,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Spacer(),
                              // Title + Metadata Badges
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: isWide ? 620 : double.infinity,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      cleanTitle,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: CupoColors.textPrimary,
                                        fontSize: isWide ? 34 : 24,
                                        fontWeight: FontWeight.w800,
                                        height: 1.15,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      children: [
                                        if (parsedScore != null)
                                          _MetaPill(
                                            text:
                                                '★ ${parsedScore.toStringAsFixed(1)}',
                                            color: CupoColors.gold,
                                            background: CupoColors.gold
                                                .withValues(alpha: 0.16),
                                          ),
                                        for (final tag in _detailTags(
                                          effectiveYear: effectiveYear,
                                          cleanRemark: showRemarkPill
                                              ? cleanRemark
                                              : '',
                                        ))
                                          _MetaPill(text: tag),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                  // Actions, Cast & Synopsis
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        (isWide ? 36 : 18) + viewPadding.left,
                        0,
                        (isWide ? 36 : 18) + viewPadding.right,
                        viewPadding.bottom,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 8),
                          _buildActionBar(),
                          if (cleanDirector.isNotEmpty ||
                              cleanActor.isNotEmpty) ...[
                            const SizedBox(height: 18),
                            if (cleanDirector.isNotEmpty)
                              Text(
                                '导演：$cleanDirector',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: CupoColors.textSecondary,
                                  fontSize: 13,
                                ),
                              ),
                            if (cleanActor.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                '主演：$cleanActor',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: CupoColors.textSecondary,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ],
                          if (overview.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            CupoFocusableBox(
                              onTap: () => setState(
                                () => _synopsisExpanded = !_synopsisExpanded,
                              ),
                              builder: (_, focused, hovered) => Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: focused
                                      ? Colors.white.withValues(alpha: 0.06)
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: focused
                                        ? Colors.white.withValues(alpha: 0.85)
                                        : Colors.transparent,
                                    width: 1.5,
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      overview,
                                      maxLines: _synopsisExpanded ? 20 : 3,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: CupoColors.textSecondary,
                                        fontSize: 14,
                                        height: 1.6,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      _synopsisExpanded ? '收起简介' : '展开完整简介',
                                      style: const TextStyle(
                                        color: CupoColors.textPrimary,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 24),
                          _buildRoutesAndEpisodes(activeSource),
                          const SizedBox(height: 48),
                        ],
                      ),
                    ),
                  ),
                ],
              ),

              // Floating glass Back pill pinned at top-left regardless of scroll
              Positioned(
                top: 0,
                left: 0,
                child: SafeArea(
                  bottom: false,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 16, left: 20),
                    child: CupoFocusableBox(
                      ensureVisibleOnFocus: false,
                      onTap: () => Navigator.of(context).maybePop(),
                      builder: (_, focused, hovered) => ClipRRect(
                        borderRadius: BorderRadius.circular(24),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 9,
                            ),
                            decoration: BoxDecoration(
                              color: focused || hovered
                                  ? const Color(0xDD222736)
                                  : const Color(0xB814171F),
                              borderRadius: BorderRadius.circular(24),
                              border: Border.all(
                                color: focused
                                    ? Colors.white
                                    : CupoColors.hairlineStrong,
                                width: focused ? 2.0 : 1.0,
                              ),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.arrow_back_ios_new_rounded,
                                  size: 15,
                                  color: Colors.white,
                                ),
                                SizedBox(width: 6),
                                Text(
                                  '返回',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String get _currentEpisodeLabel {
    final source = _vod.playSources.isEmpty
        ? null
        : _vod.playSources[_selectedRouteIndex.clamp(
            0,
            _vod.playSources.length - 1,
          )];
    if (source == null || source.episodes.isEmpty) {
      return '当前第${_currentEpisodeIndex + 1}集';
    }
    final ep = source
        .episodes[_currentEpisodeIndex.clamp(0, source.episodes.length - 1)];
    final label = DetailPage.formatEpisodeChipLabel(
      ep,
      source: source,
      index: _currentEpisodeIndex,
    );
    final m = RegExp(r'第(\d+)集').firstMatch(label);
    return m != null ? '当前第${m.group(1)}集' : '当前$label';
  }

  Widget _buildActionBar() {
    final hasResume = _history != null && _history!.positionMs > 3000;
    final onHistoryRoute =
        _history != null && _selectedRouteIndex == _history!.routeIndex;
    final resumeLabel = _currentEpisodeLabel.replaceFirst('当前', '');
    final primaryLabel = hasResume && onHistoryRoute
        ? '继续播放 $resumeLabel ${formatPlaybackTime(_history!.positionMs)}'
        : (_vod.playSources.isNotEmpty &&
                  _vod.playSources[_selectedRouteIndex].episodes.length > 1
              ? '播放$resumeLabel'
              : '立即播放');

    return Wrap(
      spacing: 12,
      runSpacing: 10,
      children: [
        FilledButton.icon(
          autofocus: true,
          onPressed: () {
            // The main button follows the selected route and the matched
            // current episode; resume position only applies on the exact
            // history route + episode.
            final resumeHere =
                hasResume &&
                onHistoryRoute &&
                _currentEpisodeIndex == _history!.episodeIndex;
            _openPlayer(
              routeIndex: _selectedRouteIndex,
              episodeIndex: _currentEpisodeIndex,
              positionMs: resumeHere ? _history!.positionMs : 0,
            );
          },
          icon: const Icon(Icons.play_arrow_rounded, size: 22),
          label: Text(primaryLabel),
        ),
        OutlinedButton.icon(
          onPressed: _toggleFavorite,
          icon: Icon(
            _isFavorite
                ? Icons.bookmark_rounded
                : Icons.bookmark_border_rounded,
            size: 18,
            color: _isFavorite ? CupoColors.gold : CupoColors.textPrimary,
          ),
          label: Text(_isFavorite ? '已收藏' : '收藏'),
        ),
        OutlinedButton.icon(
          onPressed: () {
            final kw = TitleCleaner.cleanTitle(_vod.title);
            Navigator.of(context).pop();
            widget.onSearchSameTitle?.call(kw);
          },
          icon: const Icon(Icons.search_rounded, size: 18),
          label: const Text('聚合搜索'),
        ),
        OutlinedButton.icon(
          onPressed: () => setState(() {
            _reversedOrder = !_reversedOrder;
            if (_vod.playSources.isNotEmpty) {
              _selectedChunkIndex = _chunkForEpisode(
                _currentEpisodeIndex,
                _vod.playSources[_selectedRouteIndex].episodes.length,
              );
            }
          }),
          icon: const Icon(Icons.swap_vert_rounded, size: 18),
          label: Text(_reversedOrder ? '正序' : '倒序'),
        ),
      ],
    );
  }

  Widget _buildRoutesAndEpisodes(PlaySource? activeSource) {
    if (_isLoadingDetail && _vod.playSources.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 28),
        child: Row(
          children: [
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                color: CupoColors.red,
              ),
            ),
            SizedBox(width: 12),
            Text(
              '正在加载片源线路并展开网盘分集...',
              style: TextStyle(color: CupoColors.textSecondary, fontSize: 13.5),
            ),
          ],
        ),
      );
    }

    if (_vod.playSources.isEmpty || activeSource == null) {
      final msg = _detailError.isNotEmpty
          ? _detailError
          : widget.onSearchSameTitle != null
          ? '当前站点未解析到可播放线路，点「聚合搜索同名」去全站聚合页换源播放。'
          : '当前站点未解析到可播放线路，已自动聚合搜索同名资源，点下面任意结果即可播放。';
      return Container(
        key: const ValueKey('detail_empty_error_card'),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: CupoColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: _detailError.isNotEmpty
                ? CupoColors.red.withValues(alpha: 0.45)
                : CupoColors.hairline,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  _detailError.isNotEmpty
                      ? Icons.error_outline_rounded
                      : Icons.info_outline_rounded,
                  color: _detailError.isNotEmpty
                      ? CupoColors.red
                      : CupoColors.textSecondary,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    msg,
                    style: const TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 13.5,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (_sameTitleSearching)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: Row(
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: CupoColors.red,
                      ),
                    ),
                    SizedBox(width: 10),
                    Text(
                      '正在全站聚合搜索同名资源…',
                      style: TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
            if (_sameTitleResults.isNotEmpty) ...[
              Text(
                _sameTitleShowAll
                    ? '同名资源（全部 ${_sameTitleResults.length} 条，含低相关 $_sameTitleHiddenCount 条）'
                    : '可播放同名资源（精确 $_sameTitleExactCount 条 · 高相关共 $_sameTitleHighCount 条'
                          '${_sameTitleHiddenCount > 0 ? ' · 已隐藏低相关 $_sameTitleHiddenCount 条' : ''}）',
                style: const TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (_buildSameTitleToggle() != null) ...[
                const SizedBox(height: 8),
                _buildSameTitleToggle()!,
              ],
              const SizedBox(height: 10),
              if (_sameTitleVisible.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(bottom: 12),
                  child: Text(
                    '暂未找到精确/高相关同名资源，可展开全部查看低相关结果。',
                    style: TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 13,
                    ),
                  ),
                ),
              for (final entry in _sameTitleVisible.take(50))
                Builder(
                  builder: (_) {
                    final item = entry.item;
                    final itemScore =
                        TitleCleaner.extractScore(item.score) ??
                        TitleCleaner.extractScore(item.remarks);
                    final itemRemark = TitleCleaner.cleanRemarks(item.remarks);
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: CupoFocusableBox(
                        onTap: () => _openSameTitleResult(item),
                        builder: (_, focused, hovered) => Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 11,
                          ),
                          decoration: BoxDecoration(
                            color: focused || hovered
                                ? CupoColors.surfaceElevated
                                : CupoColors.canvas,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: focused
                                  ? Colors.white
                                  : CupoColors.hairline,
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.play_circle_fill_rounded,
                                color: CupoColors.red,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  TitleCleaner.cleanTitle(item.title),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: CupoColors.textPrimary,
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                item.siteName,
                                style: const TextStyle(
                                  color: CupoColors.gold,
                                  fontSize: 12,
                                ),
                              ),
                              if (itemScore != null) ...[
                                const SizedBox(width: 8),
                                Text(
                                  '★ ${itemScore.toStringAsFixed(1)}',
                                  style: const TextStyle(
                                    color: CupoColors.gold,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                              if (itemRemark.isNotEmpty) ...[
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Text(
                                    itemRemark,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: CupoColors.textSecondary,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              if (_sameTitleVisible.length > 50)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    '仅显示前 50 条（共 ${_sameTitleVisible.length} 条），可用「聚合搜索」在聚合页查看全部。',
                    style: const TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                ),
              const SizedBox(height: 6),
            ] else if (_sameTitleDone && !_sameTitleSearching)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: Text(
                  '全站暂未搜到同名可播放资源，可重试加载。',
                  style: TextStyle(
                    color: CupoColors.textSecondary,
                    fontSize: 13,
                  ),
                ),
              ),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                if (widget.onSearchSameTitle != null)
                  CupoTvActionButton(
                    key: const ValueKey('detail_error_search_same_btn'),
                    variant: CupoTvActionButtonVariant.primary,
                    icon: Icons.search_rounded,
                    label: '聚合搜索同名',
                    ensureVisibleOnFocus: true,
                    onPressed: () {
                      final kw = TitleCleaner.cleanTitle(_vod.title);
                      Navigator.of(context).pop();
                      widget.onSearchSameTitle?.call(kw);
                    },
                  ),
                CupoTvActionButton(
                  key: const ValueKey('detail_error_retry_btn'),
                  variant: widget.onSearchSameTitle != null
                      ? CupoTvActionButtonVariant.secondary
                      : CupoTvActionButtonVariant.primary,
                  icon: Icons.refresh_rounded,
                  label: '重试加载',
                  ensureVisibleOnFocus: true,
                  onPressed: _loadMetadataAndDetail,
                ),
              ],
            ),
          ],
        ),
      );
    }

    final needsCloudAuth = _routeNeedsCloudBinding(activeSource);
    final total = activeSource.episodes.length;
    final routeLabels = EpisodeRouteLabels(activeSource);
    final useChunks = total > 24;
    final chunkCount = useChunks ? (total / _pageChunkSize).ceil() : 1;
    final safeChunk = _selectedChunkIndex.clamp(0, chunkCount - 1);
    final start = safeChunk * _pageChunkSize;
    final visibleCount = useChunks
        ? (total - start).clamp(0, _pageChunkSize)
        : total;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Route switcher pills
        Row(
          children: [
            const Text(
              '播放线路',
              style: TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (_isLoadingDetail) ...[
              const SizedBox(width: 10),
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: CupoColors.red,
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              for (var i = 0; i < _vod.playSources.length; i++) ...[
                if (i > 0) const SizedBox(width: 10),
                CupoFocusPill(
                  key: ValueKey('detail_route_$i'),
                  label: _buildRoutePillLabel(_vod.playSources[i]),
                  selected: i == _selectedRouteIndex,
                  autoSelectOnFocus: true,
                  onSelect: () => _switchRoute(i),
                ),
              ],
            ],
          ),
        ),

        const SizedBox(height: 8),
        Wrap(
          key: const ValueKey('detail_route_badges'),
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final badge in _routeBadges(activeSource))
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: CupoColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: CupoColors.hairline),
                ),
                child: Text(
                  badge,
                  style: const TextStyle(
                    color: CupoColors.gold,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: CupoColors.red.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: CupoColors.red.withValues(alpha: 0.5),
                ),
              ),
              child: Text(
                _currentEpisodeLabel,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),

        if (needsCloudAuth) ...[
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: CupoColors.gold.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: CupoColors.gold.withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                const Icon(Icons.cloud_outlined, color: CupoColors.gold),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _bindingPromptForRoute(activeSource),
                    style: const TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 13,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.onOpenCloudSettings?.call();
                  },
                  child: const Text('去扫码绑定'),
                ),
              ],
            ),
          ),
        ],

        if (useChunks) ...[
          const SizedBox(height: 14),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                for (var c = 0; c < chunkCount; c++) ...[
                  if (c > 0) const SizedBox(width: 8),
                  CupoFocusPill(
                    key: ValueKey('detail_chunk_$c'),
                    label:
                        '${c * _pageChunkSize + 1}-${((c + 1) * _pageChunkSize).clamp(1, total)}',
                    selected: c == safeChunk,
                    autoSelectOnFocus: true,
                    fontSize: 12,
                    borderRadius: 8,
                    selectedColor: CupoColors.surfaceElevated,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    onSelect: () {
                      setState(() => _selectedChunkIndex = c);
                    },
                  ),
                ],
                const SizedBox(width: 8),
                CupoFocusPill(
                  key: const ValueKey('detail_locate_current_episode'),
                  label: '定位当前集',
                  selected: false,
                  autoSelectOnFocus: false,
                  fontSize: 12,
                  borderRadius: 8,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  leading: const Icon(
                    Icons.my_location_rounded,
                    size: 13,
                    color: CupoColors.red,
                  ),
                  onSelect: () {
                    setState(() {
                      _selectedChunkIndex = _chunkForEpisode(
                        _currentEpisodeIndex,
                        total,
                      );
                    });
                  },
                ),
              ],
            ),
          ),
        ],

        const SizedBox(height: 14),
        Builder(
          builder: (_) {
            return EpisodeAdaptiveCollection(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: visibleCount,
              isLongTitleMode: routeLabels.hasLongNames,
              itemBuilder: (_, idx, layout) {
                final originalIndex = routeLabels.originalIndex(
                  start + idx,
                  _reversedOrder,
                );
                final isResumedEp =
                    _history != null &&
                    _history!.routeIndex == _selectedRouteIndex &&
                    _history!.episodeIndex == originalIndex;
                final isCurrentEp = originalIndex == _currentEpisodeIndex;
                final fullName = EpisodePickerHelper.fullTitle(
                  activeSource.episodes[originalIndex],
                );
                final displayLabel = routeLabels.labels[originalIndex];

                return EpisodeInteractiveTile(
                  key: ValueKey('detail_episode_tile_$originalIndex'),
                  fullTitle: fullName,
                  onTap: () {
                    setState(() => _currentEpisodeIndex = originalIndex);
                    _openPlayer(
                      routeIndex: _selectedRouteIndex,
                      episodeIndex: originalIndex,
                      positionMs: isResumedEp ? _history!.positionMs : 0,
                    );
                  },
                  builder: (_, focused, hovered) => AnimatedContainer(
                    duration: const Duration(milliseconds: 140),
                    constraints: const BoxConstraints(
                      minHeight: EpisodePickerHelper.minTileHeight,
                    ),
                    padding: EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: layout.isLongTitleMode ? 10 : 6,
                    ),
                    decoration: BoxDecoration(
                      color: isResumedEp || isCurrentEp
                          ? CupoColors.red.withValues(alpha: 0.22)
                          : (focused || hovered
                                ? CupoColors.surfaceElevated
                                : CupoColors.surface),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: focused
                            ? Colors.white
                            : (isResumedEp
                                  ? CupoColors.red
                                  : (hovered
                                        ? Colors.white.withValues(alpha: 0.35)
                                        : CupoColors.hairline)),
                        width: focused
                            ? (isResumedEp || isCurrentEp ? 2.4 : 2.0)
                            : (isResumedEp || isCurrentEp ? 1.3 : 1.0),
                      ),
                      boxShadow: focused
                          ? [
                              BoxShadow(
                                color: Colors.white.withValues(alpha: 0.20),
                                blurRadius: 10,
                              ),
                            ]
                          : const [],
                    ),
                    alignment: layout.isLongTitleMode
                        ? Alignment.centerLeft
                        : Alignment.center,
                    child: Align(
                      alignment: layout.isLongTitleMode
                          ? Alignment.centerLeft
                          : Alignment.center,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        mainAxisAlignment: layout.isLongTitleMode
                            ? MainAxisAlignment.start
                            : MainAxisAlignment.center,
                        children: [
                          if (isResumedEp || isCurrentEp) ...[
                            const Icon(
                              Icons.play_arrow_rounded,
                              size: 16,
                              color: CupoColors.red,
                            ),
                            const SizedBox(width: 4),
                          ],
                          if (layout.isLongTitleMode)
                            Expanded(
                              child: Text(
                                displayLabel,
                                softWrap: true,
                                maxLines: layout.maxLines,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.left,
                                style: TextStyle(
                                  color: isResumedEp || focused
                                      ? Colors.white
                                      : CupoColors.textPrimary,
                                  fontSize: 12.5,
                                  height: 1.35,
                                  fontWeight: isResumedEp || focused
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                ),
                              ),
                            )
                          else
                            Flexible(
                              child: Text(
                                displayLabel,
                                softWrap: false,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: isResumedEp || focused
                                      ? Colors.white
                                      : CupoColors.textPrimary,
                                  fontSize: 12.5,
                                  height: 1.25,
                                  fontWeight: isResumedEp || focused
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            );
          },
        ),
      ],
    );
  }

  /// Formats display string nicely.
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({
    required this.text,
    this.color = CupoColors.textPrimary,
    this.background = const Color(0x991C202B),
  });

  final String text;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: CupoColors.hairline),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
