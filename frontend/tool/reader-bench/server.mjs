import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';

async function listen(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return 'http://127.0.0.1:' + server.address().port;
}

function scripts(upstream, sameOrigin) {
  const sources = new Map();
  for (const name of ['synctv_p2p_bridge.js', 'synctv_service_worker.js', 'violet_reader.js']) {
    const file = new URL('../../web/' + name, import.meta.url);
    let source = readFileSync(file, 'utf8');
    if (!sameOrigin && name === 'violet_reader.js') {
      // Permit only this ephemeral loopback fixture origin and path in the
      // served test copy. The app file and same-origin runs are untouched.
      const marker = 'function allowed(url) {';
      if (source.split(marker).length !== 2) throw Error('Update the loopback test adapter');
      const pattern = '/^\\/sample\\/\\d+\\/(front\\.mp4|tail\\.mp4|vp9\\.webm|avc\\.mkv)$/';
      const guard = 'if (url.origin === ' + JSON.stringify(upstream) +
        ' && !url.username && !url.password && !url.hash && !url.search' +
        ' && ' + pattern + '.test(url.pathname)) return true;';
      source = source.replace(marker, marker + '\n    ' + guard);
    }
    sources.set('/' + name, source);
  }
  return sources;
}

function sendFile(req, res, item, origin, options) {
  const { bytes, log } = item;
  const elapsed = () => Math.round(performance.now() - item.began);
  const row = { ms: elapsed(), method: req.method, range: req.headers.range || null, bytes: 0 };
  log.push(row);
  let timer;
  res.on('close', () => {
    clearTimeout(timer);
    row.endMs = elapsed();
    row.status = res.statusCode;
    row.cut = !res.writableFinished;
  });

  if (item.cors === 'on') {
    res.setHeader('Access-Control-Allow-Origin', origin);
    res.setHeader('Access-Control-Allow-Methods', 'HEAD, GET, OPTIONS');
    res.setHeader('Access-Control-Allow-Headers', 'Range, If-Range, If-None-Match');
    res.setHeader('Access-Control-Expose-Headers', 'Accept-Ranges, Content-Length, Content-Range, ETag');
  }
  if (req.method === 'OPTIONS') return res.writeHead(204).end();
  if (!['GET', 'HEAD'].includes(req.method)) return res.writeHead(405).end();
  if (req.headers.authorization || req.headers.cookie) return res.writeHead(403).end();
  const match = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range);
  const start = match ? Number(match[1]) : 0;
  const end = match?.[2] ? Math.min(Number(match[2]), bytes.length - 1) : bytes.length - 1;
  if ((req.headers.range && !match) || start > end) {
    return res.writeHead(416, { 'Content-Range': 'bytes */' + bytes.length }).end();
  }
  if (match) res.setHeader('Content-Range', 'bytes ' + start + '-' + end + '/' + bytes.length);
  row.start = start;
  row.end = end;
  res.setHeader('Content-Length', end - start + 1);
  res.setHeader('Accept-Ranges', 'bytes');
  res.setHeader('Content-Type', item.mime);
  res.setHeader('ETag', '"fixture-' + item.file + '-' + bytes.length + '"');
  res.setHeader('Cache-Control', 'no-store');
  res.statusCode = match ? 206 : 200;

  // Limit each request separately. Apply one optional service interruption
  // per trial after the first long response reaches 256 KiB.
  const rate = options.rate * 1024;
  const shared = options.shared * 1024;
  const slowest = Math.min(rate || Infinity, shared || Infinity);
  const size = slowest < Infinity ? Math.min(32768, Math.max(1024, Math.round(slowest / 32))) : 65536;
  function transmit() {
    if (res.destroyed) return;
    if (shared && req.method === 'GET') {
      // One shared transmission clock per file. Reserve at most one chunk
      // per response so that an active request cannot occupy the whole link.
      const now = performance.now();
      const slot = Math.max(now, item.availableAt || 0);
      const length = Math.min(size, end - start + 1 - row.bytes);
      item.availableAt = slot + 1000 * length / shared;
      if (slot > now) {
        timer = setTimeout(send, slot - now);
        return;
      }
    }
    send();
  }
  function send() {
    if (res.destroyed) return;
    if (!row.bytes) row.firstMs = elapsed();
    if (req.method === 'HEAD') return res.end();
    const at = start + row.bytes;
    const buf = bytes.subarray(at, Math.min(end + 1, at + size));
    const flowing = res.write(buf);
    row.bytes += buf.length;
    if (at + buf.length > end) return res.end();
    let delay = 0;
    if (!item.hiccup && options.jitter && row.bytes >= 256 * 1024) {
      item.hiccup = true;
      row.pauseMs = options.jitter;
      delay = options.jitter;
    }
    if (rate) delay = row.firstMs + (row.pauseMs || 0) + 1000 * row.bytes / rate - elapsed();
    function schedule() {
      if (delay > 0) timer = setTimeout(transmit, delay);
      else setImmediate(transmit);
    }
    if (flowing) schedule();
    else res.once('drain', schedule);
  }
  timer = setTimeout(transmit, options.latency);
}

export async function serve(options) {
  let current;
  let origin;
  function handleFile(req, res) {
    if (!current || req.url !== current.path) return res.writeHead(404).end();
    return sendFile(req, res, current, origin, options);
  }
  const media = createServer(handleFile);
  const upstream = await listen(media);
  let app;
  function close() {
    for (const server of [media, app]) {
      server?.close();
      server?.closeAllConnections();
    }
  }
  try {
    const sources = scripts(upstream, options.sameOrigin);
    app = createServer((req, res) => {
      if (options.sameOrigin && req.url === current?.path) return handleFile(req, res);
      const path = req.url.split('?')[0];
      res.setHeader('Cache-Control', 'no-store');
      if (path === '/') {
        if (options.freezeTest) {
          res.setHeader('Content-Security-Policy', "connect-src 'self' blob:; font-src 'self' data:");
        }
        return res.writeHead(200, { 'Content-Type': 'text/html' }).end(
          '<!doctype html><body><script src="/synctv_p2p_bridge.js"></script>' +
          (options.freezeTest ? '<script src="/passkeys_bundle.js"></script>' : '') +
          '<script src="/violet_reader.js"></script></body>');
      }
      if (sources.has(path)) {
        return res.writeHead(200, { 'Content-Type': 'text/javascript' }).end(sources.get(path));
      }
      if (options.freezeTest &&
          /^\/(?:passkeys_bundle\.js|flutter_bootstrap\.js|main\.dart\.js|canvaskit\/(?:chromium\/)?canvaskit\.(?:js|wasm))$/.test(path)) {
        const mime = path.endsWith('.wasm') ? 'application/wasm' : 'text/javascript';
        try {
          const file = new URL('../../build/reader-freeze' + path, import.meta.url);
          const bytes = readFileSync(file);
          return res.writeHead(200, { 'Content-Type': mime }).end(bytes);
        } catch {
          return res.writeHead(404).end();
        }
      }
      res.writeHead(404).end();
    });
    origin = await listen(app);
    return {
      origin, upstream, close,
      begin(item) {
        current = { ...item, log: [], began: performance.now() };
        return current.log;
      },
    };
  } catch (error) {
    close();
    throw error;
  }
}
