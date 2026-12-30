'use strict';
// Only影视 host runner — ONE source, two deliveries:
//   desktop: Dart-embedded copy (lib/host/host_runner_script.dart,
//            generated from this file by tool/generate_host_runner_dart.py)
//   Android: extracted from flutter_assets by NodeHostController and run
//            inside the :node process via libnode (argv: runner, bundle).
//
// Merged semantics:
//   CupO-X side: catServerFactory forces every bundle server onto
//     127.0.0.1:0 (random port, multi-bundle safe), hardcoded listen
//     ports 8888/9988/9977 are intercepted to ephemeral, sibling
//     index.config.js is loaded and start({root, cacheRoot, port: 0})
//     is called, READY is only reported after /config answers 200 with
//     sites/video, stdin EOF (desktop) / SIGTERM shuts the bundle down.
//   Only影视 side: per-request error boundary (a throwing handler answers
//     500 JSON with the full stack logged instead of killing Node and
//     surfacing as a bare "Connection reset by peer"), messageToDart is
//     forwarded to the Dart action server, uncaught errors log the full
//     stack to stderr + ONLY_ERROR_FILE, Android reports the port via
//     ONLY_PORT_FILE (written only after /config is ready).
const fs = require('fs');
const http = require('http');
const path = require('path');

let bundlePath = process.argv[2] ? path.resolve(process.argv[2]) : '';
const cfgArg = process.argv[3] || '';
let workDir = process.argv[4] || process.env.ONLY_DATA_DIR || process.cwd();
const isSupervisorMode = process.env.ONLY_SUPERVISOR === '1';
const isAndroidPortFileMode = !!process.env.ONLY_PORT_FILE;

function reportError(tag, e) {
  // Full stack, capped: on Android stderr is dup2'd to node.log and
  // ONLY_ERROR_FILE points at the same file, so the UI error detail
  // shows the real cause instead of a bare exit code.
  const text = tag + ' ' + String((e && e.stack) || e).slice(0, 4000) + '\n';
  try { process.stderr.write(text); } catch (_) {}
  if (process.env.ONLY_ERROR_FILE) {
    try { fs.appendFileSync(process.env.ONLY_ERROR_FILE, text); } catch (_) {}
  }
}

// ---------------------------------------------------------------------------
// Server capture: every bundle server binds 127.0.0.1:0.
// ---------------------------------------------------------------------------
const capturedServers = [];

function bindEphemeralServer(srv) {
  if (!srv || srv.__onlyWrapped) return srv;
  srv.__onlyWrapped = true;
  const origListen = srv.listen.bind(srv);
  srv.listen = function (...args) {
    const cb = [...args].reverse().find((a) => typeof a === 'function');
    return origListen({ port: 0, host: '127.0.0.1' }, cb);
  };
  if (!capturedServers.includes(srv)) capturedServers.push(srv);
  return srv;
}

// Intercept only classic CatPaw hardcoded ports (8888/9988/9977) on direct
// http.Server.listen calls (mini-engines that bypass catServerFactory),
// leaving auxiliary ports (e.g. danmu_api 9321) untouched.
const CATPAW_DEFAULT_PORTS = new Set([8888, 9988, 9977]);
const origProtoListen = http.Server.prototype.listen;
http.Server.prototype.listen = function (...args) {
  if (!this.__onlyWrapped) {
    let requestedPort = null;
    if (typeof args[0] === 'number') requestedPort = args[0];
    else if (args[0] && typeof args[0] === 'object' && typeof args[0].port === 'number') {
      requestedPort = args[0].port;
    }
    if (isSupervisorMode || (requestedPort !== null && CATPAW_DEFAULT_PORTS.has(requestedPort))) {
      const cb = [...args].reverse().find((a) => typeof a === 'function');
      this.__onlyWrapped = true;
      if (!capturedServers.includes(this)) capturedServers.push(this);
      if (requestedPort !== null && CATPAW_DEFAULT_PORTS.has(requestedPort)) {
        return origProtoListen.call(this, { port: 0, host: '127.0.0.1' }, cb);
      }
      return origProtoListen.apply(this, args);
    }
  }
  return origProtoListen.apply(this, args);
};

// Request-scoped error boundary: the bundle handler is raw http; an
// async throw inside it (e.g. while building /config) otherwise becomes
// an unhandled rejection that kills the whole Node process, and Dart
// only sees "Connection reset by peer" with no cause. Catch per
// request, log the full stack, answer 500 JSON, keep serving.
globalThis.catServerFactory = (handler) => {
  const server = http.createServer(async (req, res) => {
    try {
      await handler(req, res);
    } catch (e) {
      reportError('HOST_REQUEST_ERROR ' + req.method + ' ' + req.url, e);
      if (!res.headersSent) {
        res.writeHead(500, { 'content-type': 'application/json' });
        res.end(JSON.stringify({
          error: String((e && e.message) || e),
          stack: String((e && e.stack) || e).slice(0, 2000),
        }));
      } else {
        try { res.destroy(); } catch (_) {}
      }
    }
  });
  server.on('clientError', (e, socket) => {
    reportError('HOST_CLIENT_ERROR', e);
    try { socket.destroy(); } catch (_) {}
  });
  return bindEphemeralServer(server);
};

// ---------------------------------------------------------------------------
// Dart action channel (messageToDart / catDartServerPort).
// Desktop: ONLY_DART_PORT / ONLY_BUNDLE_KEY env from Process.start.
// Android: JNI sets neither, Dart drops dart_port.txt / bundle_key.txt
// into the data dir (= cwd) before start. Re-read per call so a stale
// file from a previous bundle never pins us to a dead port.
// ---------------------------------------------------------------------------
function readSidecar(name) {
  try {
    return fs.readFileSync(path.join(process.cwd(), name), 'utf8').trim();
  } catch (_) { return ''; }
}
function dartPort() {
  if (process.env.ONLY_DART_PORT) return Number(process.env.ONLY_DART_PORT) || 0;
  return Number(readSidecar('dart_port.txt')) || 0;
}
function bundleKey() {
  return process.env.ONLY_BUNDLE_KEY || readSidecar('bundle_key.txt') || '';
}
globalThis.catDartServerPort = () => dartPort();

// UZN-style actions answer with a {success, message, data} envelope;
// save/queryProfile are the documented exception (bare values), and
// toast/danmuPush/urlPush/getPlayInfo keep the classic bare shapes.
// When the Dart side is unreachable we synthesize the same shape the
// bundle expects instead of a bare null it cannot parse.
const ENVELOPE_ACTIONS = new Set([
  'openInternalWebview', 'openExternalWebview', 'queryTabs', 'switchTab',
  'openSearch', 'openVodDetail', 'openVideoPlayer', 'queryHistory',
  'restartSubscription', 'queryAppInfo',
]);
function actionFallback(action, message) {
  if (ENVELOPE_ACTIONS.has(action)) {
    return { success: false, message: message || '宿主未响应', data: null };
  }
  if (action === 'queryProfile' || action === 'getPlayInfo') return {};
  return null;
}

// Source -> shell actions. Accepts both messageToDart({action, opt})
// and messageToDart(action, opt); forwards {action, opt, bundle} to the
// Dart action server on loopback and returns its JSON verbatim, so
// queryProfile/getPlayInfo/envelope actions get real values.
globalThis.messageToDart = async (msg, optArg) => {
  let action = '';
  let opt = {};
  if (typeof msg === 'string') {
    action = msg;
    opt = (optArg && typeof optArg === 'object') ? optArg : {};
  } else if (msg && typeof msg === 'object') {
    action = String(msg.action || '');
    if (msg.opt && typeof msg.opt === 'object') {
      opt = msg.opt;
    } else {
      const rest = Object.assign({}, msg);
      delete rest.action;
      opt = rest;
    }
  }
  const port = dartPort();
  if (!port) return actionFallback(action, '宿主 action 通道未就绪');
  try {
    const body = JSON.stringify({ action, opt, bundle: bundleKey() });
    const result = await new Promise((resolve, reject) => {
      const req = http.request(
        {
          host: '127.0.0.1', port, path: '/action', method: 'POST',
          headers: {
            'content-type': 'application/json',
            'content-length': Buffer.byteLength(body),
          },
        },
        (res) => {
          let data = '';
          res.on('data', (c) => { data += c; });
          res.on('end', () => resolve(data));
        });
      req.on('error', reject);
      // Authorization dialogs (queryHistory / restartSubscription /
      // first-time external opens) are answered by a human; 15s was
      // too short and silently denied slow taps. Dart caps its own
      // dialog wait below this ceiling.
      req.setTimeout(60000, () => req.destroy(new Error('action timeout')));
      req.end(body);
    });
    try { return JSON.parse(result); } catch (_) { return result; }
  } catch (e) {
    reportError('HOST_ACTION_ERROR ' + action, e);
    return actionFallback(action, '宿主 action 调用失败');
  }
};

// ---------------------------------------------------------------------------
// /config readiness probe: READY (stdout line / port file) is reported
// only once /config truly answers, so Dart never races a half-booted
// bundle (the Android "connection reset on /config" cold-start bug).
// ---------------------------------------------------------------------------
function probeConfig(port) {
  return new Promise((resolve) => {
    const req = http.request(
      { hostname: '127.0.0.1', port, path: '/config', method: 'GET', timeout: 3000 },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const body = Buffer.concat(chunks).toString('utf8');
          resolve({ status: res.statusCode || 0, body });
        });
      }
    );
    req.on('error', () => resolve({ status: 0, body: '' }));
    req.on('timeout', () => { req.destroy(); resolve({ status: 0, body: '' }); });
    req.end();
  });
}

let startSettled = false;
let readyReported = false;
let startSettledAt = 0;
let startReturnValue = null;

function captureStartReturn(ret) {
  startReturnValue = ret;
  const candidates = [];
  if (ret && typeof ret === 'object') {
    if (typeof ret.listen === 'function' && typeof ret.address === 'function') {
      candidates.push(ret);
    }
    if (ret.server && typeof ret.server.listen === 'function') {
      candidates.push(ret.server);
    }
  }
  for (const srv of candidates) bindEphemeralServer(srv);
}

async function waitForReady(timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  let autoListened = false;
  while (Date.now() < deadline) {
    for (const srv of capturedServers) {
      let addr = null;
      try { addr = srv.address && srv.address(); } catch (_) {}
      if (addr && typeof addr === 'object' && addr.port) {
        const r = await probeConfig(addr.port);
        if (r.status === 200 && r.body && (r.body.includes('"sites"') || r.body.includes('"video"'))) {
          return { port: addr.port, configJson: r.body };
        }
      }
    }
    // Some bundles create the server via catServerFactory but expect
    // the host to listen. Only auto-listen after start() settled and
    // a grace period passed with nothing listening, so a bundle that
    // listens asynchronously itself is not double-listened.
    if (!autoListened && startSettled && Date.now() - startSettledAt > 800) {
      const anyListening = capturedServers.some((s) => {
        try { const a = s.address && s.address(); return !!(a && a.port); }
        catch (_) { return false; }
      });
      if (!anyListening && capturedServers.length > 0) {
        autoListened = true;
        for (const srv of capturedServers) {
          try { srv.listen(0, '127.0.0.1'); } catch (e) {
            reportError('HOST_AUTO_LISTEN_ERROR', e);
          }
        }
      }
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  return null;
}

// ---------------------------------------------------------------------------
// Shutdown: desktop parent death (stdin EOF) must not orphan Node.
// Android stdin is not a pipe from Dart, so stdin hooks are desktop
// only (ONLY_STDIN_SHUTDOWN=1 set by the Dart Process.start env).
// ---------------------------------------------------------------------------
let bundleModule = null;
let shuttingDown = false;
async function shutdown() {
  if (shuttingDown) return;
  shuttingDown = true;
  try {
    if (bundleModule && typeof bundleModule.stop === 'function') {
      await Promise.race([
        Promise.resolve(bundleModule.stop()),
        new Promise((r) => setTimeout(r, 1500)),
      ]);
    }
  } catch (_) {}
  for (const s of capturedServers) {
    try { s.close(); } catch (_) {}
  }
  process.exit(0);
}
if (process.env.ONLY_STDIN_SHUTDOWN === '1') {
  process.stdin.resume();
  process.stdin.on('end', shutdown);
  process.stdin.on('close', shutdown);
  process.stdin.on('error', shutdown);
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

// After READY the bundle is serving /config: a stray rejection from
// background work (danmu_api warm-up search, pan token refresh, ...)
// must not kill the whole cat source. Measured on dist local package:
// danmu warm-up runs after listen; on Android its network failure
// surfaced as unhandledRejection, Node exited, and Dart then probed a
// dead port (connection refused) for the full budget. Before READY an
// uncaught error is a genuine boot failure: exit so the host reports
// it fast instead of waiting out the ready timeout.
// v1.4.1: never exit on stray async errors, even before READY.
// On a slow phone danmu/pan warm-up can reject before /config is
// ready; exiting there made local-package import fail with
// connection-refused although the bundle itself was fine (dist
// package verified serving /config on desktop). Genuine boot
// failure still surfaces via waitForReady timeout + logged stack.
process.on('uncaughtException', (e) => {
  reportError('HOST_UNCAUGHT', e);
});
process.on('unhandledRejection', (e) => {
  reportError('HOST_UNHANDLED_REJECTION', e);
});

async function loadBundle() {
  if (!bundlePath) throw new Error('host_runner: bundle path argv missing');
  fs.mkdirSync(workDir, { recursive: true });
  process.chdir(workDir);
  let cfgPath = cfgArg;
  if (!cfgPath) {
    const sibling = path.join(path.dirname(bundlePath), 'index.config.js');
    if (fs.existsSync(sibling)) cfgPath = sibling;
  }
  let cfg = {};
  if (cfgPath && fs.existsSync(cfgPath)) {
    try {
      const loadedCfg = require(cfgPath);
      cfg = (loadedCfg && loadedCfg.default) ? loadedCfg.default : loadedCfg;
    } catch (e) {
      reportError('HOST_CONFIG_LOAD_ERROR ' + cfgPath, e);
      cfg = {};
    }
  }
  const mod = require(bundlePath);
  bundleModule = mod;
  const startFn = (mod && typeof mod.start === 'function')
    ? mod.start
    : (mod && mod.default && typeof mod.default.start === 'function'
      ? mod.default.start : null);
  if (!startFn) throw new Error('bundle does not export start()');
  const bootCfg = Object.assign({}, cfg || {}, {
    root: workDir,
    cacheRoot: workDir,
    port: 0,
  });
  startSettled = false;
  startSettledAt = 0;
  Promise.resolve()
    .then(() => startFn(bootCfg))
    .then((ret) => { captureStartReturn(ret); })
    .catch((err) => { reportError('HOST_START_WARNING', err); })
    .finally(() => {
      startSettled = true;
      startSettledAt = Date.now();
    });
  const readyTimeoutMs = Number(process.env.ONLY_READY_TIMEOUT_MS) ||
    (isAndroidPortFileMode || isSupervisorMode ? 75000 : 18000);
  const ready = await waitForReady(readyTimeoutMs);
  if (!ready) throw new Error('timed out waiting for /config endpoint');
  return ready;
}

// ---------------------------------------------------------------------------
// Supervisor mode (iOS): Node runs in-process and can start only ONCE
// per app process; there is no :node process to kill when switching
// sources. The runner therefore stays alive as a supervisor: Dart
// POSTs /__only/start {bundlePath,dataDir} and /__only/stop to a
// loopback control server whose port is written to ONLY_PORT_FILE.
// Stop = bundle stop() + close every captured server + clear timers
// the bundle created + drop require-cache entries it loaded + restore
// host globals, so the next bundle loads clean in the same process.
// Gated by ONLY_SUPERVISOR=1; Android/desktop paths are untouched.
// ---------------------------------------------------------------------------
const supervisorTimers = new Set();
let supervisorTrackingTimers = false;
if (isSupervisorMode) {
  const origSetTimeout = globalThis.setTimeout;
  const origSetInterval = globalThis.setInterval;
  globalThis.setTimeout = function (...args) {
    const id = origSetTimeout.apply(this, args);
    if (supervisorTrackingTimers) supervisorTimers.add(id);
    return id;
  };
  globalThis.setInterval = function (...args) {
    const id = origSetInterval.apply(this, args);
    if (supervisorTrackingTimers) supervisorTimers.add(id);
    return id;
  };
  const origSetImmediate = globalThis.setImmediate;
  globalThis.setImmediate = function (...args) {
    const id = origSetImmediate.apply(this, args);
    if (supervisorTrackingTimers) supervisorTimers.add(id);
    return id;
  };
  // A bundle calling process.exit must not kill the whole iOS app:
  // in-process Node cannot restart, so exit is downgraded to a log.
  process.exit = function (code) {
    reportError('HOST_SUPERVISOR_EXIT_BLOCKED', new Error('bundle process.exit(' + code + ') blocked'));
  };
}
let supervisorGlobals = null;
let supervisorRequireKeys = null;
let supervisorProcessListeners = null;
let supervisorBundleKey = '';

function supervisorSnapshot() {
  supervisorGlobals = new Map();
  for (const k of Object.getOwnPropertyNames(globalThis)) {
    try { supervisorGlobals.set(k, globalThis[k]); } catch (_) {}
  }
  supervisorRequireKeys = new Set(Object.keys(require.cache));
  supervisorProcessListeners = new Map();
  for (const ev of process.eventNames()) {
    supervisorProcessListeners.set(ev, process.listeners(ev).slice());
  }
}

async function supervisorStopBundle() {
  supervisorTrackingTimers = false;
  if (bundleModule && typeof bundleModule.stop === 'function') {
    try {
      await Promise.race([
        Promise.resolve(bundleModule.stop()),
        new Promise((r) => setTimeout(r, 1500)),
      ]);
    } catch (_) {}
  }
  bundleModule = null;
  for (const srv of capturedServers.splice(0)) {
    try { if (srv.closeAllConnections) srv.closeAllConnections(); } catch (_) {}
    try { srv.close(); } catch (_) {}
  }
  for (const id of supervisorTimers) {
    try { clearTimeout(id); } catch (_) {}
    try { clearInterval(id); } catch (_) {}
  }
  supervisorTimers.clear();
  if (supervisorRequireKeys) {
    for (const k of Object.keys(require.cache)) {
      if (!supervisorRequireKeys.has(k)) delete require.cache[k];
    }
  }
  if (supervisorProcessListeners) {
    for (const ev of process.eventNames()) {
      const keep = supervisorProcessListeners.get(ev) || [];
      for (const fn of process.listeners(ev)) {
        if (!keep.includes(fn)) {
          try { process.removeListener(ev, fn); } catch (_) {}
        }
      }
    }
  }
  if (supervisorGlobals) {
    for (const k of Object.getOwnPropertyNames(globalThis)) {
      if (!supervisorGlobals.has(k)) {
        try { delete globalThis[k]; } catch (_) {}
      }
    }
    for (const [k, v] of supervisorGlobals) {
      try { if (globalThis[k] !== v) globalThis[k] = v; } catch (_) {}
    }
  }
  supervisorBundleKey = '';
  startSettled = false;
  startReturnValue = null;
}

async function supervisorStartBundle(body) {
  await supervisorStopBundle();
  bundlePath = path.resolve(String(body.bundlePath || ''));
  workDir = String(body.dataDir || workDir);
  supervisorBundleKey = String(body.bundleKey || '');
  supervisorTrackingTimers = true;
  try {
    const ready = await loadBundle();
    return { ok: true, port: ready.port, configJson: ready.configJson };
  } catch (e) {
    reportError('HOST_SUPERVISOR_START_ERROR', e);
    await supervisorStopBundle();
    return { ok: false, error: String((e && e.stack) || e).slice(0, 4000) };
  }
}

async function supervisorMain() {
  fs.mkdirSync(workDir, { recursive: true });
  process.chdir(workDir);
  supervisorSnapshot();
  let queue = Promise.resolve();
  const control = http.createServer((req, res) => {
    const send = (obj) => {
      const data = JSON.stringify(obj);
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(data);
    };
    if (req.method === 'GET' && req.url === '/__only/health') {
      send({ ok: true, bundleKey: supervisorBundleKey });
      return;
    }
    if (req.method !== 'POST' ||
        (req.url !== '/__only/start' && req.url !== '/__only/stop')) {
      res.writeHead(404, { 'content-type': 'application/json' });
      res.end('{"ok":false,"error":"not found"}');
      return;
    }
    let raw = '';
    req.on('data', (c) => { raw += c; });
    req.on('end', () => {
      let body = {};
      try { body = raw ? JSON.parse(raw) : {}; } catch (_) {}
      queue = queue.then(async () => {
        if (req.url === '/__only/stop') {
          await supervisorStopBundle();
          send({ ok: true });
        } else {
          send(await supervisorStartBundle(body));
        }
      }).catch((e) => send({ ok: false, error: String(e) }));
    });
  });
  control.__onlyWrapped = true; // supervisor control: never captured/torn down
  await new Promise((resolve, reject) => {
    control.once('error', reject);
    control.listen(0, '127.0.0.1', resolve);
  });
  const port = control.address().port;
  process.stdout.write('__CUPO_CATPAW_SUPERVISOR__' + port + '\n');
  if (process.env.ONLY_PORT_FILE) {
    fs.writeFileSync(process.env.ONLY_PORT_FILE, String(port));
  }
}

async function main() {
  if (isSupervisorMode) {
    await supervisorMain();
    return;
  }
  let ready;
  try {
    ready = await loadBundle();
  } catch (e) {
    process.stdout.write('__CUPO_CATPAW_ERROR__' +
      String((e && e.message) || e).replace(/\r?\n/g, ' | ') + '\n');
    process.exit(1);
    return;
  }
  readyReported = true;
  process.stdout.write('__CUPO_CATPAW_READY__' + JSON.stringify(ready) + '\n');
  if (process.env.ONLY_PORT_FILE) {
    fs.writeFileSync(process.env.ONLY_PORT_FILE, String(ready.port));
  }
}

main().catch((e) => {
  reportError('HOST_ERROR', e);
  try {
    const msg = String((e && e.stack) || e).replace(/\r?\n/g, ' | ');
    process.stdout.write('__CUPO_CATPAW_ERROR__' + msg + '\n');
  } catch (_) {}
  process.exit(1);
});
