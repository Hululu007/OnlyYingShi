import 'dart:math' show min;
import 'dart:ui' show ImageFilter;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/metadata/media_meta_service.dart';
import '../../core/models/playback_models.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/poster_url_sanitizer.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/poster_card.dart';
import '../widgets/tv_focusable.dart';
import '../widgets/cupo_dialogs.dart';

/// Library Page ("我的"): ReelFlow-style watch heatmap (last 70 days,
/// aggregated by each history item's `updatedAt`), 待看/收藏 + 在看 dual
/// stat cards, a 继续观看 resume list, then the original segmented
/// 观影历史 / 我的收藏 poster grids (per-item delete & clear-all kept).
class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.sourceManager,
    required this.onResumeHistory,
    required this.onOpenDetail,
  });

  final SourceManager sourceManager;
  final ValueChanged<WatchHistoryItem> onResumeHistory;
  final ValueChanged<VodItem> onOpenDetail;

  /// Days shown in the heatmap (10 weeks x 7 weekdays).
  static const int heatmapDays = 70;

  /// Per-day counts for the last [heatmapDays] local days, oldest first,
  /// bucketed by [WatchHistoryItem.updatedAt]. History is de-duplicated
  /// per title, so a cell counts titles last watched that day, not
  /// playback sessions.
  @visibleForTesting
  static List<int> heatmapCounts(
    List<WatchHistoryItem> history, {
    DateTime? today,
  }) {
    final now = today ?? DateTime.now();
    final start = DateTime(
      now.year,
      now.month,
      now.day,
    ).subtract(const Duration(days: heatmapDays - 1));
    final counts = List<int>.filled(heatmapDays, 0);
    for (final item in history) {
      if (item.updatedAt <= 0) continue;
      final at = DateTime.fromMillisecondsSinceEpoch(item.updatedAt);
      final day = DateTime(at.year, at.month, at.day);
      final index = day.difference(start).inDays;
      if (index >= 0 && index < heatmapDays) counts[index]++;
    }
    return counts;
  }

  /// 观影时光: sum of resume positions (real recorded progress).
  @visibleForTesting
  static int totalWatchMs(List<WatchHistoryItem> h) =>
      h.fold(0, (a, e) => a + (e.positionMs > 0 ? e.positionMs : 0));
  @visibleForTesting
  static Map<int, List<WatchHistoryItem>> calendarByDay(
      List<WatchHistoryItem> h, DateTime month) {
    final out = <int, List<WatchHistoryItem>>{};
    for (final e in h) {
      if (e.updatedAt <= 0) continue;
      final d = DateTime.fromMillisecondsSinceEpoch(e.updatedAt);
      if (d.year == month.year && d.month == month.month) {
        out.putIfAbsent(d.day, () => []).add(e);
      }
    }
    return out;
  }

  /// 追剧日历 = UPDATE calendar (not watch history): which followed
  /// shows update on which day. Weekday/date parsed from remarks
  /// (每周X更新 / X月X日更新); unfinished shows without schedule info
  /// are projected weekly from last watch and flagged estimated.
  @visibleForTesting
  static Map<int, List<({String title, String note, bool estimated, WatchHistoryItem? history, FavoriteItem? favorite})>>
      updateCalendarByDay(List<WatchHistoryItem> history,
          List<FavoriteItem> favorites, DateTime month) {
    final out = <int, List<({String title, String note, bool estimated, WatchHistoryItem? history, FavoriteItem? favorite})>>{};
    final daysInMonth = DateTime(month.year, month.month + 1, 0).day;
    void add(int day, String title, String note, bool est,
        WatchHistoryItem? h, FavoriteItem? fav) {
      if (day < 1 || day > daysInMonth) return;
      final list = out.putIfAbsent(day, () => []);
      if (!list.any((e) => e.title == title)) {
        list.add((title: title, note: note, estimated: est, history: h, favorite: fav));
      }
    }
    const weekdayChars = {'一':1,'二':2,'三':3,'四':4,'五':5,'六':6,'日':7,'天':7};
    void schedule(String title, String remarks, int lastMs, bool unfinished,
        WatchHistoryItem? h, FavoriteItem? fav) {
      final wd = RegExp(r'(?:每周|周|星期)([一二三四五六日天])').firstMatch(remarks);
      if (wd != null) {
        final target = weekdayChars[wd.group(1)]!;
        for (var d = 1; d <= daysInMonth; d++) {
          if (DateTime(month.year, month.month, d).weekday == target) {
            add(d, title, remarks, false, h, fav);
          }
        }
        return;
      }
      final md = RegExp(r'(\d{1,2})月(\d{1,2})日').firstMatch(remarks);
      if (md != null && int.parse(md.group(1)!) == month.month) {
        add(int.parse(md.group(2)!), title, remarks, false, h, fav);
        return;
      }
      if (!unfinished || lastMs <= 0) return;
      var next = DateTime.fromMillisecondsSinceEpoch(lastMs)
          .add(const Duration(days: 7));
      final today = DateTime.now();
      while (next.isBefore(DateTime(today.year, today.month, today.day))) {
        next = next.add(const Duration(days: 7));
      }
      if (next.year == month.year && next.month == month.month) {
        add(next.day, title, '预估更新（按上次观看推算）', true, h, fav);
      }
    }
    for (final h in history) {
      schedule(TitleCleaner.cleanTitle(h.title), '', h.updatedAt,
          h.progress < 0.98, h, null);
    }
    for (final fav in favorites) {
      final h = history.where((e) => e.vodKey == fav.vodKey).firstOrNull;
      schedule(TitleCleaner.cleanTitle(fav.title), fav.remarks,
          h?.updatedAt ?? fav.addedAt, true, h, fav);
    }
    return out;
  }

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  int _segment = 0; // 0=在看 1=待看 2=收藏 3=历史
  final ScrollController _scrollController = ScrollController();
  final GlobalKey _segmentAnchorKey = GlobalKey();

  /// Tapping 待看/收藏 or 在看 switches the segment AND scrolls the
  /// list into view (v1.2.0: previously only switched state below
  /// the fold, so it looked like the cards did nothing).
  void _openSegment(int segment) {
    setState(() => _segment = segment);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _segmentAnchorKey.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.02,
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  @override
  void initState() {
    super.initState();
    widget.sourceManager.addListener(_refresh);
    widget.sourceManager.storage.watchHistoryRevision.addListener(_refresh);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    widget.sourceManager.removeListener(_refresh);
    widget.sourceManager.storage.watchHistoryRevision.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _confirmClearHistory() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => CupoAlertDialog(
        title: const Text('清空观影历史'),
        content: const Text('确认清空全部观影记录与断点进度吗？此操作不可撤销。'),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.sourceManager.storage.clearWatchHistory();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final storage = widget.sourceManager.storage;
    final history = storage.isInitialized
        ? storage.getWatchHistory()
        : const <WatchHistoryItem>[];
    final favorites = storage.isInitialized
        ? storage.getFavorites()
        : const <FavoriteItem>[];
    final columns = isWide
        ? (MediaQuery.sizeOf(context).width >= 1240 ? 6 : 5)
        : 3;
    // 继续观看: unfinished titles first (history is newest-first);
    // fall back to recent history when nothing has a usable breakpoint.
    final unfinished = history
        .where((item) => item.progress > 0 && item.progress < 0.98)
        .toList();
    final continueItems = (unfinished.isNotEmpty ? unfinished : history)
        .take(6)
        .toList();

    final viewPadding = MediaQuery.paddingOf(context);
    final horizontal = isWide ? 32.0 : 16.0;
    return CustomScrollView(
      controller: _scrollController,
      // Pre-build the poster grid just below the fold so segment switches
      // land on rendered posters instead of a blank lazy sliver.
      scrollCacheExtent: const ScrollCacheExtent.pixels(900),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontal,
            20 + viewPadding.top,
            horizontal + viewPadding.right,
            0,
          ),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '追剧',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 24,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  '观影足迹、待看与收藏',
                  style: TextStyle(
                    color: CupoColors.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 18),
                // v1.4.6 approved mock: wide = 观影时光 + 追剧日历
                // side-by-side, heatmap full width below; portrait =
                // single column 观影时光 -> 日历 -> 热力. No capped
                // narrow card floating in wide blank space.
                LayoutBuilder(builder: (context, constraints) {
                  final calendar = _TrackingCalendarCard(history: history, favorites: favorites, onResume: widget.onResumeHistory, onOpenDetail: widget.onOpenDetail);
                  if (constraints.maxWidth >= 900) {
                    return Column(children: [
                      IntrinsicHeight(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Expanded(flex: 5, child: _WatchTimeCard(history: history, favorites: favorites)),
                        const SizedBox(width: 14),
                        Expanded(flex: 7, child: calendar),
                      ])),
                      const SizedBox(height: 14),
                      _WatchHeatmapCard(history: history),
                    ]);
                  }
                  return Column(children: [
                    _WatchTimeCard(history: history, favorites: favorites),
                    const SizedBox(height: 14),
                    calendar,
                    const SizedBox(height: 14),
                    _WatchHeatmapCard(history: history),
                  ]);
                }),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: _LibraryStatCard(
                        key: const ValueKey('library_card_favorites'),
                        icon: Icons.bookmark_rounded,
                        accent: CupoColors.gold,
                        title: '待看',
                        count: favorites.where((f)=>!history.any((h)=>h.vodKey==f.vodKey)).length,
                        subtitle: favorites.isEmpty
                            ? '在详情页点「收藏」加入追剧'
                            : '最近收藏：${TitleCleaner.cleanTitle(favorites.first.title)}',
                        selected: _segment == 1,
                        onTap: () => _openSegment(1),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: _LibraryStatCard(
                        key: const ValueKey('library_card_watching'),
                        icon: Icons.play_circle_fill_rounded,
                        accent: CupoColors.red,
                        title: '在看',
                        count: unfinished.isNotEmpty
                            ? unfinished.length
                            : history.length,
                        subtitle: history.isEmpty
                            ? '开始看片后自动记录断点'
                            : '最近在看：${TitleCleaner.cleanTitle(history.first.title)}',
                        selected: _segment == 0,
                        onTap: () => _openSegment(0),
                      ),
                    ),
                  ],
                ),
                if (continueItems.isNotEmpty) ...[
                  const SizedBox(height: 22),
                  _buildContinueWatching(continueItems, isWide),
                ],
                const SizedBox(height: 22),
                KeyedSubtree(
                  key: _segmentAnchorKey,
                  child: _buildSegmentRow(history, favorites, isWide),
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontal,
            0,
            horizontal + viewPadding.right,
            120 + viewPadding.bottom,
          ),
          sliver: switch (_segment) {
            0 => _buildHistorySliver(unfinished, columns, isWide),
            1 => _buildFavoritesSliver(
                favorites.where((f) => !history.any((h) => h.vodKey == f.vodKey)).toList(),
                columns, isWide),
            2 => _buildFavoritesSliver(favorites, columns, isWide),
            _ => _buildHistorySliver(history, columns, isWide),
          },
        ),
      ],
    );
  }

  Widget _buildSegmentRow(
    List<WatchHistoryItem> history,
    List<FavoriteItem> favorites,
    bool isWide,
  ) {
    return Row(
      children: [
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                CupoFocusPill(
                  key: const ValueKey('library_seg_history'),
                  label: '在看 (${history.where((e)=>e.progress>0&&e.progress<0.98).length})',
                  selected: _segment == 0,
                  autoSelectOnFocus: true,
                  fontSize: 13.5,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 9,
                  ),
                  onSelect: () => setState(() => _segment = 0),
                ),
                const SizedBox(width: 10),
                CupoFocusPill(
                  key: const ValueKey('library_seg_favorites'),
                  label: '待看 (${favorites.where((f)=>!history.any((h)=>h.vodKey==f.vodKey)).length})',
                  selected: _segment == 1,
                  autoSelectOnFocus: true,
                  fontSize: 13.5,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 9,
                  ),
                  onSelect: () => setState(() => _segment = 1),
                ),
                const SizedBox(width: 10),
                CupoFocusPill(key:const ValueKey('library_seg_fav_all'), label:'收藏 (${favorites.length})', selected:_segment==2, autoSelectOnFocus:true, fontSize:13.5, padding:const EdgeInsets.symmetric(horizontal:16,vertical:9), onSelect:()=>setState(()=>_segment=2)),
                const SizedBox(width: 10),
                CupoFocusPill(key:const ValueKey('library_seg_history_all'), label:'历史 (${history.length})', selected:_segment==3, autoSelectOnFocus:true, fontSize:13.5, padding:const EdgeInsets.symmetric(horizontal:16,vertical:9), onSelect:()=>setState(()=>_segment=3)),
              ],
            ),
          ),
        ),
        // 收藏/历史 pills are in the scroll row above via extra segment buttons below
        if (_segment == 3 && history.isNotEmpty) ...[
          const SizedBox(width: 6),
          TextButton.icon(
            onPressed: _confirmClearHistory,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 36),
            ),
            icon: const Icon(
              Icons.delete_sweep_outlined,
              size: 18,
              color: CupoColors.textSecondary,
            ),
            label: Text(
              isWide ? '清空历史' : '清空',
              style: const TextStyle(color: CupoColors.textSecondary),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildContinueWatching(List<WatchHistoryItem> items, bool isWide) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 3,
              height: 13,
              decoration: BoxDecoration(
                color: CupoColors.red,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
            const Text(
              '继续观看',
              style: TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 14.5,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${items.length} 部',
              style: const TextStyle(color: CupoColors.textMuted, fontSize: 12),
            ),
          ],
        ),
        const SizedBox(height: 10),
        LayoutBuilder(builder: (context, constraints) {
          Widget column(List<WatchHistoryItem> part) => _GlassCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(children: [
              for (var i = 0; i < part.length; i++) ...[
                if (i > 0) const Divider(height: 1, indent: 76, endIndent: 16, color: CupoColors.hairline),
                _ContinueWatchingRow(item: part[i], onTap: () => widget.onResumeHistory(part[i]), onDelete: () => widget.sourceManager.storage.removeWatchHistory(part[i].vodKey)),
              ],
            ]),
          );
          if (isWide && constraints.maxWidth >= 900 && items.length > 1) {
            final half = (items.length + 1) ~/ 2;
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: column(items.sublist(0, half))),
              const SizedBox(width: 14),
              Expanded(child: column(items.sublist(half))),
            ]);
          }
          return column(items);
        }),
      ],
    );
  }

  Widget _buildHistorySliver(
    List<WatchHistoryItem> history,
    int columns,
    bool isWide,
  ) {
    if (history.isEmpty) {
      return const SliverToBoxAdapter(
        child: _LibraryEmptyState(
          icon: Icons.history_rounded,
          text: '还没有观影记录，开始看片后会自动记录精确断点',
        ),
      );
    }
    return SliverGrid.builder(
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        mainAxisSpacing: 18,
        crossAxisSpacing: isWide ? 16 : 12,
        childAspectRatio: isWide ? 0.50 : 0.44,
      ),
      itemCount: history.length,
      itemBuilder: (_, idx) {
        final item = history[idx];
        final timeStr = item.positionMs > 0
            ? '${formatPlaybackTime(item.positionMs)} / ${formatPlaybackTime(item.durationMs)}'
            : item.siteName;
        return Stack(
          children: [
            PosterCard(
              title: item.title,
              posterUrl: item.posterUrl,
              remarks: item.episodeName,
              subtitle: timeStr,
              progress: item.progress > 0 ? item.progress : 0.04,
              isPanSource: widget.sourceManager.isPanSiteKey(item.siteKey),
              onTap: () => widget.onResumeHistory(item),
            ),
            Positioned(
              top: 6,
              right: 6,
              child: _DeleteBadge(
                onTap: () async {
                  await widget.sourceManager.storage.removeWatchHistory(
                    item.vodKey,
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildFavoritesSliver(
    List<FavoriteItem> favorites,
    int columns,
    bool isWide,
  ) {
    if (favorites.isEmpty) {
      return const SliverToBoxAdapter(
        child: _LibraryEmptyState(
          icon: Icons.bookmark_border_rounded,
          text: '追剧列表为空，在影片详情页点击「收藏」即可加入',
        ),
      );
    }
    return SliverGrid.builder(
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        mainAxisSpacing: 18,
        crossAxisSpacing: isWide ? 16 : 12,
        childAspectRatio: isWide ? 0.50 : 0.46,
      ),
      itemCount: favorites.length,
      itemBuilder: (_, idx) {
        final fav = favorites[idx];
        return Stack(
          children: [
            PosterCard(
              title: fav.title,
              posterUrl: fav.posterUrl,
              remarks: fav.remarks,
              subtitle: fav.siteName,
              isPanSource: widget.sourceManager.isPanSiteKey(fav.siteKey),
              onTap: () => widget.onOpenDetail(
                VodItem(
                  id: fav.vodId,
                  siteKey: fav.siteKey,
                  siteName: fav.siteName,
                  title: fav.title,
                  posterUrl: fav.posterUrl,
                  remarks: fav.remarks,
                  year: fav.year,
                ),
              ),
            ),
            Positioned(
              top: 6,
              right: 6,
              child: _DeleteBadge(
                onTap: () async {
                  await widget.sourceManager.storage.removeFavorite(
                    fav.siteKey,
                    fav.vodId,
                  );
                  if (mounted) setState(() {});
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Frosted obsidian card shared by the heatmap / continue-watching blocks.

class _WatchTimeCard extends StatelessWidget {
  const _WatchTimeCard({required this.history, required this.favorites});
  final List<WatchHistoryItem> history; final List<FavoriteItem> favorites;
  @override Widget build(BuildContext context) {
    final ms = LibraryPage.totalWatchMs(history);
    final hours = ms / 3600000;
    final now = DateTime.now();
    final month = history.where((e){ if(e.updatedAt<=0) return false; final d=DateTime.fromMillisecondsSinceEpoch(e.updatedAt); return d.year==now.year&&d.month==now.month;}).toList();
    final done = history.where((e)=>e.progress>=0.98).length;
    return _GlassCard(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children:[
      const Row(children:[Icon(Icons.schedule_rounded,size:18,color:CupoColors.red),SizedBox(width:7),Text('观影时光',style:TextStyle(color:CupoColors.textPrimary,fontSize:14.5,fontWeight:FontWeight.w800))]),
      const SizedBox(height:10),
      Text('${hours.toStringAsFixed(1)} 小时', style:const TextStyle(color:CupoColors.red,fontSize:28,fontWeight:FontWeight.w900)),
      const SizedBox(height:6),
      Text('按断点进度统计', style:const TextStyle(color:CupoColors.textSecondary,fontSize:12.5)),
      const SizedBox(height:14),
      Row(children:[Expanded(child:_MiniStat(value:'${month.length}',label:'本月作品')),const SizedBox(width:10),Expanded(child:_MiniStat(value:'${history.length}',label:'累计作品'))]),
      const SizedBox(height:10),
      Row(children:[Expanded(child:_MiniStat(value:'$done',label:'看完作品')),const SizedBox(width:10),Expanded(child:_MiniStat(value:'${favorites.length}',label:'收藏作品'))]),
    ]));
  }
}
class _MiniStat extends StatelessWidget {
  const _MiniStat({required this.value, required this.label});
  final String value; final String label;
  @override Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.04), borderRadius: BorderRadius.circular(12), border: Border.all(color: CupoColors.hairline)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(value, style: const TextStyle(color: CupoColors.textPrimary, fontSize: 19, fontWeight: FontWeight.w900)),
      const SizedBox(height: 2),
      Text(label, style: const TextStyle(color: CupoColors.textMuted, fontSize: 11.5)),
    ]),
  );
}
class _TrackingCalendarCard extends StatefulWidget {
  const _TrackingCalendarCard({required this.history, required this.favorites, required this.onResume, required this.onOpenDetail});
  final List<WatchHistoryItem> history;
  final List<FavoriteItem> favorites;
  final ValueChanged<WatchHistoryItem> onResume;
  final ValueChanged<VodItem> onOpenDetail;
  @override State<_TrackingCalendarCard> createState()=>_TrackingCalendarCardState();
}
class _TrackingCalendarCardState extends State<_TrackingCalendarCard> {
  late DateTime _month = DateTime(DateTime.now().year, DateTime.now().month);
  @override Widget build(BuildContext context) {
    final byDay = LibraryPage.updateCalendarByDay(widget.history, widget.favorites, _month);
    final days = DateTime(_month.year, _month.month+1, 0).day;
    final firstWeekday = DateTime(_month.year,_month.month,1).weekday % 7;
    final now = DateTime.now();
    // v1.4.3 wide layout: left-aligned with the cards above/below
    // (was Center + 560 cap, floating narrow on Mac), wider cap and
    // taller cells on wide screens; phone keeps the compact 36dp row.
    return LayoutBuilder(builder: (context, constraints) {
      final wide = constraints.maxWidth >= 560;
      final cellHeight = wide ? 42.0 : 36.0;
      return _GlassCard(padding:const EdgeInsets.fromLTRB(14,10,14,12), child: Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment: CrossAxisAlignment.start, children:[
      Row(children:[const Icon(Icons.calendar_month_rounded,size:18,color:CupoColors.red),const SizedBox(width:7),const Text('追剧日历',style:TextStyle(color:CupoColors.textPrimary,fontSize:14.5,fontWeight:FontWeight.w800)),const Spacer(),
        IconButton(visualDensity:VisualDensity.compact,padding:EdgeInsets.zero,constraints:const BoxConstraints(minWidth:32,minHeight:32),icon:const Icon(Icons.chevron_left_rounded,color:CupoColors.textSecondary),onPressed:()=>setState(()=>_month=DateTime(_month.year,_month.month-1))),
        Text('${_month.month}月',style:const TextStyle(color:CupoColors.textPrimary,fontSize:17,fontWeight:FontWeight.w900)),Text(' ${_month.year}',style:const TextStyle(color:CupoColors.textMuted,fontSize:11,fontWeight:FontWeight.w600)),
        IconButton(visualDensity:VisualDensity.compact,padding:EdgeInsets.zero,constraints:const BoxConstraints(minWidth:32,minHeight:32),icon:const Icon(Icons.chevron_right_rounded,color:CupoColors.textSecondary),onPressed:()=>setState(()=>_month=DateTime(_month.year,_month.month+1)))]),
      const Padding(padding:EdgeInsets.only(left:25,top:1),child:Text('追的剧哪天更新 · 红点为更新日',style:TextStyle(color:CupoColors.textMuted,fontSize:11.5))),
      const SizedBox(height:4),
      Row(children:[for(final (wi,w) in ['日','一','二','三','四','五','六'].indexed) Expanded(child:Center(child:Text(w,style:TextStyle(color:(wi==0||wi==6)?CupoColors.red.withValues(alpha:0.75):CupoColors.textMuted,fontSize:11,fontWeight:FontWeight.w700))))]),
      const SizedBox(height:4),
      // v1.4.2 manual compact rows (36dp): GridView shrinkWrap left a
      // huge blank under the grid on device; rows size deterministically.
      for (var row = 0; row * 7 < firstWeekday + days; row++) ...[
        Row(children: [
          for (var col = 0; col < 7; col++) ...[
            if (col > 0) const SizedBox(width: 3),
            Expanded(child: SizedBox(height: cellHeight, child: Builder(builder: (_) {
              final i = row * 7 + col;
              if (i < firstWeekday || i >= firstWeekday + days) {
                return const SizedBox.shrink();
              }
              final day = i - firstWeekday + 1;
              final items = byDay[day] ?? const [];
              final isToday = _month.year == now.year &&
                  _month.month == now.month && day == now.day;
              final poster = items.isEmpty
                  ? ''
                  : (items.first.history?.posterUrl ??
                      items.first.favorite?.posterUrl ?? '');
              return GestureDetector(
                onTap: items.isEmpty ? null : () async {
                  final picked = await showDialog<int>(
                    context: context,
                    builder: (ctx) => CupoAlertDialog(
                      title: Text('${_month.month}月$day日更新 · ${items.length} 部'),
                      content: SizedBox(width: 320, child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var j = 0; j < items.length; j++)
                            ListTile(
                              title: Text(items[j].title, softWrap: true),
                              subtitle: Text(items[j].note, softWrap: true),
                              trailing: const Icon(Icons.play_arrow_rounded, color: CupoColors.red),
                              onTap: () => Navigator.of(ctx).pop(j),
                            ),
                        ],
                      )),
                      actions: [TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('关闭'))],
                    ),
                  );
                  if (picked == null) return;
                  final e = items[picked];
                  if (e.history != null) {
                    widget.onResume(e.history!);
                  } else if (e.favorite != null) {
                    final f = e.favorite!;
                    widget.onOpenDetail(VodItem(id: f.vodId, siteKey: f.siteKey, siteName: f.siteName, title: f.title, posterUrl: f.posterUrl, remarks: f.remarks, year: f.year));
                  }
                },
                child: Container(
                  decoration: BoxDecoration(
                    color: items.isEmpty ? Colors.white.withValues(alpha: 0.035) : const Color(0xFF1A0D10),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: isToday ? CupoColors.red : (items.isEmpty ? CupoColors.hairline : CupoColors.red.withValues(alpha: 0.45)),
                      width: isToday ? 1.5 : 1,
                    ),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Stack(fit: StackFit.expand, children: [
                      if (poster.isNotEmpty)
                        CachedNetworkImage(imageUrl: poster, fit: BoxFit.cover, errorWidget: (_, _, _) => const SizedBox.shrink()),
                      if (poster.isNotEmpty)
                        const DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0x66000000), Color(0xCC000000)]))),
                      // v1.4.3: today badge is an auto-width red pill
                      // (min 24x20, horizontal padding), never a fixed
                      // 17px circle — two-digit days like 29 overflowed
                      // the ring and the border pressed into the glyphs,
                      // worst with wider Mac fonts. White on red fill.
                      Positioned(left: 4, top: 3, child: Container(constraints: const BoxConstraints(minWidth: 24, minHeight: 20), padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2), alignment: Alignment.center, decoration: isToday ? BoxDecoration(color: CupoColors.red, borderRadius: BorderRadius.circular(10)) : null, child: Text('$day', softWrap: false, style: TextStyle(color: isToday ? Colors.white : CupoColors.textPrimary, fontSize: wide ? 12.5 : 11, height: 1.0, fontWeight: FontWeight.w800)))),
                      if (items.isNotEmpty)
                        Positioned(right: 4, top: 4, child: Container(width: 6, height: 6, decoration: const BoxDecoration(color: CupoColors.red, shape: BoxShape.circle))),
                      if (items.isNotEmpty)
                        Positioned(left: 4, bottom: 2, right: 4, child: Text(items.first.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 8.5, fontWeight: FontWeight.w600))),
                    ]),
                  ),
                ),
              );
            }))),
          ],
        ]),
        const SizedBox(height: 3),
      ],
      if(_month.year==now.year&&_month.month==now.month&&(byDay[now.day]?.isNotEmpty??false))
        Padding(padding:const EdgeInsets.only(top:8),child:Row(children:[Container(width:6,height:6,decoration:const BoxDecoration(color:CupoColors.red,shape:BoxShape.circle)),const SizedBox(width:6),Expanded(child:Text('今天更新 · ${byDay[now.day]!.map((e)=>e.title).join(' / ')}',maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:CupoColors.textSecondary,fontSize:12,fontWeight:FontWeight.w600)))])),
      if(byDay.isEmpty) const Padding(padding:EdgeInsets.only(top:6),child:Text('收藏或在看的剧会在这里按更新日排好',style:TextStyle(color:CupoColors.textMuted,fontSize:12))),
    ]));
    });
  }
}

class _GlassCard extends StatelessWidget {
  const _GlassCard({
    required this.child,
    this.padding = const EdgeInsets.all(16),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          width: double.infinity,
          padding: padding,
          decoration: BoxDecoration(
            color: CupoColors.surfaceGlass,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: CupoColors.hairline),
          ),
          child: child,
        ),
      ),
    );
  }
}

/// Last-70-days watch heatmap: 10 week columns x 7 weekday rows,
/// column-major from the oldest day (top-left) to today (bottom-right).
/// Cells are intentionally not focus stops (70 D-Pad stops would trap TV
/// navigation); each cell carries a tooltip/semantics label instead.
class _WatchHeatmapCard extends StatelessWidget {
  const _WatchHeatmapCard({required this.history});

  final List<WatchHistoryItem> history;

  static String _dateLabel(DateTime day) => '${day.month}月${day.day}日';

  static Color _cellColor(int count) {
    if (count <= 0) return Colors.white.withValues(alpha: 0.07);
    final alpha = switch (count) {
      1 => 0.35,
      2 => 0.55,
      3 => 0.78,
      _ => 1.0,
    };
    return CupoColors.red.withValues(alpha: alpha);
  }

  @override
  Widget build(BuildContext context) {
    final counts = LibraryPage.heatmapCounts(history);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final start = today.subtract(
      const Duration(days: LibraryPage.heatmapDays - 1),
    );
    final activeDays = counts.where((count) => count > 0).length;
    final totalTitles = counts.fold<int>(0, (sum, count) => sum + count);
    // Current streak: consecutive active days ending today (or yesterday,
    // so the streak does not read as broken before today's first play).
    var streak = 0;
    var cursor = counts.last > 0
        ? LibraryPage.heatmapDays - 1
        : LibraryPage.heatmapDays - 2;
    while (cursor >= 0 && counts[cursor] > 0) {
      streak++;
      cursor--;
    }

    final stats = <({String value, String label})>[
      (value: '$activeDays', label: '活跃天数'),
      (value: '$totalTitles', label: '观看作品'),
      (value: '$streak', label: '连续天数'),
    ];

    return _GlassCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.local_fire_department_rounded,
                size: 18,
                color: CupoColors.red,
              ),
              const SizedBox(width: 7),
              const Text(
                '观影热力图',
                style: TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 14.5,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(width: 8),
              const Text(
                '近 70 天',
                style: TextStyle(color: CupoColors.textMuted, fontSize: 12),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  totalTitles == 0
                      ? '暂无记录'
                      : '活跃 $activeDays 天 · $totalTitles 部',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: const TextStyle(
                    color: CupoColors.textSecondary,
                    fontSize: 12,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          LayoutBuilder(
            builder: (context, constraints) {
              const gap = 4.0;
              // Cap the cell so wide screens keep a compact GitHub-style
              // block instead of giant squares; stats fill the rest.
              final cell = constraints.maxWidth >= 560 ? 26.0 : min(32.0, (constraints.maxWidth - gap * 9) / 10);
              final grid = SizedBox(
                width: cell * 10 + gap * 9,
                child: Column(
                  children: [
                    for (var row = 0; row < 7; row++) ...[
                      if (row > 0) const SizedBox(height: gap),
                      Row(
                        children: [
                          for (var col = 0; col < 10; col++) ...[
                            if (col > 0) const SizedBox(width: gap),
                            _heatmapCell(
                              day: start.add(Duration(days: col * 7 + row)),
                              count: counts[col * 7 + row],
                              size: cell,
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              );
              if (constraints.maxWidth >= 560) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    grid,
                    const SizedBox(width: 28),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(children: [
                            for (var i = 0; i < stats.length; i++) ...[
                              if (i > 0) const SizedBox(width: 10),
                              Expanded(child: _MiniStat(value: stats[i].value, label: stats[i].label)),
                            ],
                          ]),
                          const SizedBox(height: 14),
                          const Text(
                            '每格为当天最后观看的作品数，按观影历史更新时间统计',
                            style: TextStyle(
                              color: CupoColors.textMuted,
                              fontSize: 11.5,
                              height: 1.45,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      for (final stat in stats) ...[
                        Expanded(
                          child: _HeatmapStat(
                            value: stat.value,
                            label: stat.label,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 14),
                  Center(child: grid),
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Text(
                _dateLabel(start),
                style: const TextStyle(
                  color: CupoColors.textMuted,
                  fontSize: 11,
                ),
              ),
              const Spacer(),
              const Text(
                '少',
                style: TextStyle(color: CupoColors.textMuted, fontSize: 11),
              ),
              const SizedBox(width: 5),
              for (final count in const [0, 1, 2, 3, 4]) ...[
                Container(
                  width: 11,
                  height: 11,
                  decoration: BoxDecoration(
                    color: _cellColor(count),
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
                const SizedBox(width: 4),
              ],
              const Text(
                '多',
                style: TextStyle(color: CupoColors.textMuted, fontSize: 11),
              ),
              const SizedBox(width: 12),
              Text(
                '今天 ${_dateLabel(today)}',
                style: const TextStyle(
                  color: CupoColors.textMuted,
                  fontSize: 11,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _heatmapCell({
    required DateTime day,
    required int count,
    required double size,
  }) {
    final label = count == 0
        ? '${_dateLabel(day)} · 未观看'
        : '${_dateLabel(day)} · $count 部';
    return Tooltip(
      message: label,
      child: Semantics(
        label: label,
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: _cellColor(count),
            borderRadius: BorderRadius.circular(size * 0.28),
            border: Border.all(
              color: count == 0
                  ? CupoColors.hairline
                  : CupoColors.red.withValues(alpha: 0.35),
            ),
          ),
        ),
      ),
    );
  }
}

class _HeatmapStat extends StatelessWidget {
  const _HeatmapStat({required this.value, required this.label});

  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: const TextStyle(
            color: CupoColors.textPrimary,
            fontSize: 20,
            fontWeight: FontWeight.w800,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 1),
        Text(
          label,
          style: const TextStyle(color: CupoColors.textMuted, fontSize: 11.5),
        ),
      ],
    );
  }
}

/// One half of the 待看/收藏 + 在看 dual cards; tapping switches the
/// segmented grid below to the matching list.
class _LibraryStatCard extends StatelessWidget {
  const _LibraryStatCard({
    super.key,
    required this.icon,
    required this.accent,
    required this.title,
    required this.count,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final Color accent;
  final String title;
  final int count;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      onTap: onTap,
      builder: (_, focused, hovered) => AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              accent.withValues(alpha: selected || focused ? 0.22 : 0.10),
              CupoColors.surfaceGlass,
            ],
          ),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: focused
                ? Colors.white
                : (selected
                      ? accent.withValues(alpha: 0.65)
                      : CupoColors.hairline),
            width: focused ? 2.0 : 1.0,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: accent.withValues(alpha: 0.4)),
                  ),
                  child: Icon(icon, size: 18, color: accent),
                ),
                const Spacer(),
                Text(
                  '$count',
                  style: const TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 24,
                    fontWeight: FontWeight.w800,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CupoColors.textSecondary,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One 继续观看 row: poster thumb, title/episode, red progress bar with
/// remaining time, and a sibling delete stop (not nested inside the row's
/// focus stop, so D-Pad traversal stays predictable).
class _ContinueWatchingRow extends StatelessWidget {
  const _ContinueWatchingRow({
    required this.item,
    required this.onTap,
    required this.onDelete,
  });

  final WatchHistoryItem item;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final remainingMs = item.durationMs - item.positionMs;
    final progressLabel = item.durationMs > 0 && item.positionMs > 0
        ? '已看 ${(item.progress * 100).round()}%'
              '${remainingMs > 0 ? ' · 还剩 ${formatPlaybackTime(remainingMs)}' : ''}'
        : (item.episodeName.isNotEmpty ? item.episodeName : item.siteName);
    final episodeLabel = [
      if (item.episodeName.isNotEmpty) item.episodeName,
      if (item.siteName.isNotEmpty) item.siteName,
    ].join(' · ');

    return Row(
      children: [
        Expanded(
          child: CupoFocusableBox(
            onTap: onTap,
            builder: (_, focused, hovered) => AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: focused
                    ? Colors.white.withValues(alpha: 0.08)
                    : (hovered
                          ? Colors.white.withValues(alpha: 0.04)
                          : Colors.transparent),
                borderRadius: BorderRadius.circular(13),
                border: Border.all(
                  color: focused ? Colors.white : Colors.transparent,
                  width: 1.6,
                ),
              ),
              child: Row(
                children: [
                  _PosterThumb(posterUrl: item.posterUrl),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          TitleCleaner.cleanTitle(item.title),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: focused
                                ? Colors.white
                                : CupoColors.textPrimary,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (episodeLabel.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            episodeLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: CupoColors.textSecondary,
                              fontSize: 12,
                            ),
                          ),
                        ],
                        const SizedBox(height: 7),
                        Row(
                          children: [
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(3),
                                child: LinearProgressIndicator(
                                  value: item.progress > 0
                                      ? item.progress
                                      : 0.04,
                                  minHeight: 4,
                                  color: CupoColors.red,
                                  backgroundColor: Colors.white.withValues(
                                    alpha: 0.12,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                progressLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: CupoColors.textMuted,
                                  fontSize: 11.5,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Icon(
                    Icons.play_circle_fill_rounded,
                    size: 30,
                    color: focused ? CupoColors.redHover : CupoColors.red,
                  ),
                ],
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(right: 10),
          child: _DeleteBadge(onTap: onDelete),
        ),
      ],
    );
  }
}

class _PosterThumb extends StatelessWidget {
  const _PosterThumb({required this.posterUrl});

  final String posterUrl;

  @override
  Widget build(BuildContext context) {
    final url = posterUrl.trim();
    final placeholder = Container(
      color: CupoColors.surfaceElevated,
      alignment: Alignment.center,
      child: const Icon(
        Icons.movie_outlined,
        size: 20,
        color: CupoColors.textMuted,
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: 44,
        height: 62,
        child: PosterUrlSanitizer.isPlaceholderUrl(url)
            ? placeholder
            : CachedNetworkImage(
                imageUrl: url,
                httpHeaders: MediaMetaService.imageHeadersFor(url),
                fit: BoxFit.cover,
                placeholder: (_, _) => placeholder,
                errorWidget: (_, _, _) => placeholder,
              ),
      ),
    );
  }
}

class _DeleteBadge extends StatelessWidget {
  const _DeleteBadge({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      onTap: onTap,
      builder: (_, focused, hovered) => Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: focused ? CupoColors.red : const Color(0xCC0A0B0E),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: focused ? Colors.white : CupoColors.hairline,
            width: focused ? 1.8 : 1.0,
          ),
        ),
        child: const Icon(
          Icons.close_rounded,
          size: 14,
          color: CupoColors.textPrimary,
        ),
      ),
    );
  }
}

class _LibraryEmptyState extends StatelessWidget {
  const _LibraryEmptyState({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 46, color: CupoColors.textMuted),
            const SizedBox(height: 10),
            Text(
              text,
              textAlign: TextAlign.center,
              style: const TextStyle(color: CupoColors.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}
