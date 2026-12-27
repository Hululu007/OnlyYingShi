/// Aggregate search across ALL enabled sites.
///
/// Root cause of "九十多个站点只搜索出这几个": v1.0.6 capped the
/// aggregate at the first 12 sites, so most of the bundle's ~97
/// sites were never asked. This engine searches every enabled site
/// through a bounded concurrency pool, streams results as they
/// arrive (no waiting for the slowest site), times each site out
/// individually, reports x/total progress and supports cancel.
/// Info/audio sites (Douban, radio, music, novel, comic) are
/// skipped up front and counted, so progress stays honest.
library;

import 'dart:async';

import '../models.dart';
import 'cat_client.dart';

class SiteSearchHit {
  const SiteSearchHit(this.site, this.item);
  final CatSite site;
  final VodItem item;
}

class SearchProgress {
  const SearchProgress({
    required this.done,
    required this.total,
    required this.skipped,
    required this.hits,
    required this.finished,
  });

  /// Sites that have answered (success, empty or timeout).
  final int done;

  /// All enabled sites, including skipped ones.
  final int total;

  /// Info/audio sites skipped without asking.
  final int skipped;

  /// Hits so far, best first.
  final List<SiteSearchHit> hits;
  final bool finished;
}

/// Sites that never carry playable video: skip instead of wasting
/// a timeout slot on them.
bool isNonVideoSite(CatSite s) {
  final name = s.name;
  final key = s.key.toLowerCase();
  const nameMarks = ['豆瓣', '资讯', '电台', '音频', '音乐', '小说', '漫画', '听书', '广播'];
  const keyMarks = [
    'douban',
    'music',
    'audio',
    'novel',
    'comic',
    'radio',
    'read',
  ];
  return nameMarks.any(name.contains) || keyMarks.any(key.contains);
}

/// Exact-title first, then contains, poster, non-generic.
int hitScore(String keyword, SiteSearchHit h) =>
    searchScore(keyword, h.item.name, h.item.pic) +
    (h.item.name.trim() == keyword.trim() ? 1000 : 0);

List<SiteSearchHit> sortHits(String keyword, List<SiteSearchHit> hits) {
  final out = [...hits];
  out.sort((a, b) => hitScore(keyword, b).compareTo(hitScore(keyword, a)));
  return out;
}

/// Sites that ate a full timeout are skipped for 10 minutes
/// (UnBox-style), so repeat searches stay fast.
final _timeoutBlacklist = <String, DateTime>{};

class AggregateSearch {
  AggregateSearch(this.client);
  final CatClient client;
  bool _cancelled = false;

  void cancel() => _cancelled = true;
  bool get cancelled => _cancelled;

  /// Search [sites] for [keyword]. Emits a [SearchProgress] after
  /// every site answers; the last emission has finished=true.
  /// [requireTitleMatch] keeps only hits whose name contains the
  /// keyword (detail-page alternatives); the search page keeps all
  /// non-generic hits.
  Stream<SearchProgress> run(
    List<CatSite> sites,
    String keyword, {
    int concurrency = 16,
    Duration siteTimeout = const Duration(seconds: 12),
    bool requireTitleMatch = false,
  }) async* {
    _cancelled = false;
    final total = sites.length;
    final queue = <CatSite>[];
    var skipped = 0;
    final now = DateTime.now();
    _timeoutBlacklist.removeWhere((_, until) => until.isBefore(now));
    for (final s in sites) {
      if (isNonVideoSite(s) || _timeoutBlacklist.containsKey(s.key)) {
        skipped++;
      } else {
        queue.add(s);
      }
    }
    var done = 0;
    final hits = <SiteSearchHit>[];
    final seen = <String>{};

    SearchProgress snapshot(bool finished) => SearchProgress(
      done: done,
      total: total,
      skipped: skipped,
      hits: sortHits(keyword, hits),
      finished: finished,
    );

    yield snapshot(false);

    var index = 0;
    final completions = StreamController<void>();
    var active = 0;

    Future<void> worker() async {
      while (!_cancelled) {
        if (index >= queue.length) return;
        final site = queue[index++];
        active++;
        try {
          final items = await client.search(
            site,
            keyword,
            timeout: siteTimeout,
          );
          for (final it in items) {
            if (isGenericVodName(it.name)) continue;
            if (requireTitleMatch && !it.name.contains(keyword)) continue;
            final dedupe = '${site.key}|${it.id}|${it.name}';
            if (seen.add(dedupe)) hits.add(SiteSearchHit(site, it));
          }
        } on TimeoutException {
          _timeoutBlacklist[site.key] = DateTime.now().add(
            const Duration(minutes: 10),
          );
        } catch (_) {
          // One slow/dead site must not sink the aggregate.
        }
        active--;
        done++;
        if (!completions.isClosed) completions.add(null);
      }
    }

    final workers = <Future<void>>[
      for (var i = 0; i < concurrency && i < queue.length; i++) worker(),
    ];
    var workersDone = false;
    unawaited(
      Future.wait(workers).then((_) {
        workersDone = true;
        if (!completions.isClosed) completions.add(null);
      }),
    );

    await for (final _ in completions.stream) {
      yield snapshot(false);
      if (workersDone && active == 0) break;
      if (_cancelled) break;
    }
    await completions.close();
    yield snapshot(true);
  }
}

void unawaited(Future<void> f) {}
