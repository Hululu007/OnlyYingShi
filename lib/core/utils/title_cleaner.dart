class ParsedTitle {
  const ParsedTitle({
    required this.cleanTitle,
    required this.year,
    required this.season,
    required this.cacheKey,
  });

  final String cleanTitle;
  final String year;
  final String season;
  final String cacheKey;
}

/// Faithful cross-platform Dart port of CupO TV's battle-tested title/remark cleaner.
abstract final class TitleCleaner {
  static final RegExp _yearPattern = RegExp(
    r'(?:^|[\s(\[（【\-_/·])((?:19|20)\d{2})(?:$|[\s)\]）】\-_/·年])',
  );
  static final RegExp _seasonPattern = RegExp(
    r'(第[一二三四五六七八九十\d]+季|S\d{1,2}|Season\s*\d+)',
    caseSensitive: false,
  );
  static final RegExp _bracketNoise = RegExp(
    r'[\[【(（<《][^\]】)）>》]*(?:4K|2160P|1080P|720P|HDR|DV|杜比|高码|蓝光|原盘|国语|粤语|中字|双语|抢先|TC|TS|HD|BD|WEB|更新|全\d+集|完结|未删减|修复|重制|加长|无水印|独播|臻彩|高帧|60帧|扫码|夸父|夸克|阿里|UC|网盘|测速|线路|弹幕)[^\]】)）>》]*[\]】)）>》]',
    caseSensitive: false,
  );
  static final RegExp _angleTag = RegExp(r'<[^>]*>');
  static final RegExp _squareTag = RegExp(r'[【\[][^】\]]*[】\]]');
  static final RegExp _parenNoise = RegExp(
    r'[（(][^）)]*(?:修复|扫码|更新|公告|线路|网盘|测速|备用|防走丢|切勿|推荐)[^）)]*[）)]',
  );
  static final RegExp _trailingNoise = RegExp(
    r'(?:[\s\-_/|·]+(?:(?:4K|2160P|1080P|720P|HDR\d*|DV|高码率?|蓝光|原盘|国语|粤语|中字|双语|中英|抢先版?|HD|BD|WEB-?DL|更新至?\d+集?|全\d+集|已?完结|未删减版?|高清|超清|臻彩|杜比视界|60帧)+))+\s*$',
    caseSensitive: false,
  );
  static final RegExp _trailingYear = RegExp(
    r'\s*[(（]\s*(?:19|20)\d{2}\s*[)）]\s*$',
  );
  static final RegExp _zeroRemark = RegExp(
    r'^(?:(?:评分|豆瓣评分|豆瓣|TMDB|IMDb|热度)?\s*[:：]?\s*★?\s*0+(?:\.0+)?\s*(?:分|集)?|更新至?0+集?|第0+集|null|none|n/a|nan|暂无|未知|-+|—+)$',
    caseSensitive: false,
  );
  static final RegExp _pureRatingRemark = RegExp(
    r'^(?:(?:豆瓣|评分|IMDb|TMDB)?\s*[:：]?\s*★?\s*(?:\d(?:\.\d{1,2})?|10(?:\.0{1,2})?)\s*分?)$',
    caseSensitive: false,
  );

  /// A rating segment explicitly labelled by 豆瓣/评分/IMDb/TMDB or a star,
  /// e.g. `豆瓣评分：8.5`, `评分 8.5分`, `★8.5`. Bare numbers never match, so
  /// episode counts (`更新至12集`) can never be mistaken for a score.
  static final RegExp _labelledScorePattern = RegExp(
    r'(?:豆瓣评分|豆瓣|评分|IMDb|TMDB)\s*[:：]?\s*★?\s*(10(?:\.0{1,2})?|\d(?:\.\d{1,2})?)\s*分?|★\s*(10(?:\.0{1,2})?|\d(?:\.\d{1,2})?)\s*分?',
    caseSensitive: false,
  );
  static final RegExp _remarkEdgeSep = RegExp(
    r'^[\s/|·,，、:：\-—_]+|[\s/|·,，、:：\-—_]+$',
  );
  static final RegExp _siteSep = RegExp(r'\s*[|｜]\s*');
  static final RegExp _keyStrip = RegExp(
    r'''[\s\p{P}\p{S}：:，,。·—\-_！？!？（）()\[\]【】《》<>"'“”‘’]+''',
    unicode: true,
  );
  static final RegExp _multiSpace = RegExp(r'\s{2,}');
  static final RegExp _edgeDecor = RegExp(r'^[\-_/|·\s]+|[\-_/|·\s]+$');
  static final RegExp _naturalToken = RegExp(r'(\d+|\D+)');

  static ParsedTitle parse(String rawTitle, [String rawYear = '']) {
    final s = rawTitle.trim();
    var year = extractYear(rawYear);
    if (year.isEmpty) year = extractYear(s);

    var season = '';
    final sm = _seasonPattern.firstMatch(s);
    if (sm != null) season = (sm.group(1) ?? '').trim();

    var cleaned = cleanTitle(s);
    if (cleaned.isEmpty) cleaned = s;

    final norm = normalizeKey(cleaned);
    final key = '$norm|$year';
    return ParsedTitle(
      cleanTitle: cleaned,
      year: year,
      season: season,
      cacheKey: key,
    );
  }

  static String cleanTitle(String raw) {
    if (raw.trim().isEmpty) return '';
    var s = raw.trim();
    s = s.replaceAll(_angleTag, ' ');
    s = s.replaceAll(_bracketNoise, ' ');
    s = s.replaceAll(_parenNoise, ' ');
    s = s.replaceAll(_trailingYear, '');
    s = s.replaceAll(_trailingNoise, '');
    s = s.replaceAll(_trailingYear, '');
    s = s.replaceAll(_multiSpace, ' ').trim();
    s = s.replaceAll(_edgeDecor, '').trim();
    return s.isEmpty ? raw.trim() : s;
  }

  /// Cleans a media title specifically for Douban / TMDB metadata lookup.
  static String cleanTitleForDouban(String raw) {
    return cleanTitle(raw);
  }

  static String cleanSiteName(String raw) {
    if (raw.trim().isEmpty) return '';
    var s = raw.trim();
    s = s.replaceAll(_angleTag, ' ');
    s = s.replaceAll(_parenNoise, ' ');
    s = s.replaceAll(_squareTag, ' ');
    final parts = s.split(_siteSep);
    var best = '';
    for (final p in parts) {
      final t = p.trim();
      if (t.isNotEmpty) {
        best = t;
        break;
      }
    }
    best = best.replaceAll(_multiSpace, ' ').replaceAll(_edgeDecor, '').trim();
    // Strip leading emoji/symbol prefixes (☁️⭐📌) — the rail already
    // renders its own type icon, the prefix only ate a line.
    best = best
        .replaceFirst(RegExp(r'^[^\u4e00-\u9fffA-Za-z0-9]+'), '')
        .trim();
    if (best.isEmpty) {
      best = raw.replaceAll(_angleTag, '').trim();
    }
    return best;
  }

  /// Strips HTML/angle tags, suppresses garbage zero badges (`0`, `0.0`,
  /// `评分: 0`, `豆瓣: 0`) and removes any labelled rating segment
  /// (`豆瓣评分：8.5 更新至12集` -> `更新至12集`, `评分：8.5` -> ``).
  ///
  /// The rating itself is shown separately as a score badge via
  /// [extractScore]; leaving it in the remark made poster cards render a
  /// truncated `评分…` instead of the real number.
  static String cleanRemarks(String raw) {
    if (raw.trim().isEmpty) return '';
    var s = raw.trim().replaceAll(_angleTag, '').trim();
    if (!isValidRemark(s)) return '';
    if (_pureRatingRemark.hasMatch(s)) return '';
    s = s.replaceAll(_labelledScorePattern, ' ');
    s = s.replaceAll(_multiSpace, ' ').replaceAll(_remarkEdgeSep, '').trim();
    if (!isValidRemark(s)) return '';
    return s;
  }

  /// Short badge text for poster corners: refine long remarks to a
  /// complete short label instead of letting the badge ellipsize them
  /// (`更新至12集` -> `更新12集`, `4K HDR 杜比视界` -> `4K HDR`,
  /// `IMDb 8.5` -> `` handled by score badge, `2026年` -> `2026`).
  /// Returns '' when nothing badge-worthy remains.
  static String shortBadgeRemark(String raw) {
    var s = cleanRemarks(raw);
    if (s.isEmpty) return '';
    final ep = RegExp(r'(?:更新至|更新到|更至|第)\s*(\d+)\s*集').firstMatch(s);
    if (ep != null) return '更新${ep.group(1)}集';
    final all = RegExp(r'全\s*(\d+)\s*集').firstMatch(s);
    if (all != null) return '全${all.group(1)}集';
    if (s.contains('完结') || s.contains('已完结')) return '已完结';
    final quality = <String>[
      for (final q in ['4K', 'HDR', '杜比视界', '蓝光', '1080P', '720P', 'HD'])
        if (s.toUpperCase().contains(q)) q,
    ];
    if (quality.isNotEmpty) return quality.take(2).join(' ');
    final year = RegExp(r'(19|20)\d{2}').firstMatch(s);
    // Drop rating-source noise (IMDb/豆瓣 + number) — score badge owns it.
    s = s.replaceAll(RegExp(r'(IMDb|豆瓣|评分)\s*[:：]?\s*[0-9.]*', caseSensitive: false), ' ');
    s = s.replaceAll(_multiSpace, ' ').replaceAll(_remarkEdgeSep, '').trim();
    if (s.isEmpty) return year?.group(0) ?? '';
    if (year != null && s.startsWith(year.group(0)!)) return year.group(0)!;
    if (s.length <= 7) return s;
    if (year != null) return year.group(0)!;
    // First token only, capped — a complete short word, never `…`.
    final token = s.split(RegExp(r'[\s/|,，、·]+')).first.trim();
    return token.length <= 7 ? token : token.substring(0, 7);
  }

  static bool isValidRemark(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return false;
    return !_zeroRemark.hasMatch(s);
  }

  static bool isPureRatingRemark(String raw) {
    if (raw.trim().isEmpty) return false;
    final s = raw.trim().replaceAll(_angleTag, '').trim();
    return s.isNotEmpty && _pureRatingRemark.hasMatch(s);
  }

  /// Returns true when [remarks] duplicates [genres] (for example,
  /// `genres: ['剧情', '爱情']` and `remarks: '剧情 爱情'` or `'剧情/爱情'`).
  static bool isDuplicateRemarks(String remarks, Iterable<String> genres) {
    final cleaned = cleanRemarks(remarks).trim();
    if (cleaned.isEmpty) return true;
    final normalizedGenres = genres
        .expand((g) => g.split(RegExp(r'[\s/|,，、·]+')))
        .map((g) => g.trim().toLowerCase())
        .where((g) => g.isNotEmpty)
        .toList();
    if (normalizedGenres.isEmpty) return false;
    final genreSet = normalizedGenres.toSet();
    final joined = normalizedGenres.join(' ');
    if (cleaned.toLowerCase() == joined) return true;
    final tokens = cleaned
        .split(RegExp(r'[\s/|,，、·]+'))
        .map((t) => t.trim().toLowerCase())
        .where((t) => t.isNotEmpty)
        .toList();
    if (tokens.isEmpty) return true;
    return tokens.every(genreSet.contains);
  }

  /// Extracts a valid score in `(0.05, 10.0]`, returning `null` for `0` /
  /// `0.0` / invalid text. Only a whole-string number, a whole-string pure
  /// rating, or an explicitly labelled rating segment (`豆瓣评分：8.5`,
  /// `★8.5`) counts — a bare number inside an episode remark
  /// (`更新至12集 评分8.5` must yield 8.5, never 1 from `12`) is ignored.
  static double? extractScore(String raw) {
    if (raw.trim().isEmpty) return null;
    final s = raw.trim().replaceAll(_angleTag, '').trim();
    if (s.isEmpty || _zeroRemark.hasMatch(s)) return null;

    double? valid(double? v) => (v != null && v > 0.05 && v <= 10.0) ? v : null;

    // Direct numeric check first (`8.9`).
    final direct = double.tryParse(s);
    if (direct != null) return valid(direct);

    // Explicitly labelled rating anywhere in the text.
    final labelled = _labelledScorePattern.firstMatch(s);
    if (labelled != null) {
      return valid(
        double.tryParse(labelled.group(1) ?? labelled.group(2) ?? ''),
      );
    }

    // Whole-string pure rating without a label (`8.9分`).
    if (_pureRatingRemark.hasMatch(s)) {
      final num = RegExp(r'(10(?:\.0{1,2})?|\d(?:\.\d{1,2})?)').firstMatch(s);
      return valid(double.tryParse(num?.group(1) ?? ''));
    }
    return null;
  }

  static String extractYear(String text) {
    if (text.trim().isEmpty) return '';
    final m = _yearPattern.firstMatch(text.trim());
    return m?.group(1) ?? '';
  }

  static String normalizeKey(String title) {
    if (title.trim().isEmpty) return '';
    return title.toLowerCase().replaceAll(_keyStrip, '');
  }

  /// Score at/above which a title counts as 高相关 to the keyword.
  static const double highRelevanceThreshold = 85;

  /// Score at/above which a title counts as an exact (同名) match.
  static const double exactRelevanceThreshold = 99.5;

  static final RegExp _relevanceSeason = RegExp(
    r'第[一二三四五六七八九十百\d]+[季部]|season\d+|s\d{1,2}(?=$|e\d+)',
  );
  static final RegExp _relevanceYear = RegExp(r'(?:19|20)\d{2}');
  static final RegExp _relevanceEditionSuffix = RegExp(
    r'(?:导演剪辑版|完整版|加长版|未删减版|修复版|重制版|国语版|粤语版|中字版|双语版|抢先版|剧场版|特别版|终极版|收藏版|蓝光版|高清版)+$',
  );
  static final RegExp _leadingArticle = RegExp(
    r'^(?:the|a|an)\s+',
    caseSensitive: false,
  );

  /// Normalized key used only for relevance comparison: cleaned title with
  /// punctuation/space removed and season (`第二季`/`S02`), year and edition
  /// (`完整版`) decorations stripped, so `庆余年第二季` compares equal to
  /// `庆余年` while a genuinely different work (`天赋异禀` vs `天赋`) does not.
  static String relevanceKey(String raw) {
    var s = cleanTitle(raw).replaceAll(_leadingArticle, '');
    var key = normalizeKey(s);
    final stripped = key
        .replaceAll(_relevanceSeason, '')
        .replaceAll(_relevanceYear, '')
        .replaceAll(_relevanceEditionSuffix, '');
    // Never strip a title down to nothing (`2012` the film stays `2012`).
    if (stripped.isNotEmpty) key = stripped;
    return key;
  }

  /// Relevance of [title] to [keyword] in `[0, 100]` on normalized keys:
  /// exact 同名 = 100; one title is the other's prefix (main title /
  /// sequel, length-ratio scaled) = 70–96; plain containment = 58–86;
  /// otherwise character-bigram overlap, capped below 55 so fuzzy site
  /// noise (`天赋` -> `末日不对劲` / `COMPASS`, score 0) never looks related.
  static double titleRelevanceScore(String keyword, String title) {
    final k = relevanceKey(keyword);
    final t = relevanceKey(title);
    if (k.isEmpty || t.isEmpty) return 0;
    if (k == t) return 100;
    final kRunes = k.runes.toList();
    final tRunes = t.runes.toList();
    final ratio =
        (kRunes.length < tRunes.length ? kRunes.length : tRunes.length) /
        (kRunes.length > tRunes.length ? kRunes.length : tRunes.length);
    if (t.startsWith(k) || k.startsWith(t)) {
      return 70 + 26 * ratio;
    }
    if (t.contains(k) || k.contains(t)) {
      return 58 + 28 * ratio;
    }
    Set<String> bigrams(List<int> runes) {
      if (runes.length < 2) {
        return {for (final r in runes) String.fromCharCode(r)};
      }
      return {
        for (var i = 0; i + 1 < runes.length; i++)
          String.fromCharCodes([runes[i], runes[i + 1]]),
      };
    }

    final kb = bigrams(kRunes);
    final tb = bigrams(tRunes);
    if (kb.isEmpty || tb.isEmpty) return 0;
    final overlap = kb.intersection(tb).length;
    final dice = 2 * overlap / (kb.length + tb.length);
    return dice * 54;
  }

  static bool isExactTitleMatch(String keyword, String title) =>
      titleRelevanceScore(keyword, title) >= exactRelevanceThreshold;

  static bool isHighRelevanceTitle(String keyword, String title) =>
      titleRelevanceScore(keyword, title) >= highRelevanceThreshold;

  /// Identifies cloud-drive / pan-directory sites so aggregate search can prioritize them.
  static bool isPanPreferredSite(String siteName, String siteKey) {
    final combinedName = siteName.trim();
    final lowerKey = siteKey.toLowerCase();
    final lowerName = combinedName.toLowerCase();

    const chineseKeywords = [
      '玩偶',
      '木偶',
      '蜡笔',
      '欧歌',
      '小米',
      '二小',
      '网盘',
      '夸克',
      '云盘',
      '4k',
      '至臻',
      '闪电',
      '虎斑',
    ];
    for (final kw in chineseKeywords) {
      if (lowerName.contains(kw) || lowerKey.contains(kw)) return true;
    }

    const asciiKeywords = [
      'wogg',
      'wanou',
      'mogg',
      'labi',
      'ouge',
      'xiaomi',
      'erxiao',
      'quark',
      'ucpan',
      'pan',
    ];
    for (final kw in asciiKeywords) {
      if (lowerKey.contains(kw)) return true;
    }
    return false;
  }

  /// Normalizes messy cast/director strings containing `///`, `//`, commas, or
  /// leading/trailing slashes into clean `A / B / C` format.
  static String cleanPeopleList(String raw) {
    if (raw.trim().isEmpty) return '';
    final parts = raw
        .split(RegExp(r'[/／,，、|｜]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return parts.join(' / ');
  }

  /// Natural episode order comparator (`第2集` < `第10集`, `E02` < `E10`, `S01E02` < `S01E10`).
  static int naturalEpisodeCompare(String a, String b) {
    final tokensA = _naturalToken
        .allMatches(a)
        .map((m) => m.group(0)!)
        .toList();
    final tokensB = _naturalToken
        .allMatches(b)
        .map((m) => m.group(0)!)
        .toList();
    final minLen = tokensA.length < tokensB.length
        ? tokensA.length
        : tokensB.length;
    for (var i = 0; i < minLen; i++) {
      final ta = tokensA[i];
      final tb = tokensB[i];
      final numA = int.tryParse(ta);
      final numB = int.tryParse(tb);
      if (numA != null && numB != null) {
        if (numA != numB) return numA.compareTo(numB);
        if (ta.length != tb.length) return ta.length.compareTo(tb.length);
      } else {
        final cmp = ta.toLowerCase().compareTo(tb.toLowerCase());
        if (cmp != 0) return cmp;
      }
    }
    return tokensA.length.compareTo(tokensB.length);
  }

  /// Extracts a concise primary title when a Douban/source title contains a
  /// colon/dash/parenthetical subtitle (e.g. `坠落2：死点` -> `坠落2`).
  /// Returns `null` if no meaningful shorter main title can be derived.
  static String? extractMainTitleFallback(String keyword) {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) return null;
    final match = RegExp(r'[：:]|\s+[-—·]\s+|[（(]').firstMatch(trimmed);
    if (match == null) return null;
    final prefix = trimmed.substring(0, match.start).trim();
    if (prefix.length < 2 || prefix == trimmed) return null;
    return prefix;
  }
}
