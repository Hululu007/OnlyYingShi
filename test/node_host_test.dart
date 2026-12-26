import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/host/node_host.dart';

// Separate file: TestWidgetsFlutterBinding mocks HttpClient (400s),
// which would break the real-loopback integration test in host_test.
void main() {
  group('method channel node host state machine', () {
    const channel = MethodChannel('test/node');
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('idempotent + concurrent starts merge, one native call', () async {
      var starts = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'startNode') {
          starts++;
          await Future<void>.delayed(const Duration(milliseconds: 50));
          return 4321;
        }
        return null;
      });
      final host = MethodChannelNodeHost(channel);
      final results = await Future.wait([
        host.start(bundlePath: '/b/index.js', dataDir: '/d'),
        host.start(bundlePath: '/b/index.js', dataDir: '/d'),
      ]);
      expect(results, [4321, 4321]);
      expect(starts, 1);
      // Already running same bundle: reuse, no new native call.
      expect(await host.start(bundlePath: '/b/index.js', dataDir: '/d'), 4321);
      expect(starts, 1);
    });

    test('failure cleans up via stopNode, retry can succeed', () async {
      var starts = 0;
      var stops = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'startNode') {
          starts++;
          if (starts == 1) {
            throw PlatformException(
                code: 'NODE_START_FAILED', message: 'boom');
          }
          return 8765;
        }
        if (call.method == 'stopNode') stops++;
        return null;
      });
      final host = MethodChannelNodeHost(channel);
      await expectLater(
        host.start(bundlePath: '/b/index.js', dataDir: '/d'),
        throwsA(isA<PlatformException>()),
      );
      expect(stops, 1); // poisoned :node process killed for fresh retry
      expect(host.state, NodeHostState.stopped);
      expect(await host.start(bundlePath: '/b/index.js', dataDir: '/d'), 8765);
      expect(starts, 2);
    });

    test('different bundle stops old first', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'startNode') {
          return (call.arguments as Map)['bundlePath'] == '/a.js' ? 1111 : 2222;
        }
        return null;
      });
      final host = MethodChannelNodeHost(channel);
      expect(await host.start(bundlePath: '/a.js', dataDir: '/d'), 1111);
      expect(await host.start(bundlePath: '/b.js', dataDir: '/d'), 2222);
      expect(calls, ['startNode', 'stopNode', 'startNode']);
    });
  });
}
