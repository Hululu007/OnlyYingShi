import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';
import 'package:only_yingshi/core/storage/storage_service.dart';
import 'package:only_yingshi/ui/widgets/danmaku_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('DanmakuParser Bilibili XML', () {
    test('parses modes, colors, sizes, entities and sorts by time', () {
      const xml = '''
<?xml version="1.0" encoding="UTF-8"?>
<i>
  <chatserver>chat.bilibili.com</chatserver>
  <d p="12.5,1,25,16777215,1700000000,0,uid1,1001">滚动弹幕</d>
  <d p="3.0,5,18,16711680,1700000000,0,uid2,1002">顶部 &amp; 红色</d>
  <d p="8.0,4,36,255,1700000000,0,uid3,1003">底部蓝色</d>
  <d p="9.0,6,25,65280,1700000000,0,uid4,1004">逆向</d>
  <d p="bad,1,25,0,0,0,u,1005">坏时间</d>
  <d p="10.0,1,25,0,0,0,u,1006">   </d>
</i>''';
      final result = DanmakuParser.parseDetailed(xml);
      expect(result.format, DanmakuPayloadFormat.bilibiliXml);
      expect(result.items, hasLength(4));
      expect(result.items[0].text, '顶部 & 红色');
      expect(result.items[0].mode, DanmakuMode.top);
      expect(result.items[0].colorArgb, 0xFFFF0000);
      expect(result.items[0].fontScale, closeTo(0.85, 0.001));
      expect(result.items[1].mode, DanmakuMode.bottom);
      expect(result.items[1].colorArgb, 0xFF0000FF);
      expect(result.items[2].mode, DanmakuMode.reverse);
      expect(result.items[3].mode, DanmakuMode.scroll);
      expect(result.items[3].time, const Duration(milliseconds: 12500));
      expect(result.items[3].id, '1001');
      expect(result.skipped, greaterThanOrEqualTo(2));
    });

    test('salvages rows from malformed XML', () {
      const broken =
          '<i><d p="1.0,1,25,16777215,0,0,u,1">第一条</d>'
          '<d p="2.0,5,25,16777215,0,0,u,2">第二条 &lt;3</d><unclosed>';
      final items = DanmakuParser.parse(broken);
      expect(items.map((e) => e.text), ['第一条', '第二条 <3']);
      expect(items[1].mode, DanmakuMode.top);
    });

    test('dedupes and caps', () {
      final rows = List.generate(
        50,
        (i) => '<d p="${i % 5}.0,1,25,16777215,0,0,u,$i">重复</d>',
      ).join();
      final items = DanmakuParser.parse('<i>$rows</i>', maxItems: 3);
      expect(items, hasLength(3));
    });
  });

  group('DanmakuParser JSON', () {
    test('DanDanPlay p/m comments', () {
      final items = DanmakuParser.parse({
        'count': 2,
        'comments': [
          {'cid': 11, 'p': '5.5,1,16777215,uid', 'm': '前方高能'},
          {'cid': 12, 'p': '6.0,5,16711680,uid', 'm': '顶部'},
        ],
      });
      expect(items, hasLength(2));
      expect(items[0].text, '前方高能');
      expect(items[0].id, '11');
      expect(items[1].mode, DanmakuMode.top);
      expect(items[1].colorArgb, 0xFFFF0000);
    });

    test('generic objects with aliases, clock time and hex color', () {
      final items = DanmakuParser.parse(
        jsonEncode({
          'data': [
            {
              'time': '01:23.5',
              'text': '时钟时间',
              'color': '#00FF00',
              'mode': 'bottom',
            },
            {'stime': 2000, 'content': '毫秒字段', 'colour': 'rgb(0,0,255)'},
            {'timeMs': 3000, 'message': '显式毫秒', 'type': 1, 'color': 16776960},
            {'offset': '4s', 'msg': '后缀秒', 'type': 2},
          ],
        }),
      );
      expect(items, hasLength(4));
      final byText = {for (final item in items) item.text: item};
      expect(
        byText['时钟时间']!.time,
        const Duration(minutes: 1, seconds: 23, milliseconds: 500),
      );
      expect(byText['时钟时间']!.mode, DanmakuMode.bottom);
      expect(byText['时钟时间']!.colorArgb, 0xFF00FF00);
      // 2000 bare seconds is > 6h? No: 2000s stays seconds... except the
      // heuristic only kicks in above 21600. Verify explicit behavior:
      expect(byText['毫秒字段']!.time, const Duration(seconds: 2000));
      expect(byText['显式毫秒']!.time, const Duration(seconds: 3));
      expect(byText['显式毫秒']!.mode, DanmakuMode.top); // type 1 = DPlayer top
      expect(byText['后缀秒']!.time, const Duration(seconds: 4));
      expect(byText['后缀秒']!.mode, DanmakuMode.bottom);
    });

    test('millisecond heuristic for implausibly large bare numbers', () {
      final items = DanmakuParser.parse([
        {'time': 90500, 'text': '九十秒'},
      ]);
      expect(items.single.time, const Duration(milliseconds: 90500));
    });

    test('DPlayer rows', () {
      final items = DanmakuParser.parse({
        'code': 0,
        'data': [
          [1.5, 0, 16777215, 'alice', '滚动'],
          [2.5, 1, 16711680, 'bob', '顶部'],
          [3.5, 2, 255, 'carol', '底部'],
        ],
      });
      expect(items.map((e) => e.mode), [
        DanmakuMode.scroll,
        DanmakuMode.top,
        DanmakuMode.bottom,
      ]);
      expect(items[1].colorArgb, 0xFFFF0000);
    });

    test('nested wrappers, JSONP and garbage tolerance', () {
      expect(
        DanmakuParser.parse('callback([{"time":1,"text":"jsonp"}]);')
            .single
            .text,
        'jsonp',
      );
      expect(DanmakuParser.parse('not danmaku at all'), isEmpty);
      expect(DanmakuParser.parse(null), isEmpty);
      expect(DanmakuParser.parse('<html><body>404</body></html>'), isEmpty);
      final nested = DanmakuParser.parse({
        'result': {
          'list': [
            {'time': 1, 'text': '嵌套'},
          ],
        },
      });
      expect(nested.single.text, '嵌套');
    });

    test('mode encoding override', () {
      final payload = [
        {'time': 1, 'text': 'x', 'mode': 1},
      ];
      expect(DanmakuParser.parse(payload).single.mode, DanmakuMode.scroll);
      expect(
        DanmakuParser.parse(
          payload,
          modeEncoding: DanmakuModeEncoding.dplayer,
        ).single.mode,
        DanmakuMode.top,
      );
    });

    test('ASS dialogue with position hints', () {
      const ass = '''
[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:05.00,0:00:09.00,Default,,0,0,0,,{\\an8}顶部字幕
Dialogue: 0,0:00:07.00,0:00:11.00,Default,,0,0,0,,普通一行
''';
      final items = DanmakuParser.parse(ass);
      expect(items, hasLength(2));
      expect(items[0].mode, DanmakuMode.top);
      expect(items[0].time, const Duration(seconds: 5));
    });

    test('color parsing variants', () {
      expect(DanmakuParser.parseColorValue('#F00'), 0xFFFF0000);
      expect(DanmakuParser.parseColorValue('0x00FF00'), 0xFF00FF00);
      expect(DanmakuParser.parseColorValue('255'), 0xFF0000FF);
      // Bilibili decimal color string must not be read as hex.
      expect(DanmakuParser.parseColorValue('16711680'), 0xFFFF0000);
      expect(DanmakuParser.parseColorValue('FF0000'), 0xFFFF0000);
      expect(DanmakuParser.parseColorValue('red'), 0xFFFF0000);
      expect(DanmakuParser.parseColorValue('nope'), isNull);
      expect(DanmakuParser.parseColorValue(null), isNull);
    });
  });

  group('DanmakuSettings', () {
    test('normalizes and clamps', () {
      const settings = DanmakuSettings(
        opacity: 5,
        fontSize: 100,
        speed: 0.01,
        blockedWords: [' 广告 ', '广告', '', '剧透'],
        maxOnScreen: 9999,
      );
      final normalized = settings.normalized();
      expect(normalized.opacity, 1.0);
      expect(normalized.fontSize, 24);
      expect(normalized.speed, 0.5);
      expect(normalized.blockedWords, ['广告', '剧透']);
      expect(normalized.maxOnScreen, 40);
    });

    test('json round trip and tolerant decode', () {
      const settings = DanmakuSettings(
        enabled: false,
        customApiUrl: 'https://example.com/danmaku?name={title}',
        opacity: 0.6,
        fontSize: 22,
        speed: 1.4,
        blockedWords: ['广告', 'spoiler'],
        area: DanmakuArea.threeQuarter,
        maxOnScreen: 40,
      );
      expect(DanmakuSettings.fromJson(settings.toJson()), settings);

      final tolerant = DanmakuSettings.fromJson({
        'enable': 'off',
        'api': 'https://example.com',
        'alpha': 70,
        'size': '20',
        'blocked': '广告,剧透；spoiler',
        'area': '75%',
      });
      expect(tolerant.enabled, isFalse);
      expect(tolerant.opacity, 0.7);
      expect(tolerant.fontSize, 20);
      expect(tolerant.blockedWords, ['广告', '剧透', 'spoiler']);
      expect(tolerant.area, DanmakuArea.threeQuarter);
    });

    test('blocked words filter case-insensitively', () {
      const settings = DanmakuSettings(blockedWords: ['广告', 'SPOILER']);
      final items = [
        const DanmakuItem(time: Duration(seconds: 1), text: '这里有广告'),
        const DanmakuItem(time: Duration(seconds: 2), text: 'a spoiler here'),
        const DanmakuItem(time: Duration(seconds: 3), text: '正常弹幕'),
      ];
      expect(settings.filterItems(items).map((e) => e.text), ['正常弹幕']);
      expect(DanmakuSettings.parseBlockedWords('a，b;c\nd'), [
        'a',
        'b',
        'c',
        'd',
      ]);
    });
  });

  group('DanmakuMatcher', () {
    test('extracts episode numbers', () {
      expect(DanmakuMatcher.extractEpisodeNumber('第3集'), 3);
      expect(DanmakuMatcher.extractEpisodeNumber('第十二集'), 12);
      expect(DanmakuMatcher.extractEpisodeNumber('第一百零三话'), 103);
      expect(DanmakuMatcher.extractEpisodeNumber('EP03'), 3);
      expect(DanmakuMatcher.extractEpisodeNumber('S01E07'), 7);
      expect(DanmakuMatcher.extractEpisodeNumber('03'), 3);
      expect(DanmakuMatcher.extractEpisodeNumber('正片'), isNull);
      expect(DanmakuMatcher.extractEpisodeNumber(''), isNull);
    });

    test('scores exact title+episode highest and rejects wrong episode', () {
      const context = DanmakuRequestContext(title: '仙逆', episodeName: '第3集');
      final exact = DanmakuMatcher.score(
        candidateTitle: '仙逆',
        candidateEpisodeName: '第3集',
        context: context,
      );
      final unmarked = DanmakuMatcher.score(
        candidateTitle: '仙逆',
        context: context,
      );
      final wrongEpisode = DanmakuMatcher.score(
        candidateTitle: '仙逆',
        candidateEpisodeName: '第4集',
        context: context,
      );
      final unrelated = DanmakuMatcher.score(
        candidateTitle: '完全不同的剧',
        candidateEpisodeName: '第3集',
        context: context,
      );
      expect(exact, greaterThan(unmarked));
      expect(wrongEpisode, -1);
      expect(unrelated, -1);
    });

    test('normalizes quality/season noise in titles', () {
      expect(
        DanmakuMatcher.normalizeTitle('仙逆 第二季 [4K]'),
        DanmakuMatcher.normalizeTitle('仙逆'),
      );
    });
  });

  group('DanmakuSources', () {
    const context = DanmakuRequestContext(
      title: '仙逆 & 传',
      episodeName: '第3集',
      episodeNumber: 3,
      episodeIndex: 2,
      id: 'vod-42',
    );

    test('extracts extra.danmaku string/object/list forms', () {
      expect(
        DanmakuSources.fromPlayPayload({
          'url': 'https://cdn.example.com/v.mp4',
          'extra': {'danmaku': 'https://example.com/dm.xml'},
        }).single.url,
        'https://example.com/dm.xml',
      );
      final objectForm = DanmakuSources.fromPlayPayload({
        'extra': {
          'danmaku': {
            'url': '/proxy/dm.xml',
            'headers': {'Referer': 'https://example.com'},
          },
        },
      }, baseUrl: 'http://127.0.0.1:9988/spider/x/3/play').single;
      expect(objectForm.url, 'http://127.0.0.1:9988/proxy/dm.xml');
      expect(objectForm.headers['Referer'], 'https://example.com');

      final listForm = DanmakuSources.fromPlayPayload({
        'extra': jsonEncode({
          'danmaku': [
            'https://a.example.com/1.xml',
            'https://b.example.com/2.xml',
          ],
        }),
      });
      expect(listForm, hasLength(2));
      expect(DanmakuSources.fromPlayPayload({'url': 'x'}), isEmpty);
      expect(DanmakuSources.fromPlayPayload(null), isEmpty);
    });

    test('finds danmuSearchUrl in config and builds search page url', () {
      final config = {
        'video': {
          'sites': [],
          'danmuSearchUrl': 'http://127.0.0.1:2333/website/danmu/fe',
        },
      };
      final searchUrl = DanmakuSources.danmuSearchUrlFromConfig(config);
      expect(searchUrl, 'http://127.0.0.1:2333/website/danmu/fe');
      expect(DanmakuSources.looksLikeSearchPage(searchUrl), isTrue);
      final pageUrl = DanmakuSources.buildSearchPageUrl(searchUrl, context);
      final uri = Uri.parse(pageUrl);
      expect(uri.queryParameters['name'], '仙逆 & 传');
      expect(uri.queryParameters['episode'], '3');
    });

    test('custom API placeholders are encoded', () {
      final url = DanmakuSources.buildCustomApiUrl(
        'https://api.example.com/dm/{title}/{episode}?id={id}&idx={episodeIndex}',
        context,
      );
      expect(
        url,
        'https://api.example.com/dm/${Uri.encodeComponent('仙逆 & 传')}/3'
        '?id=vod-42&idx=2',
      );
    });

    test('custom API bare endpoint receives query parameters', () {
      final url = DanmakuSources.buildCustomApiUrl(
        'http://192.168.1.7:9321/danmaku?token=abc',
        context,
      );
      final uri = Uri.parse(url);
      expect(uri.queryParameters['token'], 'abc');
      expect(uri.queryParameters['name'], '仙逆 & 传');
      expect(uri.queryParameters['title'], '仙逆 & 传');
      expect(uri.queryParameters['episode'], '3');
      expect(uri.queryParameters['id'], 'vod-42');

      // Empty pinned parameters are filled, filled ones preserved.
      final filled = Uri.parse(
        DanmakuSources.buildCustomApiUrl(
          'https://api.example.com/dm?name=&episode=9',
          context,
        ),
      );
      expect(filled.queryParameters['name'], '仙逆 & 传');
      expect(filled.queryParameters['episode'], '9');
    });

    test('resolveCandidates priority and LogVar root fallback', () {
      final candidates = DanmakuSources.resolveCandidates(
        context: context,
        settings: const DanmakuSettings(
          customApiUrl: 'http://192.168.1.7:9321',
        ),
        playPayload: {
          'extra': {'danmaku': 'https://example.com/exact.xml'},
        },
        pendingDanmuUrl: 'https://example.com/pushed.xml',
        config: {
          'video': {'danmuSearchUrl': 'http://127.0.0.1:2333/website/danmu/fe'},
        },
      );
      expect(candidates.map((c) => c.kind), [
        DanmakuSourceKind.playExtra,
        DanmakuSourceKind.danmuPush,
        // v1.4.25: cat-source bundled danmaku before custom APIs
        // (猫源优先); custom APIs racing first could starve it.
        DanmakuSourceKind.bundleDanmuApi,
        DanmakuSourceKind.configSearchPage,
        DanmakuSourceKind.customApi,
        DanmakuSourceKind.customApi,
      ]);
      expect(candidates[5].url, contains('/danmaku?'));
      expect(candidates[3].isFetchable, isFalse); // search page

      expect(
        DanmakuSources.resolveCandidates(
          context: context,
          settings: const DanmakuSettings(enabled: false),
          pendingDanmuUrl: 'https://example.com/pushed.xml',
        ),
        isEmpty,
      );
    });

    test('parseSearchResults flattens DanDanPlay episodes and matches', () {
      final results = DanmakuSources.parseSearchResults(
        {
          'animes': [
            {
              'animeId': 100,
              'animeTitle': '仙逆',
              'episodes': [
                {'episodeId': 10001, 'episodeTitle': '第1集'},
                {'episodeId': 10003, 'episodeTitle': '第3集'},
                {'episodeId': 10004, 'episodeTitle': '第4集'},
              ],
            },
            {
              'animeId': 200,
              'animeTitle': '别的剧',
              'episodes': [
                {'episodeId': 20003, 'episodeTitle': '第3集'},
              ],
            },
          ],
        },
        context: const DanmakuRequestContext(title: '仙逆', episodeName: '第3集'),
        baseUrl: 'https://api.example.com/api/v2/search/episodes?keyword=%E4%BB%99%E9%80%86',
      );
      expect(results, hasLength(1));
      expect(
        results.single.url,
        'https://api.example.com/api/v2/comment/10003?format=json',
      );
      expect(results.single.episodeNumber, 3);
    });

    test('parseSearchResults title-level hit goes to bangumi detail', () {
      final results = DanmakuSources.parseSearchResults(
        {
          'animes': [
            {'animeId': 100, 'animeTitle': '仙逆', 'episodeCount': 50},
          ],
        },
        context: const DanmakuRequestContext(title: '仙逆', episodeName: '第3集'),
        baseUrl: 'https://api.example.com/api/v2/search/anime?keyword=x',
      );
      expect(results.single.url, 'https://api.example.com/api/v2/bangumi/100');
    });
  });

  group('DanmakuLoader', () {
    const context = DanmakuRequestContext(title: '仙逆', episodeName: '第3集');

    DanmakuLoader loaderWith(Map<String, String> responses) {
      return DanmakuLoader(
        fetcher: (url, headers) async {
          final body = responses[url.toString()];
          if (body == null) throw StateError('404 $url');
          return body;
        },
      );
    }

    test('loads play extra danmaku first', () async {
      final loader = loaderWith({
        'https://example.com/exact.xml':
            '<i><d p="1,1,25,16777215,0,0,u,1">精确弹幕</d></i>',
      });
      final result = await loader.loadForPlayback(
        context: context,
        playPayload: {
          'extra': {'danmaku': 'https://example.com/exact.xml'},
        },
        pendingDanmuUrl: 'https://example.com/pushed.xml',
      );
      expect(result.items.single.text, '精确弹幕');
      expect(result.kind, DanmakuSourceKind.playExtra);
      expect(result.attemptedUrls, ['https://example.com/exact.xml']);
    });

    test('falls through failures to danmuPush and filters blocked', () async {
      final loader = loaderWith({
        'https://example.com/pushed.json': jsonEncode([
          {'time': 1, 'text': '广告弹幕'},
          {'time': 2, 'text': '正常弹幕'},
        ]),
      });
      final result = await loader.loadForPlayback(
        context: context,
        settings: const DanmakuSettings(blockedWords: ['广告']),
        playPayload: {
          'extra': {'danmaku': 'https://example.com/missing.xml'},
        },
        pendingDanmuUrl: 'https://example.com/pushed.json',
      );
      expect(result.items.map((e) => e.text), ['正常弹幕']);
      expect(result.kind, DanmakuSourceKind.danmuPush);
      expect(result.errors, isNotEmpty);
    });

    test('custom API search response is matched then fetched', () async {
      final searchUrl = DanmakuSources.buildCustomApiUrl(
        'https://api.example.com/api/v2/search/episodes?keyword={title}',
        context,
      );
      final loader = loaderWith({
        searchUrl: jsonEncode({
          'animes': [
            {
              'animeTitle': '仙逆',
              'episodes': [
                {'episodeId': 1, 'episodeTitle': '第1集'},
                {'episodeId': 3, 'episodeTitle': '第3集'},
              ],
            },
          ],
        }),
        'https://api.example.com/api/v2/comment/3?format=json': jsonEncode({
          'comments': [
            {'p': '2,1,16777215,u', 'm': '匹配成功'},
          ],
        }),
      });
      final result = await loader.loadForPlayback(
        context: context,
        settings: const DanmakuSettings(
          customApiUrl:
              'https://api.example.com/api/v2/search/episodes?keyword={title}',
        ),
      );
      expect(result.items.single.text, '匹配成功');
      expect(result.attemptedUrls, hasLength(2));
    });

    test('search page config is reported, not fetched', () async {
      // v1.4.25: the bundle API behind the page IS fetched
      // (setting/search/comment); the HTML page itself never is,
      // and it stays reported as the manual fallback with the
      // keyword prefill the page actually reads.
      final fetched = <String>[];
      final loader = DanmakuLoader(
        fetcher: (url, headers) async {
          fetched.add(url.toString());
          return '{"code":0,"data":{"format":"xml","urls":[]}}';
        },
      );
      final result = await loader.loadForPlayback(
        context: context,
        config: {
          'video': {'danmuSearchUrl': 'http://127.0.0.1:2333/website/danmu/fe'},
        },
      );
      expect(fetched, ['http://127.0.0.1:2333/website/danmu/setting']);
      expect(result.items, isEmpty);
      expect(result.hasSearchPage, isTrue);
      expect(Uri.parse(result.searchPageUrl).queryParameters['name'], '仙逆');
      expect(Uri.parse(result.searchPageUrl).queryParameters['keyword'], '仙逆');
    });

    test('disabled settings load nothing', () async {
      final loader = loaderWith({
        'https://example.com/pushed.xml':
            '<i><d p="1,1,25,16777215,0,0,u,1">x</d></i>',
      });
      final result = await loader.loadForPlayback(
        context: context,
        settings: const DanmakuSettings(enabled: false),
        pendingDanmuUrl: 'https://example.com/pushed.xml',
      );
      expect(result.items, isEmpty);
      expect(result.attemptedUrls, isEmpty);
    });
  });

  group('DanmakuLaneAllocator', () {
    List<DanmakuItem> itemsAt(List<double> seconds, {DanmakuMode? mode}) {
      return [
        for (var i = 0; i < seconds.length; i++)
          DanmakuItem(
            time: Duration(milliseconds: (seconds[i] * 1000).round()),
            text: '弹幕$i',
            mode: mode ?? DanmakuMode.scroll,
          ),
      ];
    }

    double widthOf(DanmakuItem item) => item.text.length * 18.0;

    test('scrolling items move left and expire', () {
      final allocator = DanmakuLaneAllocator(items: itemsAt([1]));
      final early = allocator.layout(
        position: const Duration(seconds: 2),
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );
      final late = allocator.layout(
        position: const Duration(seconds: 6),
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );
      final gone = allocator.layout(
        position: const Duration(seconds: 11),
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );
      expect(early, hasLength(1));
      expect(late.single.x, lessThan(early.single.x));
      expect(gone, isEmpty);
    });

    test('simultaneous items get distinct lanes, cap is honored', () {
      final allocator = DanmakuLaneAllocator(
        items: itemsAt(List.filled(30, 1.0)),
        settings: const DanmakuSettings(maxOnScreen: 5),
      );
      final placements = allocator.layout(
        position: const Duration(seconds: 2),
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );
      expect(placements, hasLength(5));
      expect(placements.map((p) => p.lane).toSet(), hasLength(5));
    });

    test('area limits lane count', () {
      final allocator = DanmakuLaneAllocator(
        items: itemsAt(List.filled(30, 1.0)),
        settings: const DanmakuSettings(area: DanmakuArea.quarter),
      );
      final placements = allocator.layout(
        position: const Duration(seconds: 2),
        viewportWidth: 800,
        viewportHeight: 400,
        textWidthOf: widthOf,
      );
      // 400 * 0.25 / (15*1.55) = 4 lanes.
      expect(placements, hasLength(4));
      expect(placements.every((p) => p.y < 100), isTrue);
    });

    test('top items center, bottom items anchor to bottom', () {
      final allocator = DanmakuLaneAllocator(
        items: [
          const DanmakuItem(
            time: Duration(seconds: 1),
            text: '顶部',
            mode: DanmakuMode.top,
          ),
          const DanmakuItem(
            time: Duration(seconds: 1),
            text: '底部',
            mode: DanmakuMode.bottom,
          ),
        ],
      );
      final placements = allocator.layout(
        position: const Duration(seconds: 2),
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );
      expect(placements, hasLength(2));
      final top = placements.firstWhere((p) => p.item.mode == DanmakuMode.top);
      final bottom = placements.firstWhere(
        (p) => p.item.mode == DanmakuMode.bottom,
      );
      expect(top.x, closeTo((800 - top.textWidth) / 2, 0.1));
      expect(top.y, 0);
      expect(bottom.y, greaterThan(400));
    });

    test('speed setting shortens crossing time', () {
      final allocator = DanmakuLaneAllocator(
        items: itemsAt([0]),
        settings: const DanmakuSettings(speed: 2),
      );
      expect(allocator.scrollDuration, const Duration(milliseconds: 4500));
      final placements = allocator.layout(
        position: const Duration(seconds: 5),
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );
      expect(placements, isEmpty);
    });

    test('blocked words and disabled settings render nothing', () {
      final blocked = DanmakuLaneAllocator(
        items: itemsAt([1]),
        settings: const DanmakuSettings(blockedWords: ['弹幕']),
      );
      expect(
        blocked.layout(
          position: const Duration(seconds: 2),
          viewportWidth: 800,
          viewportHeight: 450,
          textWidthOf: widthOf,
        ),
        isEmpty,
      );
      final disabled = DanmakuLaneAllocator(
        items: itemsAt([1]),
        settings: const DanmakuSettings(enabled: false),
      );
      expect(
        disabled.layout(
          position: const Duration(seconds: 2),
          viewportWidth: 800,
          viewportHeight: 450,
          textWidthOf: widthOf,
        ),
        isEmpty,
      );
    });

    test('seek backwards reassigns cleanly', () {
      final allocator = DanmakuLaneAllocator(items: itemsAt([1, 100]));
      allocator.layout(
        position: const Duration(seconds: 101),
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );
      final back = allocator.layout(
        position: const Duration(seconds: 2),
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );
      expect(back.single.item.text, '弹幕0');
    });
  });

  group('StorageService danmaku settings', () {
    test('persists all fields and bumps revision', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final storage = StorageService(
        preferences: prefs,
        supportDirectory: Directory.systemTemp,
      );
      expect(storage.danmakuSettings, DanmakuSettings.defaults);
      final revision = storage.danmakuSettingsRevision.value;

      await storage.setDanmakuEnabled(false);
      await storage.setDanmakuCustomApiUrl('https://api.example.com/{title}');
      await storage.setDanmakuOpacity(0.5);
      await storage.setDanmakuFontSize(24);
      await storage.setDanmakuSpeed(1.6);
      await storage.setDanmakuBlockedWordsText('广告，剧透, spoiler');
      await storage.setDanmakuArea(DanmakuArea.full);
      await storage.setDanmakuMaxOnScreen(33);

      final settings = storage.danmakuSettings;
      expect(settings.enabled, isFalse);
      expect(settings.customApiUrl, 'https://api.example.com/{title}');
      expect(settings.opacity, 0.5);
      expect(settings.fontSize, 24);
      expect(settings.speed, 1.6);
      expect(settings.blockedWords, ['广告', '剧透', 'spoiler']);
      expect(settings.area, DanmakuArea.full);
      expect(settings.maxOnScreen, 33);
      expect(storage.danmakuEnabled, isFalse);
      expect(storage.danmakuArea, DanmakuArea.full);
      expect(storage.danmakuSettingsRevision.value, greaterThan(revision));

      // A fresh service over the same prefs reads the same settings.
      final reopened = StorageService(
        preferences: prefs,
        supportDirectory: Directory.systemTemp,
      );
      expect(reopened.danmakuSettings, settings);
    });

    test('defaults before init, corrupted JSON falls back', () async {
      expect(StorageService().danmakuSettings, DanmakuSettings.defaults);
      SharedPreferences.setMockInitialValues({
        'cupox.player.danmaku_settings_json': '{broken',
      });
      final prefs = await SharedPreferences.getInstance();
      final storage = StorageService(
        preferences: prefs,
        supportDirectory: Directory.systemTemp,
      );
      expect(storage.danmakuSettings, DanmakuSettings.defaults);
    });
  });

  group('DanmakuSettings extended (v1.1.8)', () {
    test('old JSON without new fields decodes to defaults', () {
      final old = DanmakuSettings.fromJson({
        'enabled': true,
        'customApiUrl': 'https://example.com/{title}',
        'opacity': 0.6,
        'fontSize': 22,
        'speed': 1.4,
        'blockedWords': ['广告'],
        'area': 'half',
        'maxOnScreen': 40,
      });
      expect(old.autoLoad, isTrue);
      expect(old.sourceMode, DanmakuSourceMode.auto);
      expect(old.maxLines, 0);
      expect(old.topMargin, 0);
      expect(old.showScroll && old.showTop && old.showBottom, isTrue);
      expect(old.colorMode, DanmakuColorMode.original);
      expect(old.bold, isTrue);
      expect(old.strokeLevel, DanmakuStrokeLevel.light);
      expect(old.fancyEnabled, isFalse);
      expect(old.fancyProbability, 0.1);
      expect(old.fancyRoleName, '');
      // Round trip preserves every new field.
      const full = DanmakuSettings(
        autoLoad: false,
        sourceMode: DanmakuSourceMode.custom,
        maxLines: 6,
        topMargin: 48,
        lineSpacing: 1.3,
        delaySeconds: -2.5,
        showScroll: false,
        showTop: false,
        colorMode: DanmakuColorMode.rainbow,
        customColorArgb: 0xFF40C4FF,
        bold: false,
        strokeLevel: DanmakuStrokeLevel.strong,
        fancyEnabled: true,
        fancyProbability: 0.35,
        fancyStyle: DanmakuFancyStyle.glow,
        fancyRoleName: '阿甘',
      );
      expect(DanmakuSettings.fromJson(full.toJson()), full);
    });

    test('clamps new fields and legacy spellings decode', () {
      final clamped = const DanmakuSettings(
        maxLines: 99,
        topMargin: 9999,
        lineSpacing: 9,
        delaySeconds: -99,
        fancyProbability: 2,
        fancyRoleName: '一二三四五六七八九十甲乙丙丁',
      ).normalized();
      expect(clamped.maxLines, 40);
      expect(clamped.topMargin, 240);
      expect(clamped.lineSpacing, 2.0);
      expect(clamped.delaySeconds, -30);
      expect(clamped.fancyProbability, 1.0);
      expect(clamped.fancyRoleName.length, 12);

      final legacy = DanmakuSettings.fromJson({
        'colorful': false,
        'line_spacing': 'loose',
        'font_weight': 'normal',
        'stroke': 'strong',
        'delay_seconds': '5',
        'source': 'cat',
        'show_top': false,
      });
      expect(legacy.colorMode, DanmakuColorMode.white);
      expect(legacy.lineSpacing, 1.3);
      expect(legacy.bold, isFalse);
      expect(legacy.strokeLevel, DanmakuStrokeLevel.strong);
      expect(legacy.delaySeconds, 5);
      expect(legacy.sourceMode, DanmakuSourceMode.cat);
      expect(legacy.showTop, isFalse);
    });

    test('color modes resolve render colors', () {
      const item = DanmakuItem(
        time: Duration(seconds: 1),
        text: '红',
        colorArgb: 0xFFFF0000,
      );
      int rgb(DanmakuSettings s) => s.colorArgbFor(item) & 0xFFFFFF;
      expect(rgb(const DanmakuSettings()), 0xFF0000);
      expect(
        rgb(const DanmakuSettings(colorMode: DanmakuColorMode.white)),
        0xFFFFFF,
      );
      expect(
        rgb(
          const DanmakuSettings(
            colorMode: DanmakuColorMode.custom,
            customColorArgb: 0xFF40C4FF,
          ),
        ),
        0x40C4FF,
      );
      final rainbow = const DanmakuSettings(
        colorMode: DanmakuColorMode.rainbow,
      );
      // Deterministic per item, saturated (not white/grey).
      expect(rainbow.colorArgbFor(item), rainbow.colorArgbFor(item));
      expect(rgb(rainbow), isNot(0xFFFFFF));
      // Alpha follows opacity.
      expect(const DanmakuSettings(opacity: 0.5).colorArgbFor(item) >> 24, 128);
    });

    test('fancy draw is deterministic, probability and prefix apply', () {
      final items = [
        for (var i = 0; i < 200; i++)
          DanmakuItem(
            time: Duration(seconds: i),
            text: '弹幕$i',
          ),
      ];
      const none = DanmakuSettings(fancyEnabled: true, fancyProbability: 0);
      const all = DanmakuSettings(
        fancyEnabled: true,
        fancyProbability: 1,
        fancyRoleName: '阿甘',
      );
      const half = DanmakuSettings(fancyEnabled: true, fancyProbability: 0.5);
      expect(items.where(none.isFancy), isEmpty);
      expect(items.where(all.isFancy), hasLength(200));
      final halfCount = items.where(half.isFancy).length;
      expect(halfCount, inInclusiveRange(60, 140));
      expect(items.where(half.isFancy).length, halfCount); // stable
      expect(all.displayTextFor(items.first), '【阿甘】弹幕0');
      expect(
        const DanmakuSettings().displayTextFor(items.first),
        '弹幕0',
      ); // disabled: no prefix
      expect(all.resetFancy().fancyEnabled, isFalse);
      expect(all.resetFancy().fancyRoleName, '');
    });

    test(
      'enabled auto-loads regardless of legacy autoLoad; sourceMode gates',
      () {
        const context = DanmakuRequestContext(title: '仙逆', episodeName: '第3集');
        List<DanmakuSourceKind> kinds(
          DanmakuSettings settings, {
          bool manual = false,
        }) => DanmakuSources.resolveCandidates(
          context: context,
          settings: settings,
          playPayload: {
            'extra': {'danmaku': 'https://example.com/exact.xml'},
          },
          pendingDanmuUrl: 'https://example.com/pushed.xml',
          danmuSearchUrl: 'http://127.0.0.1:2333/website/danmu/fe',
          manual: manual,
        ).map((c) => c.kind).toList();

        const custom = 'https://api.example.com/dm?name={title}';
        expect(
          kinds(const DanmakuSettings(customApiUrl: custom)),
          containsAll([
            DanmakuSourceKind.playExtra,
            DanmakuSourceKind.customApi,
            DanmakuSourceKind.configSearchPage,
          ]),
        );
        // v1.4.25: danmaku enabled means auto-load on entry; legacy autoLoad
        // flag no longer gates candidates (no manual search required).
        expect(
          kinds(const DanmakuSettings(autoLoad: false, customApiUrl: custom)),
          isNotEmpty,
        );
        expect(
          kinds(
            const DanmakuSettings(autoLoad: false, customApiUrl: custom),
            manual: true,
          ),
          isNotEmpty,
        );
        // cat only: no custom API. custom only: no cat sources.
        expect(
          kinds(
            const DanmakuSettings(
              sourceMode: DanmakuSourceMode.cat,
              customApiUrl: custom,
            ),
          ),
          isNot(contains(DanmakuSourceKind.customApi)),
        );
        expect(
          kinds(
            const DanmakuSettings(
              sourceMode: DanmakuSourceMode.custom,
              customApiUrl: custom,
            ),
          ),
          everyElement(DanmakuSourceKind.customApi),
        );
      },
    );

    test('allocator honors mode switches, lines, margin, spacing, delay', () {
      List<DanmakuItem> many(DanmakuMode mode) => [
        for (var i = 0; i < 30; i++)
          DanmakuItem(
            time: const Duration(seconds: 1),
            text: '弹幕$i',
            mode: mode,
          ),
      ];
      double widthOf(DanmakuItem item) => item.text.length * 18.0;
      List<DanmakuPlacement> layout(
        DanmakuSettings settings,
        List<DanmakuItem> items, {
        Duration position = const Duration(seconds: 2),
      }) => DanmakuLaneAllocator(items: items, settings: settings).layout(
        position: position,
        viewportWidth: 800,
        viewportHeight: 450,
        textWidthOf: widthOf,
      );

      expect(
        layout(
          const DanmakuSettings(showScroll: false),
          many(DanmakuMode.scroll),
        ),
        isEmpty,
      );
      expect(
        layout(const DanmakuSettings(showTop: false), many(DanmakuMode.top)),
        isEmpty,
      );
      expect(
        layout(
          const DanmakuSettings(showBottom: false),
          many(DanmakuMode.bottom),
        ),
        isEmpty,
      );
      // Display lines cap lanes even in full-screen area.
      final lined = layout(
        const DanmakuSettings(area: DanmakuArea.full, maxLines: 3),
        many(DanmakuMode.scroll),
      );
      expect(lined, hasLength(3));
      // Top margin shifts the first lane down.
      final margined = layout(
        const DanmakuSettings(topMargin: 60),
        many(DanmakuMode.scroll),
      );
      expect(margined.every((p) => p.y >= 60), isTrue);
      expect(margined.map((p) => p.y).reduce((a, b) => a < b ? a : b), 60);
      // Line spacing widens lane pitch.
      final spaced = layout(
        const DanmakuSettings(area: DanmakuArea.full, lineSpacing: 2),
        many(DanmakuMode.scroll),
      );
      final ys = spaced.map((p) => p.y).toSet().toList()..sort();
      expect(ys[1] - ys[0], closeTo(15 * 1.55 * 2, 0.01));
      // Delay: +5s means a 1s item is not yet visible at 2s, visible at 7s.
      const delayed = DanmakuSettings(delaySeconds: 5);
      expect(layout(delayed, many(DanmakuMode.scroll)), isEmpty);
      expect(
        layout(
          delayed,
          many(DanmakuMode.scroll),
          position: const Duration(seconds: 7),
        ),
        isNotEmpty,
      );
      // Fancy: placement flagged and text carries the role prefix.
      final fancy = layout(
        const DanmakuSettings(
          fancyEnabled: true,
          fancyProbability: 1,
          fancyRoleName: '阿甘',
        ),
        many(DanmakuMode.scroll),
      );
      expect(fancy.every((p) => p.fancy), isTrue);
      expect(fancy.first.item.text, startsWith('【阿甘】'));
    });

    test('legacy generic danmaku prefs migrate into settings', () async {
      SharedPreferences.setMockInitialValues({
        'cupox.setting.danmaku.show_top': false,
        'cupox.setting.danmaku.colorful': false,
        'cupox.setting.danmaku.line_spacing': 'compact',
        'cupox.setting.danmaku.stroke': 'strong',
        'cupox.setting.danmaku.font_weight': 'bold',
        'cupox.setting.danmaku.delay_seconds': '-2',
        'cupox.setting.danmaku.source': 'custom',
      });
      final prefs = await SharedPreferences.getInstance();
      final storage = StorageService(
        preferences: prefs,
        supportDirectory: Directory.systemTemp,
      );
      final settings = storage.danmakuSettings;
      expect(settings.showTop, isFalse);
      expect(settings.colorMode, DanmakuColorMode.white);
      expect(settings.lineSpacing, 0.85);
      expect(settings.strokeLevel, DanmakuStrokeLevel.strong);
      expect(settings.bold, isTrue);
      expect(settings.delaySeconds, -2);
      expect(settings.sourceMode, DanmakuSourceMode.custom);
      // Saving persists migrated values; new JSON wins afterwards.
      await storage.setDanmakuSettings(settings.copyWith(showTop: true));
      expect(storage.danmakuSettings.showTop, isTrue);
      expect(storage.danmakuSettings.colorMode, DanmakuColorMode.white);
    });
  });

  group('DanmakuOverlay', () {
    final items = [
      const DanmakuItem(time: Duration(seconds: 1), text: '滚动弹幕'),
      const DanmakuItem(
        time: Duration(seconds: 1),
        text: '顶部弹幕',
        mode: DanmakuMode.top,
      ),
    ];

    Widget wrap(Widget child) {
      return Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(size: Size(800, 450)),
          child: SizedBox(width: 800, height: 450, child: child),
        ),
      );
    }

    testWidgets('paints at the given position and ignores pointers', (
      tester,
    ) async {
      await tester.pumpWidget(
        wrap(
          DanmakuOverlay(
            items: items,
            position: const Duration(seconds: 2),
            playing: false,
          ),
        ),
      );
      expect(find.byType(CustomPaint), findsOneWidget);
      expect(find.byType(IgnorePointer), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('disabled or empty renders nothing', (tester) async {
      await tester.pumpWidget(
        wrap(
          DanmakuOverlay(
            items: items,
            settings: const DanmakuSettings(enabled: false),
            position: const Duration(seconds: 2),
            playing: false,
          ),
        ),
      );
      expect(find.byType(CustomPaint), findsNothing);

      await tester.pumpWidget(
        wrap(
          const DanmakuOverlay(
            items: [],
            position: Duration(seconds: 2),
            playing: false,
          ),
        ),
      );
      expect(find.byType(CustomPaint), findsNothing);
    });

    testWidgets('follows a position stream across a seek', (tester) async {
      final controller = StreamController<Duration>.broadcast();
      addTearDown(controller.close);
      await tester.pumpWidget(
        wrap(
          DanmakuOverlay(
            items: items,
            positionStream: controller.stream,
            playing: false,
          ),
        ),
      );
      controller.add(const Duration(seconds: 2));
      await tester.pump();
      expect(tester.takeException(), isNull);
      controller.add(const Duration(seconds: 60));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('interpolates while playing without position ticks', (
      tester,
    ) async {
      await tester.pumpWidget(
        wrap(
          DanmakuOverlay(
            items: items,
            position: const Duration(seconds: 2),
            playing: true,
          ),
        ),
      );
      // Advance fake time; the ticker should keep repainting cleanly.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
      // Stop playback so no ticker leaks past the test.
      await tester.pumpWidget(
        wrap(
          DanmakuOverlay(
            items: items,
            position: const Duration(seconds: 3),
            playing: false,
          ),
        ),
      );
    });
  });
  test('custom api home page keeps token root', () {
    expect(
      DanmakuSources.customApiHomePageUrl(
        'https://danmu.example.com/TOKEN/api/v2/search/episodes?anime={name}',
      ),
      'https://danmu.example.com/TOKEN/',
    );
    expect(
      DanmakuSources.customApiHomePageUrl('http://127.0.0.1:9321/{token}'),
      'http://127.0.0.1:9321/',
    );
    expect(
      DanmakuSources.customApiHomePageUrl(
        'https://danmu.example.com/api/v2/search/anime?keyword=x',
      ),
      'https://danmu.example.com/',
    );
    expect(
      DanmakuSources.isCommentUrl(
        'https://h/TOKEN/api/v2/comment/123?format=json',
      ),
      isTrue,
    );
    expect(
      DanmakuSources.isCommentUrl('http://127.0.0.1:9978/website/danmu/fe'),
      isFalse,
    );
  });
}
