// Desktop host runner: injects host globals, loads a bundle, starts it,
// prints PORT=<n> for the Dart side. This is the Mac/Windows design;
// Android/iOS use nodejs-mobile with an equivalent native shim.
const http = require('http');
const fs = require('fs');
const path = require('path');

let server = null;
globalThis.catServerFactory = (handler) => {
  server = http.createServer(handler);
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
main().catch((e) => {
  process.stderr.write('HOST_ERROR ' + e.name + ' ' + String(e.message).slice(0, 300) + '\n');
  process.exit(1);
});
