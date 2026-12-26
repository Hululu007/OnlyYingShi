// Desktop host runner: injects host globals, loads a bundle, starts it,
// prints PORT=<n> for the Dart side. This is the Mac/Windows design;
// Android/iOS use nodejs-mobile with an equivalent native shim.
const http = require('http');
const fs = require('fs');
const path = require('path');

let server = null;
// Request-scoped error boundary: the bundle handler is raw http; an
// async throw inside it (e.g. while building /config) otherwise becomes
// an unhandled rejection that kills the whole Node process, and Dart
// only sees "Connection reset by peer" with no cause. Catch per
// request, log the full stack, answer 500 JSON, keep serving.
globalThis.catServerFactory = (handler) => {
  server = http.createServer(async (req, res) => {
    try {
      await handler(req, res);
    } catch (e) {
      reportError('HOST_REQUEST_ERROR ' + req.method + ' ' + req.url, e);
      if (!res.headersSent) {
        res.writeHead(500, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ error: String((e && e.stack) || e).slice(0, 2000) }));
      } else {
        try { res.destroy(); } catch {}
      }
    }
  });
  server.on('clientError', (e, socket) => {
    reportError('HOST_CLIENT_ERROR', e);
    try { socket.destroy(); } catch {}
  });
  return server;
};
globalThis.catDartServerPort = () => 0;
globalThis.messageToDart = async () => null;

async function main() {
  const bundle = path.resolve(process.argv[2]);
  if (process.env.ONLY_DATA_DIR) process.chdir(process.env.ONLY_DATA_DIR);
  const mod = require(bundle);
  const ret = await mod.start({});
  const srv = (ret && typeof ret.listen === 'function') ? ret : server;
  if (!srv || !srv.listening) {
    // Some bundles create but do not listen; host listens on loopback.
    await new Promise((resolve) => srv.listen(0, '127.0.0.1', resolve));
  }
  process.stdout.write('PORT=' + srv.address().port + '\n');
  // Android :node process has no stdout pipe back to Dart; it polls
  // this file instead (ONLY_PORT_FILE set by the JNI bridge).
  if (process.env.ONLY_PORT_FILE) {
    fs.writeFileSync(process.env.ONLY_PORT_FILE, String(srv.address().port));
  }
  const shutdown = async () => {
    try { if (mod.stop) await mod.stop(); } catch {}
    process.exit(0);
  };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
}
function reportError(tag, e) {
  // Full stack, capped: on Android stderr is dup2'd to node.log and
  // ONLY_ERROR_FILE points at the same file, so the UI error detail
  // shows the real cause instead of a bare exit code.
  const text = tag + ' ' + String((e && e.stack) || e).slice(0, 4000) + '\n';
  try { process.stderr.write(text); } catch {}
  if (process.env.ONLY_ERROR_FILE) {
    try { fs.appendFileSync(process.env.ONLY_ERROR_FILE, text); } catch {}
  }
}
process.on('uncaughtException', (e) => { reportError('HOST_UNCAUGHT', e); process.exit(1); });
process.on('unhandledRejection', (e) => { reportError('HOST_UNHANDLED_REJECTION', e); process.exit(1); });
main().catch((e) => {
  reportError('HOST_ERROR', e);
  process.exit(1);
});
