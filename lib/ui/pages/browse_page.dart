import '../../core/utils/poster_url_sanitizer.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/media_meta.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/douban_discovery_engine.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/cupo_snackbar.dart';
import '../widgets/cinema_backdrop.dart';
import '../widgets/lan_push_qr_dialog.dart';
import '../widgets/multi_repo_switcher_dialog.dart';
import '../widgets/poster_card.dart';
import '../widgets/tv_focusable.dart';

/// Browse Cinema Wall: compact `CinemaBackdrop` synced to hovered/focused card,
/// category pill strip, deterministic 2D D-Pad multi-dimensional filter drawer,
/// adaptive multi-column poster grid, and automatic infinite scroll pagination.
class BrowsePage extends StatefulWidget {
  const BrowsePage({
    super.key,
    required this.sourceManager,
    required this.onOpenDetail,
    this.onOpenAggregate,
    this.onGoSettings,
    this.scrollController,
  });

  final SourceManager sourceManager;
  final ValueChanged<VodItem> onOpenDetail;

  /// Cover tap goes straight to the aggregate search page (MiraPlay flow);
  /// falls back to [onOpenDetail] when not wired (tests).
  final ValueChanged<VodItem>? onOpenAggregate;
  final VoidCallback? onGoSettings;
  final ScrollController? scrollController;

  @override
  State<BrowsePage> createState() => BrowsePageState();
}

class BrowsePageState extends State<BrowsePage>
    with SingleTickerProviderStateMixin {
  late final ScrollController _scrollController;
  final ScrollController _categoryScrollController = ScrollController();
  late final bool _ownsScrollController;

  final FocusNode _filterToggleNode = FocusNode(
    debugLabel: 'BrowseFilterToggle',
  );
  final FocusNode _filterResetNode = FocusNode(debugLabel: 'BrowseFilterReset');
  final FocusNode _filterApplyNode = FocusNode(debugLabel: 'BrowseFilterApply');
  final FocusNode _firstPosterNode = FocusNode(debugLabel: 'BrowseFirstPoster');
  final Map<String, FocusNode> _catNodes = {};
  final Map<String, List<FocusNode>> _filterRowNodes = {};

  /// v1.2.9 PageView single driver: page fraction drives cover
  /// pages, red capsule and the strip's slight shift together.
  final PageController _pageController = PageController();
  final ValueNotifier<double> _pageFraction = ValueNotifier<double>(0);
  bool _syncingPage = false;

  /// Coolapk-style paging (v1.2.4): neighbour category items are cached /
  /// prefetched so the incoming page slides in beside the current one
  /// (no black edge), and the red pill indicator interpolates between
  /// measured pill rects while the strip scrolls in sync.
  final Map<String, List<VodItem>> _categoryCache = {};
  final Set<String> _prefetching = {};
  final List<Timer> _prefetchTimers = [];
  final Map<String, GlobalKey> _catKeys = {};
  final GlobalKey _stripContentKey = GlobalKey();
  final Map<String, Rect> _pillRects = {};

  /// Actual browse-pane width (LayoutBuilder), not screen width:
  /// on wide layouts the side rail eats part of the screen, and
  /// using MediaQuery width left a gap / overshoot between panes.
  double _pageWidth = 0;
  double _stripLeftPad = 16;
  bool _pillMeasureScheduled = false;

  String _selectedTypeId = '';
  String _settledTypeId = '';
  String _lastSourceId = '';
  Timer? _settleTimer;
  Timer? _transientWindowTimer;
  bool _recentTransientSwitch = false;
  int _requestSeq = 0;
  int _filterSeq = 0;
  int _page = 1;
  bool _isLoading = false;
  bool _hasMore = true;
  bool _filterOpen = false;

  void toggleFilter() {
    _guardSettledCategoryBeforeFilter();
    if (_filterOpen) {
      setState(() => _filterOpen = false);
    } else {
      _openFilterDrawer(focusFirst: true);
    }
  }

  BrowseFilterSelection _filters = const BrowseFilterSelection();
  List<BrowseFilterGroup> _filterGroups = BrowseFilterSelection.defaultGroups;
  final List<VodItem> _items = [];
  final Map<String,String> _doubanRatings = {};
  final Set<String> _doubanPending = {};
  Future<void> _backfillDoubanRatings(List<VodItem> items) async {
    final targets = items.where((e) => e.score.trim().isEmpty && e.title.trim().isNotEmpty).take(30).toList();
    for (var i = 0; i < targets.length; i += 4) {
      await Future.wait(targets.skip(i).take(4).map((e) async {
        final key = '${e.title}|${e.year}';
        if (_doubanRatings.containsKey(key) || !_doubanPending.add(key)) return;
        try {
          final meta = await widget.sourceManager.mediaMetaService.fetchMeta(e.title, rawYear: e.year);
          final r = meta?.rating.toStringAsFixed(1) ?? '';
          if (r.isNotEmpty && r != '0' && r != '0.0' && mounted) {
            setState(() => _doubanRatings[key] = r);
          }
        } catch (_) {}
      }));
      if (!mounted) return;
    }
  }

  VodItem? _previewItem;
  String _previewCategoryId = '';
  MediaMeta? _previewMeta;
  String _lastMetaKey = '';

  @override
  void initState() {
    super.initState();
    _ownsScrollController = widget.scrollController == null;
    _scrollController = widget.scrollController ?? ScrollController();
    widget.sourceManager.addListener(_onManagerChanged);
    _pageController.addListener(_onPageScroll);
    _scrollController.addListener(_onScroll);
    _syncFilterRowNodes(_filterGroups);
    _syncSiteAndLoad();
  }

  @override
  void dispose() {
    _settleTimer?.cancel();
    for (final t in _prefetchTimers) {
      t.cancel();
    }
    _transientWindowTimer?.cancel();
    widget.sourceManager.removeListener(_onManagerChanged);
    _scrollController.removeListener(_onScroll);
    if (_ownsScrollController) {
      _scrollController.dispose();
    }
    _categoryScrollController.dispose();
    _pageController.removeListener(_onPageScroll);
    _pageController.dispose();
    _pageFraction.dispose();
    _filterToggleNode.dispose();
    _filterResetNode.dispose();
    _filterApplyNode.dispose();
    _firstPosterNode.dispose();
    for (final n in _catNodes.values) {
      n.dispose();
    }
    _catNodes.clear();
    for (final list in _filterRowNodes.values) {
      for (final n in list) {
        n.dispose();
      }
    }
    _filterRowNodes.clear();
    super.dispose();
  }

  GlobalKey _keyForCategory(String typeId) =>
      _catKeys.putIfAbsent(typeId, () => GlobalKey());

  void _schedulePillMeasure() {
    if (_pillMeasureScheduled) return;
    _pillMeasureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pillMeasureScheduled = false;
      if (!mounted) return;
      final stripBox =
          _stripContentKey.currentContext?.findRenderObject() as RenderBox?;
      if (stripBox == null || !stripBox.hasSize) return;
      final origin = stripBox.localToGlobal(Offset.zero);
      var changed = false;
      for (final cat in _categories) {
        final box =
            _catKeys[cat.typeId]?.currentContext?.findRenderObject()
                as RenderBox?;
        if (box == null || !box.hasSize) continue;
        final rect = (box.localToGlobal(Offset.zero) - origin) & box.size;
        final old = _pillRects[cat.typeId];
        if (old == null ||
            (old.left - rect.left).abs() > 0.5 ||
            (old.width - rect.width).abs() > 0.5) {
          _pillRects[cat.typeId] = rect;
          changed = true;
        }
      }
      if (changed && mounted) setState(() {});
    });
  }

  Rect? _indicatorRect(double page) {
    final categories = _categories;
    if (categories.isEmpty) return null;
    final lo = page.floor().clamp(0, categories.length - 1);
    final hi = page.ceil().clamp(0, categories.length - 1);
    final a = _pillRects[categories[lo].typeId];
    final b = _pillRects[categories[hi].typeId];
    if (a == null) return b;
    if (b == null || lo == hi) return a;
    return Rect.lerp(a, b, page - lo);
  }

  void _onPageScroll() {
    if (!_pageController.hasClients) return;
    final page = _pageController.page;
    if (page == null) return;
    _pageFraction.value = page;
    _revealIndicator(page);
  }

  /// v1.3.0: red capsule follows each pill exactly; the strip only
  /// scrolls when the capsule nears an edge, revealing later pills.
  /// (Before, the strip never scrolled during a swipe, so the
  /// capsule slid off-screen and looked fixed in the middle.)
  void _revealIndicator(double page, {bool animate = false}) {
    if (!_categoryScrollController.hasClients) return;
    final rect = _indicatorRect(page);
    if (rect == null) return;
    final pos = _categoryScrollController.position;
    const margin = 16.0;
    final left = rect.left + _stripLeftPad;
    final right = rect.right + _stripLeftPad;
    double? target;
    if (left - pos.pixels < margin) {
      target = left - margin;
    } else if (right - pos.pixels > pos.viewportDimension - margin) {
      target = right - pos.viewportDimension + margin;
    }
    if (target == null) return;
    target = target.clamp(0.0, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() < 0.5) return;
    if (animate) {
      _categoryScrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    } else {
      _categoryScrollController.jumpTo(target);
    }
  }

  void _onPageChanged(int index) {
    if (_syncingPage) return;
    final categories = _categories;
    if (index < 0 || index >= categories.length) return;
    _schedulePillMeasure();
    _prefetchNeighbours();
    if (categories[index].typeId != _selectedTypeId) {
      _selectCategory(categories[index].typeId);
    }
  }

  void _goCategory(int index) {
    final categories = _categories;
    if (index < 0 || index >= categories.length) return;
    _prefetchNeighbours();
    if (!_pageController.hasClients) {
      _selectCategory(categories[index].typeId);
      return;
    }
    // Select immediately (focus auto-select timing), page animates
    // to match; onPageChanged then no-ops for the same category.
    _selectCategory(categories[index].typeId);
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
    );
  }

  void _prefetchNeighbours() {
    // v1.2.7: prefetch every category's first page (neighbours
    // first, then the rest staggered) so tapping 热播剧集 etc. is
    // an instant cache hit instead of a network wait.
    final categories = _categories;
    final order = <int>[
      _categoryIndex - 1,
      _categoryIndex + 1,
      for (var i = 0; i < categories.length; i++) i,
    ];
    var delayMs = 0;
    for (final idx in order) {
      if (idx < 0 || idx >= categories.length) continue;
      final typeId = categories[idx].typeId;
      if (_categoryCache.containsKey(typeId) || !_prefetching.add(typeId)) {
        continue;
      }
      final sourceId = widget.sourceManager.activeSourceId;
      final delay = Duration(milliseconds: delayMs);
      delayMs += 350;
      _prefetchTimers.add(
        Timer(delay, () {
          if (!mounted ||
              widget.sourceManager.activeSourceId != sourceId ||
              _categoryCache.containsKey(typeId)) {
            _prefetching.remove(typeId);
            return;
          }
          widget.sourceManager
              .loadCategory(typeId, page: 1)
              .then((items) {
                if (items.isNotEmpty &&
                    widget.sourceManager.activeSourceId == sourceId) {
                  _categoryCache[typeId] = items; _backfillDoubanRatings(List<VodItem>.from(items));
                  if (mounted) setState(() {});
                }
              })
              .catchError((_) {})
              .whenComplete(() => _prefetching.remove(typeId));
        }),
      );
    }
  }

  FocusNode _nodeForCategory(String typeId) {
    return _catNodes.putIfAbsent(
      typeId,
      () => FocusNode(debugLabel: 'BrowseCat_$typeId'),
    );
  }

  void _syncFilterRowNodes(List<BrowseFilterGroup> groups) {
    final activeKeys = groups.map((g) => g.key).toSet();
    final staleKeys = _filterRowNodes.keys
        .where((k) => !activeKeys.contains(k))
        .toList();
    for (final k in staleKeys) {
      for (final n in _filterRowNodes.remove(k) ?? const <FocusNode>[]) {
        n.dispose();
      }
    }
    for (final g in groups) {
      final list = _filterRowNodes.putIfAbsent(g.key, () => []);
      while (list.length < g.options.length) {
        final idx = list.length;
        list.add(FocusNode(debugLabel: 'BrowseFilter_${g.key}_$idx'));
      }
      while (list.length > g.options.length) {
        list.removeLast().dispose();
      }
    }
  }

  /// Tab categories: 筛选-named categories （电影筛选/电视筛选） are
  /// dropped — the top-right 筛选 button is the single filter entry
  /// (v1.3.5, no duplicate filter in the tab strip).
  List<VodCategory> get _categories => [
        for (final c in widget.sourceManager.homeData.categories)
          if (!c.typeName.contains('筛选')) c,
      ];

  bool get _isDoubanSite => DoubanDiscoveryEngine.isDoubanSiteKey(
    widget.sourceManager.activeSite?.key ?? '',
  );

  List<BrowseFilterGroup> _composeFilterGroups(
    List<BrowseFilterGroup> baseGroups,
  ) {
    final cleaned = baseGroups.where((g) => g.key != 'channel').toList();
    if (_isDoubanSite) {
      return [BrowseFilterSelection.doubanChannelGroup, ...cleaned];
    }
    final categories = _categories;
    if (categories.isEmpty) return cleaned;
    return [
      BrowseFilterGroup(
        key: 'channel',
        label: '频道',
        options: [
          for (final c in categories)
            BrowseFilterOption(label: c.typeName, value: c.typeId),
        ],
      ),
      ...cleaned,
    ];
  }

  String _selectedValueForGroup(String key) {
    if (key == 'channel' && !_isDoubanSite) {
      return _selectedTypeId;
    }
    return _filters.valueForKey(key);
  }

  bool get _isCurrentFilterCategory {
    final cat = _categories
        .where((c) => c.typeId == _selectedTypeId)
        .firstOrNull;
    return cat?.typeName.contains('筛选') ?? false;
  }

  /// Called by `CupoShell._handleBackAction` so pressing Android TV Back while
  /// the filter drawer is open closes the drawer and drops focus straight onto
  /// the 1st poster card instead of popping to Home or the side rail.
  bool handleBackPressed() {
    if (!mounted || !_filterOpen) return false;
    _closeFilterAndFocusPoster();
    return true;
  }

  void _closeFilterAndFocusPoster() {
    setState(() => _filterOpen = false);
    if (_items.isNotEmpty) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _items.isNotEmpty) {
          _firstPosterNode.requestFocus();
        }
      });
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          (_catNodes[_selectedTypeId] ?? _filterToggleNode).requestFocus();
        }
      });
    }
  }

  void _cancelPageAnimationToSelected() {
    if (!_pageController.hasClients) return;
    _syncingPage = true;
    _pageController.jumpToPage(_categoryIndex);
    _syncingPage = false;
    _pageFraction.value = _categoryIndex.toDouble();
  }

  void _markCurrentCategorySettled() {
    _cancelPageAnimationToSelected();
    _settleTimer?.cancel();
    _transientWindowTimer?.cancel();
    _recentTransientSwitch = false;
    if (_selectedTypeId.isNotEmpty) {
      _settledTypeId = _selectedTypeId;
    }
  }

  void _guardSettledCategoryBeforeFilter() {
    _settleTimer?.cancel();
    if (_settledTypeId.isNotEmpty &&
        _selectedTypeId != _settledTypeId &&
        _recentTransientSwitch) {
      _recentTransientSwitch = false;
      _transientWindowTimer?.cancel();
      _selectCategory(_settledTypeId, settledImmediately: true);
    } else {
      _markCurrentCategorySettled();
    }
  }

  void _openFilterDrawer({bool focusFirst = true, int focusRow = 0}) {
    _guardSettledCategoryBeforeFilter();
    setState(() => _filterOpen = true);
    if (focusFirst) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _filterOpen) {
          _focusFilterRow(focusRow);
        }
      });
    }
  }

  void _focusFilterRow(int rowIndex, {int preferredColumn = -1}) {
    if (_filterGroups.isEmpty) return;
    final clampedRow = rowIndex.clamp(0, _filterGroups.length - 1);
    final group = _filterGroups[clampedRow];
    final nodes = _filterRowNodes[group.key];
    if (nodes == null || nodes.isEmpty) return;

    final selectedVal = _selectedValueForGroup(group.key);
    final selectedIdx = group.options.indexWhere((o) => o.value == selectedVal);
    var targetIdx = selectedIdx >= 0 ? selectedIdx : 0;
    if (selectedIdx <= 0 && preferredColumn >= 0) {
      targetIdx = preferredColumn.clamp(0, nodes.length - 1);
    }
    targetIdx = targetIdx.clamp(0, nodes.length - 1);
    CupoFocusNavigationTracker.markDirectionalNavigation();
    nodes[targetIdx].requestFocus();
  }

  void _focusTopCategoryBar() {
    CupoFocusNavigationTracker.markDirectionalNavigation();
    final target = _catNodes[_selectedTypeId] ?? _filterToggleNode;
    target.requestFocus();
  }

  void _focusFirstPoster() {
    if (_items.isEmpty) return;
    CupoFocusNavigationTracker.markDirectionalNavigation();
    _firstPosterNode.requestFocus();
  }

  KeyEventResult _handleTopBarKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      if (node != _filterToggleNode) {
        _markCurrentCategorySettled();
      }
      CupoFocusNavigationTracker.markDirectionalNavigation();
      if (_filterOpen && _filterGroups.isNotEmpty) {
        _focusFilterRow(0);
        return KeyEventResult.handled;
      }
      if (_items.isNotEmpty) {
        _firstPosterNode.requestFocus();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleFilterPillKeyEvent(
    int rowIndex,
    int colIndex,
    KeyEvent event,
  ) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      if (rowIndex + 1 < _filterGroups.length) {
        _focusFilterRow(rowIndex + 1, preferredColumn: colIndex);
      } else {
        _filterApplyNode.requestFocus();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      if (rowIndex > 0) {
        _focusFilterRow(rowIndex - 1, preferredColumn: colIndex);
      } else {
        _focusTopCategoryBar();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack) {
      _closeFilterAndFocusPoster();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleActionBarKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowUp) {
      if (_filterGroups.isNotEmpty) {
        _focusFilterRow(_filterGroups.length - 1);
      } else {
        _focusTopCategoryBar();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      if (_items.isNotEmpty) {
        _focusFirstPoster();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft &&
        node == _filterApplyNode &&
        !_filters.isEmpty) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      _filterResetNode.requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight && node == _filterResetNode) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      _filterApplyNode.requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack) {
      _closeFilterAndFocusPoster();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool _visible = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasVisible = _visible;
    _visible = TickerMode.valuesOf(context).enabled;
    if (_visible && !wasVisible) {
      _onManagerChanged();
      _maybeRetryHome();
    }
  }

  String _homeRetrySourceId = '';

  void _onManagerChanged() {
    if (!mounted || !_visible) return;
    final activeKey = widget.sourceManager.activeSourceId;
    if (activeKey != _lastSourceId) {
      _syncSiteAndLoad();
    } else if (_selectedTypeId.isEmpty &&
        _categories.isNotEmpty) {
      _syncSiteAndLoad();
    } else {
      _maybeRetryHome();
      setState(() {});
    }
  }

  /// Self-heal (v1.3.9): home data empty, not loading, no error yet
  /// for this source — e.g. a subscription switch reset home
  /// without reloading. Kick one load per source; the loadHome
  /// notify then re-enters _onManagerChanged with categories.
  void _maybeRetryHome() {
    final m = widget.sourceManager;
    final activeKey = m.activeSourceId;
    if (_categories.isEmpty &&
        m.sites.isNotEmpty &&
        !DoubanDiscoveryEngine.isDoubanSiteKey(m.activeSite?.key ?? '') &&
        m.homeData.isEmpty &&
        !m.isLoadingHome &&
        m.homeError.isEmpty &&
        _homeRetrySourceId != activeKey) {
      _homeRetrySourceId = activeKey;
      m.loadHome(forceRefresh: true);
    }
  }

  void _syncSiteAndLoad() {
    _syncingPage = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncingPage = false;
      if (mounted && _pageController.hasClients) {
        _pageController.jumpToPage(_categoryIndex);
        _pageFraction.value = _categoryIndex.toDouble();
      }
    });
    _categoryCache.clear();
    _pillRects.clear();
    _lastSourceId = widget.sourceManager.activeSourceId;
    _filterSeq++;
    _filters = const BrowseFilterSelection();
    _filterOpen = false;
    _previewItem = null;
    _previewCategoryId = '';
    _previewMeta = null;
    _lastMetaKey = '';
    _settleTimer?.cancel();
    _transientWindowTimer?.cancel();
    _recentTransientSwitch = false;
    final categories = _categories;
    if (categories.isNotEmpty) {
      _settledTypeId = categories.first.typeId;
      _selectCategory(categories.first.typeId, settledImmediately: true);
    } else {
      _requestSeq++;
      final composed = _composeFilterGroups(
        BrowseFilterSelection.defaultGroups,
      );
      setState(() {
        _selectedTypeId = '';
        _settledTypeId = '';
        _isLoading = false;
        _hasMore = false;
        _filterGroups = composed;
        _syncFilterRowNodes(composed);
        _items
          ..clear()
          ..addAll(widget.sourceManager.homeData.items);
        if (_items.isNotEmpty) _updatePreview(_items.first, notify: false);
      });
    }
  }

  /// Horizontal swipe on the poster wall switches category
  /// （热播电影/剧集/综艺…): content follows the finger, capsule strip
  /// scrolls in sync, release past threshold slides old content out
  /// and new content in from the opposite side (v1.2.0; previously
  /// drag-end velocity only, content swapped instantly).
  int get _categoryIndex {
    final categories = _categories;
    final i = categories.indexWhere((c) => c.typeId == _selectedTypeId);
    return i < 0 ? 0 : i;
  }

  Future<void> _selectCategory(
    String typeId, {
    bool settledImmediately = false,
    bool openFilterByDefault = true,
  }) async {
    _requestSeq++;
    _settleTimer?.cancel();
    // Keep PageView in sync for non-swipe selection paths.
    final cats = _categories;
    final idx = cats.indexWhere((c) => c.typeId == typeId);
    if (idx >= 0 && _pageController.hasClients) {
      final cur = _pageController.page?.round() ?? 0;
      if (cur != idx) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _pageController.hasClients) {
            _syncingPage = true;
            _pageController.jumpToPage(idx);
            _syncingPage = false;
            _pageFraction.value = idx.toDouble();
          }
        });
      }
    }
    _transientWindowTimer?.cancel();
    final matchedCat = _categories
        .where((c) => c.typeId == typeId)
        .firstOrNull;
    final openByDefault =
        openFilterByDefault && (matchedCat?.typeName.contains('筛选') ?? false);
    if (settledImmediately || _settledTypeId.isEmpty) {
      _settledTypeId = typeId;
      _recentTransientSwitch = false;
    } else {
      _recentTransientSwitch = true;
      _settleTimer = Timer(const Duration(milliseconds: 900), () {
        if (!mounted ||
            _selectedTypeId != typeId ||
            _filterToggleNode.hasFocus) {
          return;
        }
        _settledTypeId = typeId;
      });
      _transientWindowTimer = Timer(const Duration(milliseconds: 1200), () {
        if (mounted) _recentTransientSwitch = false;
      });
    }
    if (_scrollController.hasClients && _scrollController.offset != 0) {
      _scrollController.jumpTo(0);
    }
    final initialGroups = _composeFilterGroups(
      BrowseFilterSelection.defaultGroups,
    );
    setState(() {
      _selectedTypeId = typeId;
      _page = 1;
      _isLoading = false;
      _hasMore = true;
      _filters = const BrowseFilterSelection();
      _filterOpen = openByDefault;
      _filterGroups = initialGroups;
      _syncFilterRowNodes(initialGroups);
      // v1.2.7: keep the previous wall visible while an uncached
      // category loads instead of blanking it (felt like a hang).
      if (_categoryCache.containsKey(typeId)) _items.clear();
      // Seed first category with home snapshot items so the wall is
      // never blank while/if the category fetch fails.
      final home = widget.sourceManager.homeData;
      final cached = _categoryCache[typeId];
      if (cached != null && cached.isNotEmpty) {
        _items.addAll(cached); _precachePosters(_items); _backfillDoubanRatings(List<VodItem>.from(cached));
        if (_items.isNotEmpty) _updatePreview(_items.first, notify: false);
      } else if (_categories.isNotEmpty && _categories.first.typeId == typeId) {
        _items.addAll(home.items); _precachePosters(_items); _backfillDoubanRatings(List<VodItem>.from(home.items));
        if (_items.isNotEmpty) _updatePreview(_items.first, notify: false);
      }
    });
    if (matchedCat != null) {
      _loadFiltersForCategory(matchedCat);
    }
    // Cache hit: switch is instant, no network round-trip.
    if (_categoryCache[typeId]?.isNotEmpty ?? false) {
      _prefetchNeighbours();
      return;
    }
    await _loadNextPage(replaceExisting: true);
  }

  Future<void> _loadFiltersForCategory(
    VodCategory category, {
    bool preserveCompatibleFilters = false,
  }) async {
    final seq = ++_filterSeq;
    try {
      final groups = await widget.sourceManager.loadCategoryFilters(category);
      if (!mounted || seq != _filterSeq || _selectedTypeId != category.typeId) {
        return;
      }
      final nextGroups = _composeFilterGroups(
        groups.isNotEmpty ? groups : BrowseFilterSelection.defaultGroups,
      );
      var nextFilters = _filters;
      if (preserveCompatibleFilters && !_filters.isEmpty) {
        for (final key in const ['by', 'class', 'area', 'year']) {
          final currentVal = nextFilters.valueForKey(key);
          if (currentVal.isEmpty) continue;
          final group = nextGroups.where((g) => g.key == key).firstOrNull;
          final compatible =
              group?.options.any((o) => o.value == currentVal) ?? false;
          if (!compatible) {
            nextFilters = nextFilters.withKeyValue(key, '');
          }
        }
      }
      setState(() {
        _filters = nextFilters;
        _filterGroups = nextGroups;
        _syncFilterRowNodes(nextGroups);
      });
    } catch (_) {}
  }

  Future<void> _switchChannelFromFilterDrawer(String typeId) async {
    final matchedCat = _categories
        .where((c) => c.typeId == typeId)
        .firstOrNull;
    if (matchedCat == null) return;
    _settleTimer?.cancel();
    _transientWindowTimer?.cancel();
    _recentTransientSwitch = false;
    final request = ++_requestSeq;
    setState(() {
      _selectedTypeId = typeId;
      _settledTypeId = typeId;
      _page = 1;
      _isLoading = false;
      _hasMore = true;
    });
    _cancelPageAnimationToSelected();
    await _loadFiltersForCategory(matchedCat, preserveCompatibleFilters: true);
    if (!mounted || request != _requestSeq) return;
    await _loadNextPage(replaceExisting: true);
  }

  void _applyFilterValue(String key, String value) {
    if (key == 'channel' && !_isDoubanSite) {
      if (value == _selectedTypeId) {
        _closeFilterAndFocusPoster();
        return;
      }
      _switchChannelFromFilterDrawer(value);
      return;
    }
    final current = _filters.valueForKey(key);
    // Re-activating an already selected non-empty option confirms filters,
    // collapses the drawer, and moves focus straight to the first poster!
    if (value.isNotEmpty && current == value) {
      _closeFilterAndFocusPoster();
      return;
    }
    final nextFilters = _filters.withKeyValue(key, value);
    _requestSeq++;
    setState(() {
      _filters = nextFilters;
      _page = 1;
      _isLoading = false;
      _hasMore = true;
    });
    _loadNextPage(replaceExisting: true);
  }

  void _resetFilters() {
    if (_filters.isEmpty) return;
    _requestSeq++;
    setState(() {
      _filters = const BrowseFilterSelection();
      _page = 1;
      _isLoading = false;
      _hasMore = true;
    });
    _loadNextPage(replaceExisting: true);
  }

  Future<void> _loadNextPage({bool replaceExisting = false}) async {
    if ((_isLoading && !replaceExisting) ||
        !_hasMore ||
        _selectedTypeId.isEmpty) {
      return;
    }
    final seq = _requestSeq;
    setState(() => _isLoading = true);
    try {
      final fetched = await widget.sourceManager.loadCategory(
        _selectedTypeId,
        page: _page,
        filters: _filters.isEmpty ? null : _filters,
      );
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        if (replaceExisting) {
          _items.clear();
        }
        if (fetched.isEmpty) {
          if (replaceExisting) _previewItem = null;
          _hasMore = false;
        } else {
          final indexById = {
            for (var i = 0; i < _items.length; i++) _items[i].id: i,
          };
          for (final item in fetched) {
            final idx = indexById[item.id];
            if (idx != null) {
              _items[idx] = item;
            } else {
              indexById[item.id] = _items.length;
              _items.add(item);
            }
          }
          _page++;
          if (_filters.isEmpty) {
            _categoryCache[_selectedTypeId] = List.of(_items); _backfillDoubanRatings(List<VodItem>.from(List.of(_items)));
            _prefetchNeighbours();
          }
          if (_items.isNotEmpty &&
              (replaceExisting ||
                  _previewItem == null ||
                  _previewCategoryId != _selectedTypeId)) {
            _previewCategoryId = _selectedTypeId;
            _updatePreview(_items.first, notify: false);
          }
        }
      });
    } catch (_) {
      if (mounted && seq == _requestSeq) setState(() => _hasMore = false);
    } finally {
      if (mounted && seq == _requestSeq) setState(() => _isLoading = false);
    }
  }

  Future<void> _showMultiRepoSwitcher() async {
    final msg = await showMultiRepoSwitcherDialog(
      context,
      sourceManager: widget.sourceManager,
    );
    if (!mounted || msg == null || msg.isEmpty) return;
    showCupoSnackBar(context, msg);
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 420) {
      _loadNextPage();
    }
  }

  void _updatePreview(VodItem item, {bool notify = true}) {
    _previewItem = item;
    final key = '${item.title}|${item.year}';
    if (key != _lastMetaKey) {
      _lastMetaKey = key;
      _previewMeta = null;
      widget.sourceManager.mediaMetaService
          .fetchMeta(item.title, rawYear: item.year)
          .then((meta) {
            if (!mounted || _lastMetaKey != key) return;
            setState(() => _previewMeta = meta);
          })
          .catchError((_) {});
    }
    if (notify && mounted) setState(() {});
  }

  String _buildFilterSummary() {
    final catName =
        _categories
            .where((c) => c.typeId == _selectedTypeId)
            .map((c) => c.typeName)
            .firstOrNull ??
        '首页';
    if (_filters.isEmpty) {
      return '当前范围：$catName · 条件：全部（再次确认已选项或按「完成筛选」去选片）';
    }
    final labels = <String>[];
    for (final g in _filterGroups) {
      if (g.key == 'channel' && !_isDoubanSite) continue;
      final val = _filters.valueForKey(g.key);
      if (val.isEmpty) continue;
      final opt = g.options.where((o) => o.value == val).firstOrNull;
      labels.add(opt?.label ?? val);
    }
    return '当前范围：$catName · 已选 ${_filters.activeCount} 项：${labels.join(' · ')}';
  }

  /// Snapshot page for non-selected categories inside PageView:
  /// solid opaque, clipped by PageView viewport, zero overlap.
  Widget _buildSnapshotPane(VodCategory cat) {
    final width = _pageWidth > 0
        ? _pageWidth
        : MediaQuery.sizeOf(context).width;
    final isWide = CupoBreakpoints.isWide(context);
    final topInset = MediaQuery.paddingOf(context).top;
    final leftPad = isWide ? 32.0 : 16.0;
    final columns = isWide ? (width >= 1240 ? 6 : 5) : 3;
    final items = _categoryCache[cat.typeId] ?? const <VodItem>[];
    return ClipRect(
      key: ValueKey('browse_snapshot_clip_${cat.typeId}'),
      child: ExcludeFocus(
        child: IgnorePointer(
          child: RepaintBoundary(
            child: ColoredBox(
              key: ValueKey('browse_snapshot_opaque_${cat.typeId}'),
              color: CupoColors.canvas,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 4),
                  if (items.isNotEmpty)
                    CinemaBackdrop(
                      title: items.first.title,
                      posterUrl: items.first.posterUrl,
                      height: (isWide ? 245.0 : 210.0) + topInset,
                      compact: true,
                      overlay: Padding(
                        padding: EdgeInsets.fromLTRB(
                          leftPad,
                          18 + topInset,
                          leftPad,
                          18,
                        ),
                        child: Align(
                          alignment: Alignment.bottomLeft,
                          child: Text(
                            TitleCleaner.cleanTitle(items.first.title),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: CupoColors.textPrimary,
                              fontSize: isWide ? 24 : 18,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ),
                    )
                  else
                    Container(
                      height: (isWide ? 245.0 : 210.0) + topInset,
                      color: CupoColors.surface,
                      alignment: Alignment.bottomLeft,
                      padding: EdgeInsets.fromLTRB(leftPad, 0, leftPad, 18),
                      child: Text(
                        cat.typeName,
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  Expanded(
                    child: GridView.builder(
                      physics: const NeverScrollableScrollPhysics(),
                      padding: EdgeInsets.fromLTRB(leftPad, 8, leftPad, 32),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: columns,
                        mainAxisSpacing: 18,
                        crossAxisSpacing: isWide ? 16 : 12,
                        childAspectRatio: 0.50,
                      ),
                      itemCount: items.isEmpty ? columns * 2 : items.length,
                      itemBuilder: (_, idx) => items.isEmpty
                          ? DecoratedBox(
                              decoration: BoxDecoration(
                                color: CupoColors.surface,
                                borderRadius: BorderRadius.circular(12),
                              ),
                            )
                          : PosterCard(
                              title: items[idx].title,
                              posterUrl: items[idx].posterUrl,
                              remarks: items[idx].remarks,
                              score: items[idx].score.trim().isNotEmpty ? items[idx].score : (_doubanRatings['${items[idx].title}|${items[idx].year}'] ?? ''),
                              playSources: items[idx].playSources,
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _precachePosters(List<dynamic> items) { if (!mounted) return; for (final item in items.take(36)) { final url = (item.posterUrl as String? ?? '').trim(); if (url.isEmpty) continue; precacheImage(CachedNetworkImageProvider(PosterUrlSanitizer.sanitize(url)), context, onError: (_, _) {}); } }

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final viewPadding = MediaQuery.paddingOf(context);
    final topInset = viewPadding.top;
    final rightInset = viewPadding.right;
    final bottomInset = viewPadding.bottom;
    final leftPad = isWide ? 32.0 : 16.0;
    _stripLeftPad = leftPad;
    final rightPad = (isWide ? 32.0 : 16.0) + rightInset;
    final categories = _categories;
    final preview = _previewItem ?? (_items.isNotEmpty ? _items.first : null);
    final columns = isWide
        ? (MediaQuery.sizeOf(context).width >= 1240 ? 6 : 5)
        : 3;

    // Tighten hero backdrop height when the filter drawer is open so at least
    // an entire row of live-updated posters remains visible simultaneously!
    final heroHeight =
        (_filterOpen ? (isWide ? 116.0 : 100.0) : (isWide ? 245.0 : 210.0)) +
        topInset;

    _schedulePillMeasure();
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth.isFinite && constraints.maxWidth > 0) {
          _pageWidth = constraints.maxWidth;
        }
        return Column(
          children: [
            if (widget.sourceManager.sites.isEmpty)
              Padding(
                padding: EdgeInsets.fromLTRB(
                  leftPad,
                  12 + topInset,
                  rightPad,
                  4,
                ),
                child: Container(
                  key: const ValueKey('home_zero_source_banner'),
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: CupoColors.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: CupoColors.hairline),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const OnlyBrandMark(logoSize: 56, fontSize: 30),
                      const SizedBox(height: 12),
                      const Text(
                        '尚未导入站源（0 内置源）',
                        style: TextStyle(
                          color: CupoColors.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        '下方豆瓣发现可先浏览；导入猫源后点封面即可全站聚合播放。手机扫码 10 秒即可推送订阅。',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 13.5,
                          height: 1.5,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        children: [
                          FilledButton.icon(
                            key: const ValueKey('home_onboarding_lan_push_btn'),
                            onPressed: () => showLanPushQrDialog(
                              context,
                              sourceManager: widget.sourceManager,
                              title: '手机扫码导源',
                              readyHint: '手机连同一 Wi-Fi 扫码，即可推送猫源订阅或整包',
                              onPushApplied: (_, _) {},
                            ),
                            icon: const Icon(Icons.qr_code_2_rounded, size: 19),
                            label: const Text('手机扫码导源'),
                          ),
                          if (widget.onGoSettings != null)
                            OutlinedButton.icon(
                              onPressed: widget.onGoSettings,
                              icon: const Icon(
                                Icons.settings_rounded,
                                size: 18,
                              ),
                              label: const Text('去设置导入'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            if (categories.isNotEmpty)
              SizedBox(
                key: const ValueKey('browse_category_strip'),
                child: ValueListenableBuilder<double>(
                  valueListenable: _pageFraction,
                  builder: (_, page, _) => Padding(
                      padding: EdgeInsets.only(
                        top: preview == null ? topInset : 0,
                      ),
                      child: SizedBox(
                        height: 56,
                        child: Row(
                          children: [
                            Expanded(
                              child: SingleChildScrollView(
                                controller: _categoryScrollController,
                                scrollDirection: Axis.horizontal,
                                padding: EdgeInsets.fromLTRB(leftPad, 9, 16, 9),
                                child: Stack(
                                  key: _stripContentKey,
                                  children: [
                                    // Uniform unselected fill for EVERY
                                    // category pill (热门电影 included):
                                    // same surface + hairline behind the
                                    // red capsule, so no pill looks a
                                    // different colour from the rest and
                                    // the capsule still slides over it
                                    // mid-swipe instead of under it.
                                    for (final cat in categories)
                                      if (_pillRects[cat.typeId] != null)
                                        Positioned.fromRect(
                                          rect: _pillRects[cat.typeId]!,
                                          child: DecoratedBox(
                                            key: ValueKey(
                                              'browse_category_unselected_bg_${cat.typeId}',
                                            ),
                                            decoration: BoxDecoration(
                                              color: CupoColors.surface,
                                              borderRadius:
                                                  const BorderRadius.all(
                                                    Radius.circular(12),
                                                  ),
                                              border: Border.all(
                                                color: CupoColors.hairline,
                                              ),
                                            ),
                                          ),
                                        ),
                                    if (_indicatorRect(page) != null)
                                      Positioned.fromRect(
                                        rect: _indicatorRect(page)!,
                                        child: const DecoratedBox(
                                          key: ValueKey(
                                            'browse_category_indicator',
                                          ),
                                          decoration: BoxDecoration(
                                            color: CupoColors.red,
                                            borderRadius: BorderRadius.all(
                                              Radius.circular(12),
                                            ),
                                          ),
                                        ),
                                      ),
                                    Row(
                                      children: [
                                        for (
                                          var idx = 0;
                                          idx < categories.length;
                                          idx++
                                        ) ...[
                                          if (idx > 0)
                                            const SizedBox(width: 10),
                                          Builder(
                                            builder: (_) {
                                              final cat = categories[idx];
                                              final selected =
                                                  cat.typeId == _selectedTypeId;
                                              return KeyedSubtree(
                                                key: _keyForCategory(
                                                  cat.typeId,
                                                ),
                                                child: CupoFocusPill(
                                                  key: ValueKey(
                                                    'browse_cat_${cat.typeId}',
                                                  ),
                                                  focusNode: _nodeForCategory(
                                                    cat.typeId,
                                                  ),
                                                  label: cat.typeName,
                                                  selected: selected,
                                                  autoSelectOnFocus: true,
                                                  autoSelectDelay:
                                                      const Duration(
                                                        milliseconds: 280,
                                                      ),
                                                  onKeyEvent:
                                                      _handleTopBarKeyEvent,
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 15,
                                                        vertical: 8,
                                                      ),
                                                  // Indicator behind provides the
                                                  // red fill; pills stay transparent
                                                  // in EVERY state so it can slide
                                                  // underneath. Focused/hovered
                                                  // must also be transparent: the
                                                  // outgoing pill keeps focus, and
                                                  // its opaque dark fill covered
                                                  // the capsule mid-swipe.
                                                  selectedColor:
                                                      Colors.transparent,
                                                  backgroundColor:
                                                      Colors.transparent,
                                                  focusedBackgroundColor:
                                                      Colors.transparent,
                                                  onSelect: () {
                                                    if (cat.typeId ==
                                                        _selectedTypeId) {
                                                      _markCurrentCategorySettled();
                                                      if (_filterOpen) {
                                                        _focusFilterRow(0);
                                                      } else {
                                                        _openFilterDrawer(
                                                          focusFirst: true,
                                                        );
                                                      }
                                                    } else {
                                                      _goCategory(idx);
                                                    }
                                                  },
                                                ),
                                              );
                                            },
                                          ),
                                        ],
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            if (widget.sourceManager.isMultiRepo)
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: CupoFocusPill(
                                  key: const ValueKey(
                                    'browse_quick_switch_repo_btn',
                                  ),
                                  label: '换仓',
                                  selected: false,
                                  autoSelectOnFocus: false,
                                  onKeyEvent: _handleTopBarKeyEvent,
                                  leading: const Icon(
                                    Icons.layers_rounded,
                                    size: 14,
                                    color: CupoColors.gold,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 11,
                                    vertical: 8,
                                  ),
                                  onSelect: _showMultiRepoSwitcher,
                                ),
                              ),
                            // v1.3.7: single filter entry. On mobile the
                            // shell top bar already has 筛选 at top-right;
                            // this strip pill only shows on wide layouts
                            // where there is no mobile top bar.
                            if (CupoBreakpoints.isWide(context)) ...[
                              const SizedBox(width: 4),
                              Padding(
                                padding: EdgeInsets.only(right: rightPad),
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: CupoColors.canvas,
                                    borderRadius: BorderRadius.circular(999),
                                    boxShadow: const [
                                      BoxShadow(
                                        color: CupoColors.canvas,
                                        blurRadius: 8,
                                        spreadRadius: 4,
                                      ),
                                    ],
                                  ),
                                  child: CupoFocusPill(
                                    key: const ValueKey('browse_filter_toggle'),
                                    focusNode: _filterToggleNode,
                                    label: _filters.isEmpty
                                        ? '筛选'
                                        : '筛选 · ${_filters.activeCount}',
                                    selected: _filterOpen || !_filters.isEmpty,
                                    autoSelectOnFocus: false,
                                    onFocusChange: (focused) {
                                      if (focused) {
                                        _guardSettledCategoryBeforeFilter();
                                      }
                                    },
                                    onKeyEvent: _handleTopBarKeyEvent,
                                    leading: Icon(
                                      _filterOpen
                                          ? Icons.filter_alt_rounded
                                          : Icons.tune_rounded,
                                      size: 15,
                                      color: (_filterOpen || !_filters.isEmpty)
                                          ? Colors.white
                                          : CupoColors.textSecondary,
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 13,
                                      vertical: 8,
                                    ),
                                    onSelect: () {
                                      _guardSettledCategoryBeforeFilter();
                                      if (_filterOpen) {
                                        setState(() => _filterOpen = false);
                                      } else {
                                        _openFilterDrawer(focusFirst: true);
                                      }
                                    },
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                ),
              ),
            Expanded(
              child: PageView.builder(
                key: const ValueKey('browse_page_view'),
                controller: _pageController,
                itemCount: categories.isEmpty ? 1 : categories.length,
                onPageChanged: _onPageChanged,
                itemBuilder: (_, index) {
                  if (categories.isNotEmpty &&
                      categories[index].typeId != _selectedTypeId) {
                    return _buildSnapshotPane(categories[index]);
                  }
                  return ClipRect(
                    key: const ValueKey('browse_current_clip'),
                    child: ColoredBox(
                      key: const ValueKey('browse_current_opaque'),
                      color: CupoColors.canvas,
                      child: RepaintBoundary(
                        child: CustomScrollView(scrollCacheExtent: const ScrollCacheExtent.pixels(1600),
                          key: const PageStorageKey('cupo_browse_scroll'),
                          controller: _scrollController,
                          slivers: [
                            // Multi-dimensional collapsible filter drawer (频道 / 排序 / 类型 / 地区 / 年份)
                            // Uses non-lazy SingleChildScrollView + Row so every FocusNode stays
                            // mounted and 2D DPAD transitions never jump over or trap focus!
                            if (categories.isNotEmpty && _filterOpen)
                              SliverToBoxAdapter(
                                key: const ValueKey('browse_filter_drawer'),
                                child: Container(
                                  margin: EdgeInsets.fromLTRB(
                                    leftPad,
                                    2,
                                    rightPad,
                                    6,
                                  ),
                                  padding: const EdgeInsets.fromLTRB(
                                    12,
                                    6,
                                    12,
                                    6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: CupoColors.surface,
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: CupoColors.hairline,
                                    ),
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      for (
                                        var r = 0;
                                        r < _filterGroups.length;
                                        r++
                                      ) ...[
                                        Builder(
                                          builder: (_) {
                                            final group = _filterGroups[r];
                                            final rowNodes =
                                                _filterRowNodes[group.key] ??
                                                const [];
                                            return SizedBox(
                                              height: 38,
                                              child: Row(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.center,
                                                children: [
                                                  SizedBox(
                                                    width: 44,
                                                    child: Align(
                                                      alignment:
                                                          Alignment.centerLeft,
                                                      child: Text(
                                                        group.label,
                                                        style: const TextStyle(
                                                          color: CupoColors
                                                              .textSecondary,
                                                          fontSize: 12,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                  Expanded(
                                                    child: SingleChildScrollView(
                                                      scrollDirection:
                                                          Axis.horizontal,
                                                      padding:
                                                          const EdgeInsets.fromLTRB(
                                                            4,
                                                            3,
                                                            8,
                                                            3,
                                                          ),
                                                      child: Row(
                                                        children: [
                                                          for (
                                                            var i = 0;
                                                            i <
                                                                group
                                                                    .options
                                                                    .length;
                                                            i++
                                                          ) ...[
                                                            if (i > 0)
                                                              const SizedBox(
                                                                width: 8,
                                                              ),
                                                            CupoFocusPill(
                                                              key: ValueKey(
                                                                'browse_filter_${group.key}_${group.options[i].value}',
                                                              ),
                                                              focusNode:
                                                                  i <
                                                                      rowNodes
                                                                          .length
                                                                  ? rowNodes[i]
                                                                  : null,
                                                              label: group
                                                                  .options[i]
                                                                  .label,
                                                              selected:
                                                                  _selectedValueForGroup(
                                                                    group.key,
                                                                  ) ==
                                                                  group
                                                                      .options[i]
                                                                      .value,
                                                              showSelectedCheck:
                                                                  true,
                                                              autoSelectOnFocus:
                                                                  false,
                                                              fontSize: 12.5,
                                                              borderRadius: 10,
                                                              padding:
                                                                  const EdgeInsets.symmetric(
                                                                    horizontal:
                                                                        12,
                                                                    vertical: 4,
                                                                  ),
                                                              onKeyEvent:
                                                                  (_, event) =>
                                                                      _handleFilterPillKeyEvent(
                                                                        r,
                                                                        i,
                                                                        event,
                                                                      ),
                                                              onSelect: () =>
                                                                  _applyFilterValue(
                                                                    group.key,
                                                                    group
                                                                        .options[i]
                                                                        .value,
                                                                  ),
                                                            ),
                                                          ],
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            );
                                          },
                                        ),
                                        if (r + 1 < _filterGroups.length)
                                          const SizedBox(height: 1),
                                      ],
                                      const SizedBox(height: 4),
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              _buildFilterSummary(),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: CupoColors.textSecondary,
                                                fontSize: 11.5,
                                              ),
                                            ),
                                          ),
                                          if (_isLoading) ...[
                                            const SizedBox(width: 8),
                                            const SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: CupoColors.red,
                                              ),
                                            ),
                                          ],
                                          if (!_filters.isEmpty) ...[
                                            const SizedBox(width: 10),
                                            CupoFocusPill(
                                              key: const ValueKey(
                                                'browse_filter_reset',
                                              ),
                                              focusNode: _filterResetNode,
                                              label: '重置筛选',
                                              selected: false,
                                              autoSelectOnFocus: false,
                                              fontSize: 12,
                                              borderRadius: 10,
                                              onKeyEvent:
                                                  _handleActionBarKeyEvent,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 12,
                                                    vertical: 5,
                                                  ),
                                              onSelect: _resetFilters,
                                            ),
                                          ],
                                          const SizedBox(width: 8),
                                          CupoFocusPill(
                                            key: const ValueKey(
                                              'browse_filter_apply',
                                            ),
                                            focusNode: _filterApplyNode,
                                            label: '完成筛选 · 去选片',
                                            selected: true,
                                            autoSelectOnFocus: false,
                                            fontSize: 12,
                                            borderRadius: 10,
                                            onKeyEvent:
                                                _handleActionBarKeyEvent,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 13,
                                              vertical: 5,
                                            ),
                                            onSelect:
                                                _closeFilterAndFocusPoster,
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),

                            SliverToBoxAdapter(
                              key: const ValueKey('browse_hero_backdrop'),
                              child: preview == null
                                  ? const SizedBox(height: 320, child: DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF1B1E26), Color(0xFF0E1014)])), child: Center(child: Text('Only影视 · 正在为你准备今日推荐…', style: TextStyle(color: Color(0xFF9AA0AE), fontSize: 15)))))
                                  : CinemaBackdrop(
                                      title: preview.title,
                                      posterUrl: preview.posterUrl,
                                      meta: _previewMeta,
                                      height: heroHeight,
                                      compact: true,
                                      overlay: Padding(
                                        padding: EdgeInsets.fromLTRB(
                                          leftPad,
                                          (_filterOpen ? 10 : 18) + topInset,
                                          rightPad,
                                          _filterOpen ? 12 : 18,
                                        ),
                                        child: Align(
                                          alignment: Alignment.bottomLeft,
                                          child: ConstrainedBox(
                                            constraints: BoxConstraints(
                                              maxWidth: isWide
                                                  ? 540
                                                  : double.infinity,
                                            ),
                                            child: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  TitleCleaner.cleanTitle(
                                                    preview.title,
                                                  ),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color:
                                                        CupoColors.textPrimary,
                                                    fontSize: isWide
                                                        ? (_filterOpen
                                                              ? 20
                                                              : 24)
                                                        : 18,
                                                    fontWeight: FontWeight.w800,
                                                  ),
                                                ),
                                                if (!_filterOpen) ...[
                                                  const SizedBox(height: 6),
                                                  Text(
                                                    (_previewMeta
                                                                ?.overview
                                                                .isNotEmpty ==
                                                            true)
                                                        ? _previewMeta!.overview
                                                        : (TitleCleaner.cleanRemarks(
                                                                preview.remarks,
                                                              ).isNotEmpty
                                                              ? TitleCleaner.cleanRemarks(
                                                                  preview
                                                                      .remarks,
                                                                )
                                                              : preview
                                                                    .siteName),
                                                    maxLines: 2,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: const TextStyle(
                                                      color: CupoColors
                                                          .textSecondary,
                                                      fontSize: 13,
                                                      height: 1.45,
                                                    ),
                                                  ),
                                                ],
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                            ),

                            if (_items.isEmpty && !_isLoading)
                              SliverFillRemaining(
                                hasScrollBody: false,
                                child: Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Text(
                                      widget.sourceManager.homeError.isNotEmpty
                                          ? widget.sourceManager.homeError
                                          : '暂无匹配影片，可点「重置筛选」或切换分类试试',
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: CupoColors.textSecondary,
                                        height: 1.6,
                                      ),
                                    ),
                                  ),
                                ),
                              )
                            else
                              SliverPadding(
                                padding: EdgeInsets.fromLTRB(
                                  leftPad,
                                  8,
                                  rightPad,
                                  32 + bottomInset,
                                ),
                                sliver: SliverGrid(
                                  gridDelegate:
                                      SliverGridDelegateWithFixedCrossAxisCount(
                                        crossAxisCount: columns,
                                        mainAxisSpacing: 18,
                                        crossAxisSpacing: isWide ? 16 : 12,
                                        childAspectRatio: 0.50,
                                      ),
                                  delegate: SliverChildBuilderDelegate((
                                    _,
                                    idx,
                                  ) {
                                    final item = _items[idx];
                                    final card = PosterCard(
                                      focusNode: idx == 0
                                          ? _firstPosterNode
                                          : null,
                                      title: item.title,
                                      posterUrl: item.posterUrl,
                                      remarks: item.remarks,
                                      score: item.score.trim().isNotEmpty ? item.score : (_doubanRatings['${item.title}|${item.year}'] ?? ''),
                                      playSources: item.playSources,
                                      onHighlight: () => _updatePreview(item),
                                      // 按站源类型：资讯站聚搜，片源站直进详情。
                                      onTap: () =>
                                          widget.sourceManager
                                                  .shouldAggregateOnTap(
                                                    item.siteKey,
                                                  )
                                              ? (widget.onOpenAggregate ??
                                                    widget.onOpenDetail)(item)
                                              : widget.onOpenDetail(item),
                                    );
                                    if (idx < columns) {
                                      return Focus(
                                        canRequestFocus: false,
                                        skipTraversal: true,
                                        onKeyEvent: (_, event) {
                                          if (event is KeyDownEvent &&
                                              event.logicalKey ==
                                                  LogicalKeyboardKey.arrowUp) {
                                            CupoFocusNavigationTracker.markDirectionalNavigation();
                                            if (_filterOpen) {
                                              _filterApplyNode.requestFocus();
                                              return KeyEventResult.handled;
                                            }
                                            if (_isCurrentFilterCategory ||
                                                !_filters.isEmpty) {
                                              _openFilterDrawer(
                                                focusFirst: true,
                                                focusRow:
                                                    _filterGroups.isNotEmpty
                                                    ? _filterGroups.length - 1
                                                    : 0,
                                              );
                                              return KeyEventResult.handled;
                                            }
                                          }
                                          return KeyEventResult.ignored;
                                        },
                                        child: card,
                                      );
                                    }
                                    return card;
                                  }, childCount: _items.length),
                                ),
                              ),

                            if (_isLoading)
                              const SliverToBoxAdapter(
                                child: Padding(
                                  padding: EdgeInsets.symmetric(vertical: 16),
                                  child: Center(
                                    child: CircularProgressIndicator(
                                      color: CupoColors.red,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}
