import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/host/cat_client.dart';
import 'package:only_yingshi/host/md5.dart';
import 'package:only_yingshi/host/node_host.dart';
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
      expect(decideImport(remoteChecksum: sum, localBundleBytes: bytes),
          ImportDecision.useCache);
      expect(decideImport(remoteChecksum: sum, localBundleBytes: null),
          ImportDecision.download);
      expect(decideImport(remoteChecksum: 'nope', localBundleBytes: bytes),
          ImportDecision.invalidChecksum);
      expect(verifyBundle(bytes, sum), isTrue);
    });
  });

  group('models', () {
    test('parsePlayLines', () {
      final lines = parsePlayLines(
          r'line1$$$line2', r'EP1$id1#EP2$id2$$$EP1$other1');
      expect(lines.length, 2);
      expect(lines.first.episodes.length, 2);
      expect(lines.first.episodes.last.id, 'id2');
      expect(lines.last.flag, 'line2');
    });
    test('parsePlayLines tolerant shapes', () {
      expect(parsePlayLines(null, r'EP1$http://a/1.m3u8').single.flag, '播放');
      expect(parsePlayLines(['l1', 'l2'], [r'E1$u1', r'E2$u2']).length, 2);
      expect(parsePlayLines(r'l1$$l2', 'E1\$u1\nE2\$u2').single.episodes.length, 2);
      expect(parsePlayLines('', '').isEmpty, isTrue);
    });
    test('generic names, source display name, search score', () {
      expect(isGenericVodName('专辑'), isTrue);
      expect(displaySourceName('9280.example.vip'), '我的猫源');
      expect(displaySourceName('我的源'), '我的源');
      expect(searchScore('凡人', '凡人修仙传', 'p'),
          greaterThan(searchScore('凡人', '专辑', null)));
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
    test('start, config, home, search, detail, play, crash-restart',
        () async {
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
          bundlePath: '$root/tool/mock_bundle.js', dataDir: dataDir.path);
      final client = CatClient(port);
      final sites = await client.sites();
      expect(sites.length, 2);
      expect(((await client.home(sites.first))['class'] as List).length, 2);
      expect((await client.search(sites.first, 'Test')).single.name,
          'Fake Test');
      final detail = await client.detail(sites.first, 'v1');
      expect((detail['list'] as List).single['vod_play_from'], 'line1');
      final play = await client.play(sites.first, 'line1', 'v1');
      expect((play['header'] as Map)['User-Agent'], 'OnlyStage0');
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
}
