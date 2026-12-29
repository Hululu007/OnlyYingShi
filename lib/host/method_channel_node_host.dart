/// Android Node host over the `com.onlyyingshi.only_yingshi/node`
/// MethodChannel (MainActivity + NodeHostController state machine +
/// NodeService :node process + libnode JNI).
///
/// Semantics carried over from the pre-graft Only影视 host, all of
/// them real-device lessons:
/// * start is idempotent — same bundle+dataDir reuses the live port,
///   concurrent same-target starts merge into one in-flight future;
/// * a different bundle first stops the old :node process and waits
///   for its death (Node starts once per process; switching sources
///   without killing wedges every later start);
/// * a failed start cleans up by stopping the native side, so a retry
///   binds a fresh process instead of hitting "already started".
library;

import 'dart:async';

import 'package:flutter/services.dart';

enum NodeHostState { stopped, starting, running, crashed }

class MethodChannelNodeHost {
  MethodChannelNodeHost([MethodChannel? channel])
    : _channel =
          channel ?? const MethodChannel('com.onlyyingshi.only_yingshi/node');

  final MethodChannel _channel;
  NodeHostState _state = NodeHostState.stopped;
  int? _port;
  String? _bundlePath;
  String? _dataDir;
  Future<int>? _starting;
  Future<void>? _stopping;
  final _states = StreamController<NodeHostState>.broadcast();

  NodeHostState get state => _state;
  int? get port => _port;
  Stream<NodeHostState> get states => _states.stream;

  bool isRunningSameTarget(String bundlePath, String dataDir) =>
      _state == NodeHostState.running &&
      _port != null &&
      _sameTarget(bundlePath, dataDir);

  void _set(NodeHostState s) {
    _state = s;
    if (!_states.isClosed) _states.add(s);
  }

  bool _sameTarget(String bundlePath, String dataDir) =>
      _bundlePath == bundlePath && _dataDir == dataDir;

  /// Native-side liveness: Dart state alone goes stale when the
  /// :node process is OOM-killed / crashes after reporting a port
  /// (local-package import then probed a dead port for 45s).
  /// Unknown (old native / tests) counts as alive.
  Future<bool> isAliveNative() async {
    try {
      final alive = await _channel.invokeMethod<bool>('nodeAlive');
      return alive ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<int> start({
    required String bundlePath,
    required String dataDir,
  }) async {
    if (isRunningSameTarget(bundlePath, dataDir)) {
      if (await isAliveNative()) return _port!;
      // Cached port belongs to a dead process: reset and boot fresh
      // instead of handing Dart a connection-refused port.
      _port = null;
      _bundlePath = null;
      _dataDir = null;
      _set(NodeHostState.stopped);
    }
    final inFlight = _starting;
    if (inFlight != null && _sameTarget(bundlePath, dataDir)) {
      return inFlight;
    }
    if (_stopping != null) await _stopping;
    if (_state == NodeHostState.running || _starting != null) {
      await stop();
    }
    _bundlePath = bundlePath;
    _dataDir = dataDir;
    final future = _doStart(bundlePath, dataDir);
    _starting = future;
    try {
      return await future;
    } finally {
      if (identical(_starting, future)) _starting = null;
    }
  }

  Future<int> _doStart(String bundlePath, String dataDir) async {
    _set(NodeHostState.starting);
    try {
      final port = await _channel.invokeMethod<int>('startNode', {
        'bundlePath': bundlePath,
        'dataDir': dataDir,
      });
      if (port == null || port <= 0) {
        throw StateError('native node host returned no port');
      }
      _port = port;
      _set(NodeHostState.running);
      return port;
    } catch (e) {
      _port = null;
      _set(NodeHostState.crashed);
      try {
        await _channel.invokeMethod<void>('stopNode');
      } catch (_) {}
      _bundlePath = null;
      _dataDir = null;
      _set(NodeHostState.stopped);
      rethrow;
    }
  }

  /// Concurrent stops merge; native stopNode completes only after the
  /// :node process death is confirmed (or its safety timeout).
  Future<void> stop() {
    return _stopping ??= _doStop().whenComplete(() => _stopping = null);
  }

  Future<void> _doStop() async {
    final inFlight = _starting;
    if (inFlight != null) {
      try {
        await inFlight;
      } catch (_) {}
    }
    try {
      await _channel.invokeMethod<void>('stopNode');
    } catch (_) {
      // Surface state only; a dead channel means a dead process.
    }
    _port = null;
    _bundlePath = null;
    _dataDir = null;
    _set(NodeHostState.stopped);
  }
}
