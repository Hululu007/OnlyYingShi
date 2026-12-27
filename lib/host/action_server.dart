/// Dart-side action server for bundle `messageToDart` calls.
///
/// The bundle calls shell capabilities (toast / openInternalWebview /
/// saveProfile / queryProfile / urlPush / getPlayInfo / UZN actions
/// ...) through the host runner, which forwards them here over
/// loopback HTTP as `{action, opt, bundle}` — `bundle` is the host
/// cache key of the calling bundle, injected by the runner so
/// profile storage and authorization grants can be namespaced per
/// bundle (the bundle itself never sees or sets it). The JSON result
/// is returned verbatim: envelope actions answer
/// `{success, message, data}`, save/queryProfile and the classic
/// toast/danmuPush/urlPush/getPlayInfo answer bare values.
library;

import 'dart:convert';
import 'dart:io';

typedef ActionHandler = Future<Object?> Function(
  String action,
  Map<String, dynamic> opt,
  String bundleKey,
);

class ActionServer {
  HttpServer? _server;
  ActionHandler? handler;
  int? get port => _server?.port;

  Future<int> start() async {
    if (_server != null) return _server!.port;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen((req) async {
      try {
        if (req.uri.path != '/action' || req.method != 'POST') {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body);
        final map = decoded is Map
            ? decoded.cast<String, dynamic>()
            : <String, dynamic>{};
        final action = '${map['action'] ?? ''}';
        final bundleKey = '${map['bundle'] ?? ''}';
        final optRaw = map['opt'];
        final Map<String, dynamic> opt;
        if (optRaw is Map) {
          opt = optRaw.cast<String, dynamic>();
        } else if (optRaw != null) {
          opt = <String, dynamic>{'value': optRaw};
        } else {
          // Tolerate flat {action, ...fields} callers.
          opt = Map<String, dynamic>.from(map)
            ..remove('action')
            ..remove('bundle');
        }
        final result = await handler?.call(action, opt, bundleKey);
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(result));
        await req.response.close();
      } catch (_) {
        try {
          req.response.statusCode = 500;
          req.response.write('null');
          await req.response.close();
        } catch (_) {}
      }
    });
    return server.port;
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }
}

/// Process-wide singleton; the shell installs the handler, the graft
/// composition root starts the server before any bundle boots.
final actionServer = ActionServer();
