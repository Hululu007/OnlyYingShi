import 'dart:async';

/// Coordinates player teardown with app/window exit.
///
/// Crash root cause (Mac v1.2.4): NSApplication terminate tore the
/// Flutter engine down while the mpv core thread was still delivering
/// property changes into media_kit_video callbacks whose native side
/// was already freed (SIGSEGV in mp_client_send_property_changes).
/// The player page disposed fire-and-forget, so nothing made exit
/// wait for stop+dispose. Live players register an idempotent
/// cleanup here; the desktop exit hooks await [shutdownAll] before
/// letting the window/app close.
class PlayerShutdownRegistry {
  PlayerShutdownRegistry._();

  static final PlayerShutdownRegistry instance = PlayerShutdownRegistry._();

  final Set<Future<void> Function()> _cleanups = {};
  Future<void>? _shutdownFuture;

  bool get hasLivePlayers => _cleanups.isNotEmpty;

  /// Registers [cleanup]; returns an unregister callback for normal
  /// page disposal. Cleanup itself must be idempotent.
  void Function() register(Future<void> Function() cleanup) {
    _cleanups.add(cleanup);
    return () => _cleanups.remove(cleanup);
  }

  /// Runs every registered cleanup once, concurrently, bounded by
  /// [timeout] so a wedged native player can never hang exit.
  /// Idempotent: repeat calls return the same future.
  Future<void> shutdownAll({
    Duration timeout = const Duration(seconds: 3),
  }) {
    final existing = _shutdownFuture;
    if (existing != null) return existing;
    final future = _run(timeout).whenComplete(() {
      _shutdownFuture = null;
    });
    _shutdownFuture = future;
    return future;
  }

  Future<void> _run(Duration timeout) async {
    final cleanups = List.of(_cleanups);
    _cleanups.clear();
    if (cleanups.isEmpty) return;
    try {
      await Future.wait([
        for (final cleanup in cleanups)
          () async {
            try {
              await cleanup();
            } catch (_) {
              // One player's teardown failure must not block exit.
            }
          }(),
      ]).timeout(timeout);
    } on TimeoutException {
      // Exit proceeds anyway; hanging forever is worse.
    }
  }
}
