// Node host abstraction (formalized from the stage-0 POC).
//
// Desktop (Mac/Windows): spawn bundled node as a child process running
// host_runner.js, which injects the host globals the bundle expects
// (catServerFactory / catDartServerPort / messageToDart), requires the
// bundle and calls start(). Crash = process exit; we restart with backoff.
//
// Android/TV & iOS: nodejs-mobile runs Node in-process (separate thread;
// Android can use a :remote process). That implementation is NOT in this
// POC - it needs native integration and real-device verification.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

enum NodeHostState { stopped, starting, running, crashed, restarting }

abstract class NodeHost {
  NodeHostState get state;
  int? get port;
  Stream<NodeHostState> get states;
  Future<int> start({required String bundlePath, required String dataDir});
  Future<void> stop();
}

class DesktopNodeHost implements NodeHost {
  DesktopNodeHost({required this.nodeBinary, required this.hostRunnerPath, this.maxRestarts = 3});

  final String nodeBinary;
  final String hostRunnerPath;
  final int maxRestarts;

  Process? _proc;
  int? _port;
  NodeHostState _state = NodeHostState.stopped;
  final _states = StreamController<NodeHostState>.broadcast();
  String? _bundlePath;
  String? _dataDir;
  int _restarts = 0;
  bool _stopping = false;
  int _generation = 0;
  Completer<int>? _portReady;
  String lastStderr = '';

  @override
  NodeHostState get state => _state;
  @override
  int? get port => _port;
  int? get pid => _proc?.pid;
  @override
  Stream<NodeHostState> get states => _states.stream;

  void _set(NodeHostState s) {
    _state = s;
    _states.add(s);
  }

  Future<int>? _starting;

  bool _sameTarget(String bundlePath, String dataDir) =>
      _bundlePath == bundlePath && _dataDir == dataDir;

  @override
  Future<int> start({required String bundlePath, required String dataDir}) async {
    // Idempotent: already running the same bundle -> reuse the port;
    // concurrent starts for the same bundle merge into one spawn.
    if (_state == NodeHostState.running &&
        _port != null &&
        _sameTarget(bundlePath, dataDir)) {
      return _port!;
    }
    final inFlight = _starting;
    if (inFlight != null && _sameTarget(bundlePath, dataDir)) return inFlight;
    if (_state == NodeHostState.restarting && _sameTarget(bundlePath, dataDir)) {
      return _portReady!.future;
    }
    if (_proc != null || inFlight != null) await stop();
    _bundlePath = bundlePath;
    _dataDir = dataDir;
    _stopping = false;
    _restarts = 0;
    final future = _spawn();
    _starting = future;
    try {
      return await future;
    } finally {
      if (identical(_starting, future)) _starting = null;
    }
  }

  Future<int> _spawn() async {
    final gen = ++_generation;
    _set(_restarts == 0 ? NodeHostState.starting : NodeHostState.restarting);
    await Directory(_dataDir!).create(recursive: true);
    _portReady = Completer<int>();
    final proc = await Process.start(
      nodeBinary,
      [hostRunnerPath, _bundlePath!],
      workingDirectory: _dataDir,
      environment: {
        'ONLY_DATA_DIR': _dataDir!,
        if (File('$_dataDir/ca-certificates.crt').existsSync())
          'NODE_EXTRA_CA_CERTS': '$_dataDir/ca-certificates.crt',
      },
    );
    _proc = proc;
    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      // Host runner prints exactly one machine line: PORT=<n>
      if (line.startsWith('PORT=') && !(_portReady?.isCompleted ?? true)) {
        _port = int.parse(line.substring(5));
        _set(NodeHostState.running);
        _portReady!.complete(_port);
      }
    });
    proc.stderr.transform(utf8.decoder).listen((e) { lastStderr += e; });
    unawaited(proc.exitCode.then((code) async {
      if (_stopping || gen != _generation) return; // stale process from before a restart
      _port = null;
      _set(NodeHostState.crashed);
      if (!(_portReady?.isCompleted ?? true)) {
        _portReady!.completeError(StateError('node host exited ($code) before PORT: $lastStderr'));
        return;
      }
      if (_restarts < maxRestarts) {
        _restarts++;
        await Future<void>.delayed(Duration(milliseconds: 300 * _restarts));
        if (!_stopping && gen == _generation) {
          try {
            await _spawn();
          } catch (_) {
            _set(NodeHostState.crashed);
          }
        }
      }
    }));
    return _portReady!.future.timeout(const Duration(seconds: 30));
  }

  @override
  Future<void> stop() async {
    _stopping = true;
    _starting = null;
    _generation++; // invalidate pending exit handlers
    final proc = _proc;
    _proc = null;
    if (proc != null) {
      proc.kill(ProcessSignal.sigterm);
      await proc.exitCode.timeout(const Duration(seconds: 5), onTimeout: () {
        proc.kill(ProcessSignal.sigkill);
        return -9;
      });
    }
    _port = null;
    _set(NodeHostState.stopped);
  }
}

void unawaited(Future<void> f) {}

/// Android/TV + iOS host: native side runs digidem nodejs-mobile (Node 24)
/// and reports the loopback port back over a MethodChannel.
/// Android runs Node in a `:node` process (see AndroidManifest/NodeService);
/// iOS is in-process jitless, cannot restart, and is UNVERIFIED on a real
/// device in this first batch - start() surfaces the native error verbatim
/// instead of pretending success.
class MethodChannelNodeHost implements NodeHost {
  MethodChannelNodeHost(this._channel);

  final MethodChannel _channel;
  NodeHostState _state = NodeHostState.stopped;
  int? _port;
  String? _bundlePath;
  String? _dataDir;
  Future<int>? _starting;
  Future<void>? _stopping;
  final _states = StreamController<NodeHostState>.broadcast();

  @override
  NodeHostState get state => _state;
  @override
  int? get port => _port;
  @override
  Stream<NodeHostState> get states => _states.stream;

  void _set(NodeHostState s) {
    _state = s;
    _states.add(s);
  }

  bool _sameTarget(String bundlePath, String dataDir) =>
      _bundlePath == bundlePath && _dataDir == dataDir;

  @override
  Future<int> start({required String bundlePath, required String dataDir}) async {
    // Idempotent start (root-cause fix for "node already started"):
    // running the same bundle -> reuse port; concurrent same-bundle
    // starts merge into the in-flight future; a different bundle first
    // stops the old :node process and waits for it to die.
    if (_state == NodeHostState.running &&
        _port != null &&
        _sameTarget(bundlePath, dataDir)) {
      return _port!;
    }
    final inFlight = _starting;
    if (inFlight != null && _sameTarget(bundlePath, dataDir)) return inFlight;
    if (_stopping != null) await _stopping;
    if (_state == NodeHostState.running || _starting != null) await stop();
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
      // Failure cleanup: kill the :node process so its "started" flag
      // dies with it and a retry binds a fresh process instead of
      // hitting "node already started in this process".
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

  @override
  Future<void> stop() {
    // Concurrent stops merge; native stopNode now completes only after
    // the :node process death is confirmed (or its safety timeout).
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
      // iOS cannot stop/restart in-process Node; surface via state only.
    }
    _port = null;
    _bundlePath = null;
    _dataDir = null;
    _set(NodeHostState.stopped);
  }
}
