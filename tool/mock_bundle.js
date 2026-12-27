// Self-written minimal fake cat-source bundle for stage-0 host-shape
// verification. Implements the contract observed from a real bundle:
// exports start/stop, uses global catServerFactory, GET /config,
// POST /spider/<key>/home|category|search|detail|play.
// Contains no real source, no external requests.
const http = require('http');

function send(res, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(200, { 'content-type': 'application/json' });
  res.end(body);
}
function readBody(req) {
  return new Promise((resolve) => {
    let data = '';
    req.on('data', (c) => (data += c));
    req.on('end', () => {
      try { resolve(JSON.parse(data || '{}')); } catch { resolve({}); }
    });
  });
}

let server = null;
const panStore = {};
async function start() {
  server = globalThis.catServerFactory(async (req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    if (url.pathname === '/config') {
      return send(res, {
        video: { sites: [
          { key: 'fake1', name: 'Fake One', api: '/spider/fake1', type: 3 },
          { key: 'fake2', name: 'Fake Two', api: '/spider/fake2', type: 3 },
        ]},
        read: { sites: [] }, comic: { sites: [] }, music: { sites: [] }, pan: { sites: [] },
      });
    }
    const pan = url.pathname.match(/^\/(quark|uc|baidu|115)\/cookie$/);
    if (pan) {
      if (req.method === 'GET') return send(res, { cookie: panStore[pan[1]] || '' });
      if (req.method === 'PUT' || req.method === 'POST') {
        const body = await readBody(req);
        panStore[pan[1]] = body.cookie || '';
        return send(res, { ok: true });
      }
    }
    if (url.pathname === '/website/quark/qrcode') {
      return send(res, { qrcode: 'https://example.invalid/qr.png' });
    }
    const m = url.pathname.match(/^\/spider\/([^/]+)\/(home|category|search|detail|play)$/);
    if (m && req.method === 'POST') {
      const body = await readBody(req);
      const action = m[2];
      if (action === 'home') return send(res, {
        class: [{ type_id: '1', type_name: 'Movie' }, { type_id: '2', type_name: 'Series' }],
        filters: {}, list: [{ vod_id: 'v1', vod_name: 'Fake Movie', vod_pic: '', vod_remarks: 'HD' }],
      });
      if (action === 'category') return send(res, {
        page: body.pg || 1, pagecount: 1, total: 1,
        list: [{ vod_id: 'v1', vod_name: 'Fake Movie', vod_pic: '', vod_remarks: 'HD' }],
      });
      if (action === 'search') return send(res, {
        list: body.wd ? [{ vod_id: 'v1', vod_name: 'Fake ' + body.wd, vod_pic: '', vod_remarks: '' }] : [],
      });
      if (action === 'detail') return send(res, {
        list: [{ vod_id: body.id || 'v1', vod_name: 'Fake Movie',
          vod_play_from: 'line1', vod_play_url: 'EP1$fake://play/v1' }],
      });
      if (action === 'play') return send(res, {
        parse: 0, url: 'https://example.invalid/v1.m3u8',
        header: { 'User-Agent': 'OnlyStage0', Referer: 'https://example.invalid/' },
      });
    }
    res.writeHead(404); res.end('not found');
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return server;
}
async function stop() {
  if (server) await new Promise((resolve) => server.close(resolve));
  server = null;
}
module.exports = { start, stop };
