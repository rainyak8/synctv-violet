// Real HLS.js, Chrome and FFmpeg over loopback. Count completed encodes
// separately from HTTP requests, including any cancelled by a seek.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { createHandler } from '../mkv/service.mjs';
import { launch } from './chrome.mjs';
import { generate, media } from './fixtures.mjs';

const hls = readFileSync(new URL('../../web/playback/hls-1.7.4.min.js', import.meta.url));
const dir = mkdtempSync(join(tmpdir(), 'violet-adaptive-'));
const servers = [];
const shaped = process.argv.includes('--shaped');
async function listen(handler) {
  const server = createServer(handler);
  servers.push(server);
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return 'http://127.0.0.1:' + server.address().port;
}

// Pace complete responses after encoding so the delay and throughput apply
// only to the gateway-to-player link, independently for each request.
async function relay(gateway, path, res) {
  const ctrl = new AbortController();
  res.once('close', () => ctrl.abort());
  try {
    const reply = await fetch(gateway + path, { signal: ctrl.signal, redirect: 'error' });
    const bytes = Buffer.from(await reply.arrayBuffer());
    await delay(135);
    if (res.destroyed) return;
    res.writeHead(reply.status, {
      'Content-Type': reply.headers.get('content-type') || 'application/octet-stream',
      'Content-Length': bytes.length, 'Cache-Control': 'private, no-store',
    });
    const start = performance.now();
    for (let offset = 0; offset < bytes.length; offset += 16384) {
      const chunk = bytes.subarray(offset, offset + 16384);
      const due = start + (offset + chunk.length) * 1000 / (720 * 1024);
      await delay(Math.max(0, due - performance.now()));
      if (res.destroyed) return;
      res.write(chunk);
    }
    res.end();
  } catch {
    res.destroy();
  }
}

async function play({ source, observeMs }) {
  const video = document.createElement('video');
  Object.assign(video, { muted: true, playsInline: true, width: 640, height: 360 });
  document.body.appendChild(video);
  const engine = new Hls({
    startLevel: 0, startPosition: 80.3, lowLatencyMode: false, backBufferLength: 210,
    maxBufferLength: 60, maxMaxBufferLength: 90, maxBufferSize: 48 * 1024 * 1024,
  });
  const requests = [];
  let buffered = 0;
  video.addEventListener('seeking', () => {
    if (!engine.autoLevelEnabled) return;
    for (let i = 0; i < video.buffered.length; i++) {
      if (video.buffered.start(i) <= video.currentTime && video.currentTime < video.buffered.end(i)) return;
    }
    buffered = 0;
    engine.autoLevelCapping = 0;
    engine.nextAutoLevel = 0;
  });
  engine.on(Hls.Events.MANIFEST_PARSED, () => { engine.autoLevelCapping = 0; });
  engine.on(Hls.Events.FRAG_BUFFERED, (_, { frag }) => {
    if (frag.type === 'main' && ++buffered === 2) engine.autoLevelCapping = -1;
  });
  engine.on(Hls.Events.FRAG_LOADING, (_, { frag }) => {
    if (frag.type === 'main') requests.push({ level: frag.level, n: frag.sn });
  });
  const wait = ms => new Promise(ok => setTimeout(ok, ms));
  async function observe() {
    const t = performance.now(), position = video.currentTime;
    let since, stalls = 0, stalledMs = 0;
    const waiting = () => {
      if (since == null) { since = performance.now(); stalls++; }
    };
    const playing = () => {
      if (since != null) stalledMs += performance.now() - since;
      since = undefined;
    };
    video.addEventListener('waiting', waiting);
    video.addEventListener('playing', playing);
    await wait(observeMs);
    playing();
    video.removeEventListener('waiting', waiting);
    video.removeEventListener('playing', playing);
    const speed = (video.currentTime - position) * 1000 / (performance.now() - t);
    return { speed: +speed.toFixed(3), stalls, stalledMs: Math.round(stalledMs) };
  }
  async function frame(position, open = false) {
    const start = performance.now();
    const shown = new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(Error('No frame at ' + position)), 30000);
      function observe(_, data) {
        if (!video.seeking && Math.abs(data.mediaTime - position) < 0.4) {
          clearTimeout(timer);
          resolve(Math.round(performance.now() - start));
        } else video.requestVideoFrameCallback(observe);
      }
      video.requestVideoFrameCallback(observe);
    });
    if (open) {
      engine.loadSource(source);
      engine.attachMedia(video);
      video.defaultPlaybackRate = video.playbackRate = 1.5;
      video.play().catch(() => {});
    } else video.currentTime = position;
    return shown;
  }
  try {
    const firstMs = await frame(80.3, true);
    const startStats = await observe();
    const initial = requests.slice();
    const jumpMs = await frame(275.5);
    const jumpStats = await observe();
    const afterJump = requests.slice(initial.length);
    const backMs = await frame(80.6);
    return { firstMs, jumpMs, backMs, startStats, jumpStats, initial, afterJump, requests };
  } finally {
    engine.destroy();
    video.remove();
  }
}

let browser;
try {
  const files = ['tail', 'mkv'];
  generate(dir, files, true);
  browser = await launch(dir);
  let bytes, route, gateway;
  const provider = await listen((req, res) => {
    const m = /^bytes=(\d+)-(\d+)$/.exec(req.headers.range);
    if (req.url !== route || !m || +m[1] > +m[2] || +m[2] >= bytes.length) {
      return res.writeHead(416).end();
    }
    res.writeHead(206, {
      'Content-Range': 'bytes ' + m[1] + '-' + m[2] + '/' + bytes.length, ETag: '"fixture"',
    }).end(bytes.subarray(+m[1], +m[2] + 1));
  });
  const upstream = shaped ? await listen((req, res) => gateway(req, res)) : null;
  const site = await listen((req, res) => {
    if (req.url === '/') return res.writeHead(200, { 'Content-Type': 'text/html' })
      .end('<body><script src="/hls.js"></script></body>');
    if (req.url === '/hls.js') return res.writeHead(200, { 'Content-Type': 'text/javascript' }).end(hls);
    if (!req.url.startsWith('/api/violet-mkv/')) return res.writeHead(404).end();
    if (upstream) return relay(upstream, req.url, res);
    return gateway(req, res);
  });
  for (const file of files) {
    bytes = readFileSync(join(dir, media[file][0]));
    route = '/api/playback-providers/demo/alist/fixture/files/' +
      (file === 'tail' ? 'direct' : 'violet_mkv') + '/0?sig=test&uid=demo&exp=2100000000';
    const encodes = [];
    gateway = createHandler(provider, e => {
      if (e.rendition) encodes.push([e.rendition, e.n]);
    }, { windows: true, preload: true });
    await browser.navigate(site + '/');
    const result = await browser.evaluate(play, {
      source: '/api/violet-mkv/v1/adaptive.m3u8' + route, observeMs: shaped ? 8000 : 3000,
    });
    console.log(file, JSON.stringify({ ...result, encodes }));
    for (const group of [result.initial, result.afterJump]) {
      assert.equal(group[0]?.level, 0);
      const switchAt = group.findIndex(f => f.level === 1);
      assert(switchAt >= 2, 'Expected an upswitch after buffering. Check local encoder speed.');
      assert.equal(group[switchAt].n, group[switchAt - 1].n + 1,
        'Both startup and post-seek upswitches must continue with the next segment.');
    }
    assert.equal(result.requests.filter(f => f.n === 19).length, 1,
      'A short rewind should reuse the buffered segment.');
  }
} finally {
  await browser?.close();
  for (const server of servers) { server.close(); server.closeAllConnections(); }
  rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
}
