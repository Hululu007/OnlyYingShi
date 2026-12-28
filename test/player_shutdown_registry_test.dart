import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:only_yingshi/core/player/player_shutdown_registry.dart';

void main() {
  test('shutdownAll runs cleanups once and is idempotent', () async {
    var calls = 0;
    PlayerShutdownRegistry.instance.register(() async => calls++);
    await PlayerShutdownRegistry.instance.shutdownAll();
    await PlayerShutdownRegistry.instance.shutdownAll();
    expect(calls, 1);
    expect(PlayerShutdownRegistry.instance.hasLivePlayers, isFalse);
  });

  test('shutdownAll does not hang on wedged cleanup', () async {
    PlayerShutdownRegistry.instance.register(
      () => Completer<void>().future,
    );
    await PlayerShutdownRegistry.instance
        .shutdownAll(timeout: const Duration(milliseconds: 50))
        .timeout(const Duration(seconds: 2));
  });
}
