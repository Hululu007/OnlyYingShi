/// Dart-side action server for bundle `messageToDart` calls.
///
/// The bundle calls shell capabilities (toast / openInternalWebview /
/// saveProfile / queryProfile / urlPush / getPlayInfo ...) through the
/// host runner, which forwards them here over loopback HTTP. The JSON
/// result is returned to the bundle, so queryProfile/getPlayInfo get
/// real values instead of the old always-null stub (which silently
/// broke config/login sites inside sources).
library;

import 'dart:convert';
import 'dart:io';

typedef ActionHandler = Future<Object?> Function(
  String action,
  Map<String, dynamic> opt,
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
        final optRaw = map['opt'];
        final opt = optRaw is Map
            ? optRaw.cast<String, dynamic>()
            : <String, dynamic>{};
        final result = await handler?.call(action, opt);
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
}

/// Process-wide singleton; ShellPage installs the handler.
final actionServer = ActionServer();
