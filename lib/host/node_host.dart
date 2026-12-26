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

  @override
  Future<int> start({required String bundlePath, required String dataDir}) async {
    _bundlePath = bundlePath;
    _dataDir = dataDir;
    _stopping = false;
    _restarts = 0;
    return _spawn();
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
      environment: {'ONLY_DATA_DIR': _dataDir!},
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

  @override
  Future<int> start({required String bundlePath, required String dataDir}) async {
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
      _set(NodeHostState.crashed);
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stopNode');
    } catch (_) {
      // iOS cannot stop/restart in-process Node; surface via state only.
    }
    _port = null;
    _set(NodeHostState.stopped);
  }
}
