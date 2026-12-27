import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/host/cat_client.dart';
import 'package:only_yingshi/host/md5.dart';
import 'package:only_yingshi/host/node_host.dart';
import 'package:only_yingshi/host/pan_providers.dart';
import 'package:only_yingshi/host/search_engine.dart';
import 'package:only_yingshi/host/source_import.dart';
import 'package:only_yingshi/models.dart';
import 'package:only_yingshi/player/player_page.dart';

void main() {
  HttpOverrides.global = null; // need real loopback HTTP

  group('md5', () {
    test('known vectors', () {
      expect(md5Hex(utf8.encode('')), 'd41d8cd98f00b204e9800998ecf8427e');
      expect(md5Hex(utf8.encode('abc')), '900150983cd24fb0d6963f7d28e17f72');
    });
  });

  group('source import', () {
    test('md5 entry derives bundle url, display strips credentials', () {
      final e = SourceEntry('https://user:pass@example.com/cat/index.js.md5');
      expect(e.isMd5Entry, isTrue);
      expect(e.bundleUrl, 'https://user:pass@example.com/cat/index.js');
      expect(e.displayUrl.contains('pass'), isFalse);
    });
    test('decision: cache / download / invalid', () {
      final bytes = utf8.encode('bundle-v1');
      final sum = md5Hex(bytes);
      expect(
        decideImport(remoteChecksum: sum, localBundleBytes: bytes),
        ImportDecision.useCache,
      );
      expect(
        decideImport(remoteChecksum: sum, localBundleBytes: null),
        ImportDecision.download,
      );
      expect(
        decideImport(remoteChecksum: 'nope', localBundleBytes: bytes),
        ImportDecision.invalidChecksum,
      );
      expect(verifyBundle(bytes, sum), isTrue);
    });
  });

  group('models', () {
    test('parsePlayLines', () {
      final lines = parsePlayLines(
        r'line1$$$line2',
        r'EP1$id1#EP2$id2$$$EP1$other1',
      );
      expect(lines.length, 2);
      expect(lines.first.episodes.length, 2);
      expect(lines.first.episodes.last.id, 'id2');
      expect(lines.last.flag, 'line2');
    });
    test('parsePlayLines tolerant shapes', () {
      expect(parsePlayLines(null, r'EP1$http://a/1.m3u8').single.flag, '播放');
      expect(parsePlayLines(['l1', 'l2'], [r'E1$u1', r'E2$u2']).length, 2);
      expect(
        parsePlayLines(r'l1$$l2', 'E1\$u1\nE2\$u2').single.episodes.length,
        2,
      );
      expect(parsePlayLines('', '').isEmpty, isTrue);
    });
    test('generic names, source display name, search score', () {
      expect(isGenericVodName('专辑'), isTrue);
      expect(displaySourceName('9280.example.vip'), '我的猫源');
      expect(displaySourceName('我的源'), '我的源');
      expect(
        searchScore('凡人', '凡人修仙传', 'p'),
        greaterThan(searchScore('凡人', '专辑', null)),
      );
    });

    test('episodeLabel refines pan file names', () {
      final l = episodeLabel(
        '[5.8GB]Tantara.S01E01.2160p.H.265.SDR.mkv【梦响年代 Tantara (2026)/4K SDR 硬字幕】',
      );
      expect(l.title, '第01集');
      expect(l.meta, contains('5.8GB'));
      expect(l.meta, contains('4K'));
      expect(l.meta, contains('硬字幕'));
      expect(episodeLabel('正片').title, '正片');
      expect(episodeLabel('第3集').title, '第03集');
      expect(isPanSiteName('快映|4K'), isTrue);
      expect(isPanSiteName('豆瓣|首页'), isFalse);
    });
    test('dedupeIntro removes verbatim repetition', () {
      const a = '1970年代光鲜亮丽的韩国演艺圈。';
      expect(dedupeIntro('$a$a'), a);
      expect(dedupeIntro('甲。乙。甲。'), '甲。乙。甲。');
    });
    test('pan login error classification', () {
      const msg = '还没有配置夸克 Cookie，请先去配置中心登录夸克';
      expect(isPanLoginError(msg), isTrue);
      expect(panProviderForError(msg)?.id, 'quark');
      expect(bundleErrorMessage('500: {"message":"$msg"}'), msg);
      expect(isPanLoginError('Connection refused'), isFalse);
      expect(extractPanCredential({'cookie': 'x=1'}, 'cookie'), 'x=1');
      expect(
        extractPanCredential({
          'data': {'token': 't'},
        }, 'token'),
        't',
      );
      expect(extractPanCredential({'cookie': ''}, 'cookie'), isNull);
      expect(
        extractQrImage({'qrcode': 'https://e.invalid/q.png'}),
        'https://e.invalid/q.png',
      );
    });
    test('non-video sites are skipped, exact title ranks first', () {
      expect(
        isNonVideoSite(
          CatSite(key: 'douban', name: '豆瓣|首页', api: '/spider/douban'),
        ),
        isTrue,
      );
      expect(
        isNonVideoSite(
          CatSite(key: 'kuaiying', name: '快映|4K', api: '/spider/k'),
        ),
        isFalse,
      );
      final site = CatSite(key: 'a', name: 'A', api: '/spider/a');
      final sorted = sortHits('梦响年代', [
        SiteSearchHit(site, VodItem(id: '1', name: '梦响年代外传')),
        SiteSearchHit(site, VodItem(id: '2', name: '梦响年代')),
      ]);
      expect(sorted.first.item.id, '2');
    });
    test('play url alternating quality array', () {
      final req = playRequestFromPayload('t', {
        'url': [
          '原画',
          'http://127.0.0.1:9988/spider/x/3/proxy/quark/src/down/a.bin',
          '超清',
          'http://127.0.0.1:9988/spider/x/3/proxy/quark/trans/b.mp4',
        ],
        'header': {'Cookie': 'c', 'User-Agent': 'ua'},
      });
      expect(req!.qualities.length, 2);
      expect(req.qualities.first.name, '原画');
      expect(req.url, contains('/proxy/quark/'));
      expect(req.headers['Cookie'], 'c');
    });

    test('indexs flag marks info site', () {
      final site = CatSite.fromJson({
        'key': 'nodejs_douban',
        'name': '豆瓣|首页',
        'type': 3,
        'indexs': 1,
        'api': '/spider/douban/3',
      });
      expect(site.isIndexSite, isTrue);
      expect(isNonVideoSite(site), isTrue);
    });

    test('playRequestFromPayload forwards headers', () {
      final req = playRequestFromPayload('t', {
        'parse': 0,
        'url': 'https://example.invalid/a.m3u8',
        'header': {'User-Agent': 'UA', 'Referer': 'https://example.invalid/'},
      });
      expect(req!.headers['User-Agent'], 'UA');
    });
  });

  group('desktop node host + mock bundle (integration)', () {
    test('start, config, home, search, detail, play, crash-restart', () async {
      final node = await Process.run('which', ['node']);
      if (node.exitCode != 0) {
        markTestSkipped('node not on PATH');
        return;
      }
      final root = Directory.current.path;
      final host = DesktopNodeHost(
        nodeBinary: 'node',
        hostRunnerPath: '$root/assets/host/host_runner.js',
      );
      final dataDir = await Directory.systemTemp.createTemp('only_test_');
      final port = await host.start(
        bundlePath: '$root/tool/mock_bundle.js',
        dataDir: dataDir.path,
      );
      final client = CatClient(port);
      final sites = await client.sites();
      expect(sites.length, 2);
      expect(((await client.home(sites.first))['class'] as List).length, 2);
      expect(
        (await client.search(sites.first, 'Test')).single.name,
        'Fake Test',
      );
      final detail = await client.detail(sites.first, 'v1');
      expect((detail['list'] as List).single['vod_play_from'], 'line1');
      final play = await client.play(sites.first, 'line1', 'v1');
      expect((play['header'] as Map)['User-Agent'], 'OnlyStage0');
      // Pan credential injection + QR endpoint (mock bundle).
      final quark = panProviderById('quark')!;
      expect(await client.panCredential(quark), isNull);
      expect(await client.setPanCredential(quark, 'mock-cookie'), isTrue);
      expect(await client.panCredential(quark), 'mock-cookie');
      expect(await client.panQrImage(quark), contains('qr.png'));
      // Aggregate engine: all sites, progress to completion.
      final progress = await AggregateSearch(client).run(sites, 'Test').last;
      expect(progress.finished, isTrue);
      expect(progress.done + progress.skipped, progress.total);
      expect(progress.hits, isNotEmpty);
      client.close();

      final crashedPid = host.pid!;
      Process.killPid(crashedPid, ProcessSignal.sigkill);
      var recovered = false;
      for (var i = 0; i < 50 && !recovered; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        if (host.state == NodeHostState.running && host.pid != crashedPid) {
          final c = CatClient(host.port!);
          recovered = (await c.sites()).length == 2;
          c.close();
        }
      }
      expect(recovered, isTrue);
      await host.stop();
      await dataDir.delete(recursive: true);
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('player gestures', () {
    test('fmtDuration', () {
      expect(fmtDuration(const Duration(seconds: 15)), '00:15');
      expect(
        fmtDuration(const Duration(hours: 1, minutes: 1, seconds: 29)),
        '1:01:29',
      );
    });
    test('scrubTarget clamps and scales', () {
      const total = Duration(hours: 1);
      expect(
        scrubTarget(const Duration(minutes: 5), 0.5, total),
        const Duration(minutes: 10),
      );
      expect(
        scrubTarget(const Duration(seconds: 10), -1, total),
        Duration.zero,
      );
      expect(scrubTarget(const Duration(minutes: 59), 1, total), total);
    });
  });
}
