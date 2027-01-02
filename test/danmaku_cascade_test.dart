import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/danmaku.dart';

void main() {
  const context = DanmakuRequestContext(title: '庆余年', episodeName: '第3集');
  final comment = jsonEncode([
    {'time': 1, 'text': '标准链弹幕'},
  ]);
  DanmakuCandidate custom(String url) =>
      DanmakuCandidate(url: url, kind: DanmakuSourceKind.customApi);
  DanmakuCandidate kind(DanmakuSourceKind k) =>
      DanmakuCandidate(url: 'https://x.example.com/${k.name}', kind: k);

  test('cascade rank source cat custom search page', () {
    final sorted = danmakuSortBySourcePriority([
      kind(DanmakuSourceKind.customApi),
      kind(DanmakuSourceKind.configSearchPage),
      kind(DanmakuSourceKind.bundleDanmuApi),
      kind(DanmakuSourceKind.playExtra),
    ]);
    expect(sorted.map((c) => c.kind), [
      DanmakuSourceKind.playExtra,
      DanmakuSourceKind.bundleDanmuApi,
      DanmakuSourceKind.customApi,
      DanmakuSourceKind.configSearchPage,
    ]);
  });

  test('standard chain match loads comment', () async {
    final posts = <Uri>[];
    final gets = <Uri>[];
    final loader = DanmakuLoader(
      poster: (url, body, headers) async {
        posts.add(url);
        return jsonEncode({
          'matches': [
            {'episodeId': 42, 'animeTitle': '庆余年', 'episodeTitle': '第3集'},
          ],
        });
      },
      fetcher: (url, headers) async {
        gets.add(url);
        return comment;
      },
    );
    final result = await loader.loadFromCandidates(
      [custom('https://api.example.com/token')],
      context: context,
    );
    expect(result.items.single.text, '标准链弹幕');
    expect(posts.single.path, '/token/api/v2/match');
    expect(gets.single.path, '/token/api/v2/comment/42');
  });

  test('wrong episode falls to search bangumi comment', () async {
    final gets = <Uri>[];
    final loader = DanmakuLoader(
      poster: (url, body, headers) async => jsonEncode({
        'matches': [
          {'episodeId': 9, 'animeTitle': '庆余年', 'episodeTitle': '第9集'},
        ],
      }),
      fetcher: (url, headers) async {
        gets.add(url);
        if (url.path.endsWith('/search/anime')) {
          return jsonEncode({
            'animes': [
              {'animeId': 7, 'animeTitle': '庆余年'},
            ],
          });
        }
        if (url.path.endsWith('/bangumi/7')) {
          return jsonEncode({
            'bangumi': {
              'episodes': [
                {'episodeId': 43, 'episodeTitle': '第3集'},
              ],
            },
          });
        }
        return comment;
      },
    );
    final result = await loader.loadFromCandidates(
      [custom('https://api.example.com')],
      context: context,
    );
    expect(result.items.single.text, '标准链弹幕');
    expect(gets.map((u) => u.path), [
      '/api/v2/search/anime',
      '/api/v2/bangumi/7',
      '/api/v2/comment/43',
    ]);
  });

  test('low score never loads comment', () async {
    final gets = <Uri>[];
    final loader = DanmakuLoader(
      poster: (url, body, headers) async => jsonEncode({
        'matches': [
          {'episodeId': 9, 'animeTitle': '别的剧', 'episodeTitle': '第3集'},
        ],
      }),
      fetcher: (url, headers) async {
        gets.add(url);
        return jsonEncode({
          'animes': [
            {'animeId': 7, 'animeTitle': '别的剧'},
          ],
        });
      },
    );
    final result = await loader.loadFromCandidates(
      [custom('https://api.example.com')],
      context: context,
    );
    expect(result.items, isEmpty);
    expect(gets.any((u) => u.path.contains('/comment/')), isFalse);
  });

  test('custom sources run sequentially in order', () async {
    final posts = <String>[];
    final loader = DanmakuLoader(
      poster: (url, body, headers) async {
        posts.add(url.host);
        if (url.host.startsWith('a.')) throw StateError('down');
        return jsonEncode({
          'matches': [
            {'episodeId': 42, 'animeTitle': '庆余年', 'episodeTitle': '第3集'},
          ],
        });
      },
      fetcher: (url, headers) async => comment,
    );
    final result = await loader.loadFromCandidates(
      [custom('https://a.example.com'), custom('https://b.example.com')],
      context: context,
    );
    expect(result.items.single.text, '标准链弹幕');
    expect(posts, ['a.example.com', 'b.example.com']);
  });
}
