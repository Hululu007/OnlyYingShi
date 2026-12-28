import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/media_meta.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/douban_discovery_engine.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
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

  /// Category swipe follow-finger offset (px). ValueNotifier so drag
  /// updates repaint only the Transform, not the whole poster wall.
  final ValueNotifier<double> _swipeOffset = ValueNotifier<double>(0);
  late final AnimationController _swipeAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
  );
  Animation<double>? _swipeTween;
  double _swipeRaw = 0;
  bool _swipeAnimating = false;

  /// Pill highlight cross-fade while swiping (v1.2.1): 0 = current
  /// category fully highlighted, 1 = neighbour fully highlighted.
  /// Frozen during the commit slide-out, reset at the switch, and
  /// eased back with the content on rebound.
  double _swipePillProgress = 0;
  int _swipePillDelta = 0;
  bool _swipeCommitting = false;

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
  double _stripScrollBase = 0;
  double _swipeWidth = 0;

  /// Actual browse-pane width (LayoutBuilder), not screen width:
  /// on wide layouts the side rail eats part of the screen, and
  /// using MediaQuery width left a gap / overshoot between panes.
  double _pageWidth = 0;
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
    _swipeAnim.dispose();
    _swipeOffset.dispose();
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
      for (final cat in widget.sourceManager.homeData.categories) {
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

  Rect? _indicatorRect(double offset) {
    final categories = widget.sourceManager.homeData.categories;
    if (categories.isEmpty) return null;
    final current = _pillRects[_selectedTypeId];
    if (current == null) return null;
    if (offset == 0 || _swipeWidth <= 0) return current;
    final delta = offset < 0 ? 1 : -1;
    if (!_canSwipeTo(delta)) return current;
    final neighbour = _pillRects[categories[_categoryIndex + delta].typeId];
    if (neighbour == null) return current;
    final t = (offset.abs() / _swipeWidth).clamp(0.0, 1.0);
    return Rect.lerp(current, neighbour, t);
  }

  void _syncStripScroll(double offset) {
    if (!_categoryScrollController.hasClients || _swipeWidth <= 0) return;
    final categories = widget.sourceManager.homeData.categories;
    if (categories.isEmpty || offset == 0) return;
    final delta = offset < 0 ? 1 : -1;
    if (!_canSwipeTo(delta)) return;
    final from = _pillRects[_selectedTypeId];
    final to = _pillRects[categories[_categoryIndex + delta].typeId];
    if (from == null || to == null) return;
    final t = (offset.abs() / _swipeWidth).clamp(0.0, 1.0);
    final pos = _categoryScrollController.position;
    final target = (_stripScrollBase + (to.center.dx - from.center.dx) * t)
        .clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() > 0.5) {
      _categoryScrollController.jumpTo(target);
    }
  }

  void _prefetchNeighbours() {
    // v1.2.7: prefetch every category's first page (neighbours
    // first, then the rest staggered) so tapping 热播剧集 etc. is
    // an instant cache hit instead of a network wait.
    final categories = widget.sourceManager.homeData.categories;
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
      _prefetchTimers.add(Timer(delay, () {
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
                _categoryCache[typeId] = items;
                if (mounted && _swipeOffset.value != 0) setState(() {});
              }
            })
            .catchError((_) {})
            .whenComplete(() => _prefetching.remove(typeId));
      }));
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
    final categories = widget.sourceManager.homeData.categories;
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
    final cat = widget.sourceManager.homeData.categories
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

  void _markCurrentCategorySettled() {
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
    if (_visible && !wasVisible) _onManagerChanged();
  }

  void _onManagerChanged() {
    if (!mounted || !_visible) return;
    final activeKey = widget.sourceManager.activeSourceId;
    if (activeKey != _lastSourceId) {
      _syncSiteAndLoad();
    } else if (_selectedTypeId.isEmpty &&
        widget.sourceManager.homeData.categories.isNotEmpty) {
      _syncSiteAndLoad();
    } else {
      setState(() {});
    }
  }

  void _syncSiteAndLoad() {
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
    final categories = widget.sourceManager.homeData.categories;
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
    final categories = widget.sourceManager.homeData.categories;
    final i = categories.indexWhere((c) => c.typeId == _selectedTypeId);
    return i < 0 ? 0 : i;
  }

  bool _canSwipeTo(int delta) {
    final categories = widget.sourceManager.homeData.categories;
    final next = _categoryIndex + delta;
    return categories.length >= 2 && next >= 0 && next < categories.length;
  }

  void _onSwipeDragStart(DragStartDetails _) {
    _swipeWidth = _pageWidth > 0
        ? _pageWidth
        : MediaQuery.sizeOf(context).width;
    _stripScrollBase = _categoryScrollController.hasClients
        ? _categoryScrollController.position.pixels
        : 0;
    _schedulePillMeasure();
    _prefetchNeighbours();
    _swipeAnim.stop();
    if (!_swipeCommitting) {
      _swipeOffset.value = 0;
      _swipeRaw = 0;
    }
    _swipeAnimating = false;
    _swipeCommitting = false;
    _swipeRaw = _swipeOffset.value;
    _syncSwipePill(_swipeOffset.value);
  }

  void _syncSwipePill(double offset) {
    _swipePillDelta = offset < 0 ? 1 : -1;
    // Progress is page-based (offset / page width), like a PageView:
    // indicator + strip stay in lock-step with the finger all the way.
    _swipePillProgress = _canSwipeTo(_swipePillDelta) && _swipeWidth > 0
        ? (offset.abs() / _swipeWidth).clamp(0.0, 1.0)
        : 0;
    _syncStripScroll(offset);
  }

  void _onSwipeDragUpdate(DragUpdateDetails details) {
    if (_swipeAnimating) return;
    _swipeRaw += details.delta.dx;
    // Edge resistance when there is no neighbour in drag direction.
    final delta = _swipeRaw < 0 ? 1 : -1;
    _swipeOffset.value = _canSwipeTo(delta)
        ? _swipeRaw.clamp(-_swipeWidth, _swipeWidth)
        : (_swipeRaw * 0.35).clamp(-90.0, 90.0);
    _syncSwipePill(_swipeOffset.value);
  }

  void _animateSwipeOffset(
    double target, {
    required Duration duration,
    Curve curve = Curves.easeOutCubic,
    VoidCallback? onDone,
  }) {
    _swipeAnim.stop();
    _swipeAnim.duration = duration;
    _swipeTween = Tween<double>(
      begin: _swipeOffset.value,
      end: target,
    ).animate(CurvedAnimation(parent: _swipeAnim, curve: curve));
    void listener() {
      _swipeOffset.value = _swipeTween!.value;
      if (!_swipeCommitting) _syncSwipePill(_swipeOffset.value);
    }

    _swipeTween!.addListener(listener);
    _swipeAnimating = true;
    _swipeAnim.forward(from: 0).whenComplete(() {
      _swipeTween?.removeListener(listener);
      _swipeAnimating = false;
      _swipeRaw = _swipeOffset.value;
      onDone?.call();
    });
  }

  void _onSwipeDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    final offset = _swipeOffset.value;
    final width = _pageWidth > 0
        ? _pageWidth
        : MediaQuery.sizeOf(context).width;
    // Swipe left (offset<0 / fling left) -> next category.
    final delta = (offset < -64 || velocity < -420)
        ? 1
        : (offset > 64 || velocity > 420)
        ? -1
        : 0;
    if (delta == 0 || !_canSwipeTo(delta)) {
      _animateSwipeOffset(0, duration: const Duration(milliseconds: 240));
      return;
    }
    final categories = widget.sourceManager.homeData.categories;
    final next = _categoryIndex + delta;
    _swipeWidth = width;
    _swipeCommitting = true;
    // Snap the two panes together to the neighbour page (PageView
    // physics), then swap data at offset 0: the incoming pane is
    // already on screen, so there is no blank/black frame.
    _animateSwipeOffset(
      delta > 0 ? -width : width,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      onDone: () {
        if (!mounted) return;
        _selectCategory(
          categories[next].typeId,
          settledImmediately: true,
          openFilterByDefault: false,
        );
        _swipeCommitting = false;
        _swipePillProgress = 0;
        _swipeOffset.value = 0;
        _swipeRaw = 0;
        _schedulePillMeasure();
      },
    );
  }

  void _onSwipeDragCancel() {
    _animateSwipeOffset(0, duration: const Duration(milliseconds: 240));
  }

  Future<void> _selectCategory(
    String typeId, {
    bool settledImmediately = false,
    bool openFilterByDefault = true,
  }) async {
    _requestSeq++;
    _settleTimer?.cancel();
    _transientWindowTimer?.cancel();
    final matchedCat = widget.sourceManager.homeData.categories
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
        _items.addAll(cached);
        if (_items.isNotEmpty) _updatePreview(_items.first, notify: false);
      } else if (home.categories.isNotEmpty &&
          home.categories.first.typeId == typeId) {
        _items.addAll(home.items);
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
    final matchedCat = widget.sourceManager.homeData.categories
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
            _categoryCache[_selectedTypeId] = List.of(_items);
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
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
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
        widget.sourceManager.homeData.categories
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

  /// Incoming neighbour page shown beside the current one while
  /// swiping (v1.2.4): cached/prefetched posters, or a skeleton —
  /// never a black edge. Non-interactive snapshot; real page swaps
  /// in at snap completion.
  Widget _buildNeighbourPane(double offset) {
    final categories = widget.sourceManager.homeData.categories;
    if (offset == 0 || categories.length < 2) {
      return const SizedBox.shrink();
    }
    final delta = offset < 0 ? 1 : -1;
    if (!_canSwipeTo(delta)) return const SizedBox.shrink();
    final width = _pageWidth > 0
        ? _pageWidth
        : MediaQuery.sizeOf(context).width;
    final isWide = CupoBreakpoints.isWide(context);
    final topInset = MediaQuery.paddingOf(context).top;
    final leftPad = isWide ? 32.0 : 16.0;
    final columns = isWide ? (width >= 1240 ? 6 : 5) : 3;
    final cat = categories[_categoryIndex + delta];
    final items = _categoryCache[cat.typeId] ?? const <VodItem>[];
    return Positioned.fill(
      child: Transform.translate(
        key: const ValueKey('browse_neighbour_transform'),
        offset: Offset(offset + (delta > 0 ? width : -width), 0),
        // Whole-page track (v1.2.5): each pane is ClipRect-clipped
        // with a fully opaque background, panes abut edge-to-edge
        // and never show through each other mid-swipe.
        child: ClipRect(
          key: const ValueKey('browse_neighbour_clip'),
          child: IgnorePointer(
            child: RepaintBoundary(
              child: ColoredBox(
                key: const ValueKey('browse_neighbour_opaque'),
                color: CupoColors.canvas,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const SizedBox(height: 56),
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
                                score: items[idx].score,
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
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final viewPadding = MediaQuery.paddingOf(context);
    final topInset = viewPadding.top;
    final rightInset = viewPadding.right;
    final bottomInset = viewPadding.bottom;
    final leftPad = isWide ? 32.0 : 16.0;
    final rightPad = (isWide ? 32.0 : 16.0) + rightInset;
    final categories = widget.sourceManager.homeData.categories;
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
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragStart: _onSwipeDragStart,
          onHorizontalDragUpdate: _onSwipeDragUpdate,
          onHorizontalDragEnd: _onSwipeDragEnd,
          onHorizontalDragCancel: _onSwipeDragCancel,
          child: ClipRect(
            child: Stack(
              children: [
                ValueListenableBuilder<double>(
                  valueListenable: _swipeOffset,
                  builder: (_, offset, _) => _buildNeighbourPane(offset),
                ),
                ValueListenableBuilder<double>(
                  valueListenable: _swipeOffset,
                  builder: (_, offset, child) => Transform.translate(
                    key: const ValueKey('browse_swipe_transform'),
                    offset: Offset(offset, 0),
                    // v1.2.5 root fix: the current pane used to be
                    // transparent, so the neighbour pane underneath
                    // showed through its empty areas and titles/posters
                    // overlapped mid-swipe. ClipRect + opaque canvas
                    // background + RepaintBoundary make it a solid page
                    // on a whole-page track, exactly like the demo.
                    // L-shaped clip: content is clipped to the page rect,
                    // while the fixed category strip band may extend to
                    // full screen width (counter-transform) unclipped.
                    child: ClipPath(
                      key: const ValueKey('browse_current_clip'),
                      clipper: _BrowsePaneClipper(
                        offset: offset,
                        topBand: 56 + topInset,
                      ),
                      child: ColoredBox(
                        key: const ValueKey('browse_current_opaque'),
                        color: CupoColors.canvas,
                        child: RepaintBoundary(child: child),
                      ),
                    ),
                  ),
                  child: CustomScrollView(
                    key: const PageStorageKey('cupo_browse_scroll'),
                    controller: _scrollController,
                    slivers: [
                      // Zero-source onboarding (replaces the retired old home page):
                      // Douban discovery still browses, import CTA stays one tap away.
                      if (widget.sourceManager.sites.isEmpty)
                        SliverToBoxAdapter(
                          child: Padding(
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
                                  const OnlyBrandMark(
                                    logoSize: 56,
                                    fontSize: 30,
                                  ),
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
                                        key: const ValueKey(
                                          'home_onboarding_lan_push_btn',
                                        ),
                                        onPressed: () => showLanPushQrDialog(
                                          context,
                                          sourceManager: widget.sourceManager,
                                          title: '手机扫码导源',
                                          readyHint:
                                              '手机连同一 Wi-Fi 扫码，即可推送猫源订阅或整包',
                                          onPushApplied: (_, _) {},
                                        ),
                                        icon: const Icon(
                                          Icons.qr_code_2_rounded,
                                          size: 19,
                                        ),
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
                        ),
                      // Category pills (280ms debounced focus-to-switch on TV D-Pad) + Filter toggle
                      if (categories.isNotEmpty)
                        SliverToBoxAdapter(
                          key: const ValueKey('browse_category_strip'),
                          // Strip stays in place (counter-transform) while the
                          // red indicator slides between pills and the strip
                          // scrolls in sync with the finger (v1.2.4, Coolapk).
                          child: ValueListenableBuilder<double>(
                            valueListenable: _swipeOffset,
                            builder: (_, offset, _) => Transform.translate(
                              key: const ValueKey(
                                'browse_category_strip_transform',
                              ),
                              offset: Offset(-offset, 0),
                              child: Padding(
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
                                          padding: EdgeInsets.fromLTRB(
                                            leftPad,
                                            9,
                                            16,
                                            9,
                                          ),
                                          child: Stack(
                                            key: _stripContentKey,
                                            children: [
                                              if (_indicatorRect(offset) !=
                                                  null)
                                                Positioned.fromRect(
                                                  rect: _indicatorRect(offset)!,
                                                  child: const DecoratedBox(
                                                    key: ValueKey(
                                                      'browse_category_indicator',
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: CupoColors.red,
                                                      borderRadius:
                                                          BorderRadius.all(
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
                                                        final cat =
                                                            categories[idx];
                                                        final selected =
                                                            cat.typeId ==
                                                            _selectedTypeId;
                                                        final t =
                                                            _swipePillProgress;
                                                        final isNeighbour =
                                                            idx ==
                                                            _categoryIndex +
                                                                _swipePillDelta;
                                                        return Transform.scale(
                                                          scale: selected
                                                              ? 1 - 0.02 * t
                                                              : (isNeighbour
                                                                    ? 1 +
                                                                          0.04 *
                                                                              t
                                                                    : 1),
                                                          child: KeyedSubtree(
                                                            key:
                                                                _keyForCategory(
                                                                  cat.typeId,
                                                                ),
                                                            child: CupoFocusPill(
                                                              key: ValueKey(
                                                                'browse_cat_${cat.typeId}',
                                                              ),
                                                              focusNode:
                                                                  _nodeForCategory(
                                                                    cat.typeId,
                                                                  ),
                                                              label:
                                                                  cat.typeName,
                                                              selected:
                                                                  selected,
                                                              autoSelectOnFocus:
                                                                  true,
                                                              autoSelectDelay:
                                                                  const Duration(
                                                                    milliseconds:
                                                                        280,
                                                                  ),
                                                              onKeyEvent:
                                                                  _handleTopBarKeyEvent,
                                                              padding:
                                                                  const EdgeInsets.symmetric(
                                                                    horizontal:
                                                                        15,
                                                                    vertical: 8,
                                                                  ),
                                                              // Indicator behind provides the
                                                              // red fill; pills stay transparent
                                                              // so it can slide underneath.
                                                              selectedColor: Colors
                                                                  .transparent,
                                                              backgroundColor:
                                                                  Colors
                                                                      .transparent,
                                                              onSelect: () {
                                                                if (cat.typeId ==
                                                                    _selectedTypeId) {
                                                                  _markCurrentCategorySettled();
                                                                  if (_filterOpen) {
                                                                    _focusFilterRow(
                                                                      0,
                                                                    );
                                                                  } else {
                                                                    _openFilterDrawer(
                                                                      focusFirst:
                                                                          true,
                                                                    );
                                                                  }
                                                                } else {
                                                                  _selectCategory(
                                                                    cat.typeId,
                                                                  );
                                                                }
                                                              },
                                                            ),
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
                                          padding: const EdgeInsets.only(
                                            right: 8,
                                          ),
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
                                      if (isWide) const SizedBox(width: 4),
                                      if (isWide)
                                        Padding(
                                          padding: EdgeInsets.only(
                                            right: rightPad,
                                          ),
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: CupoColors.canvas,
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                              boxShadow: const [
                                                BoxShadow(
                                                  color: CupoColors.canvas,
                                                  blurRadius: 8,
                                                  spreadRadius: 4,
                                                ),
                                              ],
                                            ),
                                            child: CupoFocusPill(
                                              key: const ValueKey(
                                                'browse_filter_toggle',
                                              ),
                                              focusNode: _filterToggleNode,
                                              label: _filters.isEmpty
                                                  ? '筛选'
                                                  : '筛选 · ${_filters.activeCount}',
                                              selected:
                                                  _filterOpen ||
                                                  !_filters.isEmpty,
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
                                                color:
                                                    (_filterOpen ||
                                                        !_filters.isEmpty)
                                                    ? Colors.white
                                                    : CupoColors.textSecondary,
                                              ),
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 13,
                                                    vertical: 8,
                                                  ),
                                              onSelect: () {
                                                _guardSettledCategoryBeforeFilter();
                                                if (_filterOpen) {
                                                  setState(
                                                    () => _filterOpen = false,
                                                  );
                                                } else {
                                                  _openFilterDrawer(
                                                    focusFirst: true,
                                                  );
                                                }
                                              },
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),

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
                            padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
                            decoration: BoxDecoration(
                              color: CupoColors.surface,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: CupoColors.hairline),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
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
                                                alignment: Alignment.centerLeft,
                                                child: Text(
                                                  group.label,
                                                  style: const TextStyle(
                                                    color: CupoColors
                                                        .textSecondary,
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.w600,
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
                                                      i < group.options.length;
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
                                                            i < rowNodes.length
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
                                                        showSelectedCheck: true,
                                                        autoSelectOnFocus:
                                                            false,
                                                        fontSize: 12.5,
                                                        borderRadius: 10,
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 12,
                                                              vertical: 4,
                                                            ),
                                                        onKeyEvent: (_, event) =>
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
                                        onKeyEvent: _handleActionBarKeyEvent,
                                        padding: const EdgeInsets.symmetric(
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
                                      onKeyEvent: _handleActionBarKeyEvent,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 13,
                                        vertical: 5,
                                      ),
                                      onSelect: _closeFilterAndFocusPoster,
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
                            ? const SizedBox.shrink()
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
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: CupoColors.textPrimary,
                                              fontSize: isWide
                                                  ? (_filterOpen ? 20 : 24)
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
                                                            preview.remarks,
                                                          )
                                                        : preview.siteName),
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: CupoColors.textSecondary,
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
                        const SliverFillRemaining(
                          hasScrollBody: false,
                          child: Center(
                            child: Text(
                              '暂无匹配影片，可点「重置筛选」或切换分类试试',
                              style: TextStyle(color: CupoColors.textSecondary),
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
                            delegate: SliverChildBuilderDelegate((_, idx) {
                              final item = _items[idx];
                              final card = PosterCard(
                                focusNode: idx == 0 ? _firstPosterNode : null,
                                title: item.title,
                                posterUrl: item.posterUrl,
                                remarks: item.remarks,
                                score: item.score,
                                playSources: item.playSources,
                                isPanSource: widget.sourceManager.isPanSiteKey(
                                  item.siteKey,
                                ),
                                onHighlight: () => _updatePreview(item),
                                onTap: () =>
                                    (widget.onOpenAggregate ??
                                    widget.onOpenDetail)(item),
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
                                          focusRow: _filterGroups.isNotEmpty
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
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Clips the current browse pane to its page rect, except the top
/// category-strip band which stays fixed at full width while the
/// page slides underneath it (v1.2.5 whole-page track).
class _BrowsePaneClipper extends CustomClipper<Path> {
  const _BrowsePaneClipper({required this.offset, required this.topBand});

  final double offset;
  final double topBand;

  @override
  Path getClip(Size size) {
    final page = Path()..addRect(Offset.zero & size);
    final stripLeft = offset > 0 ? -offset : 0.0;
    final stripRight = offset < 0 ? size.width - offset : size.width;
    final strip = Path()
      ..addRect(Rect.fromLTRB(stripLeft, 0, stripRight, topBand));
    return Path.combine(PathOperation.union, page, strip);
  }

  @override
  bool shouldReclip(_BrowsePaneClipper old) =>
      old.offset != offset || old.topBand != topBand;
}
