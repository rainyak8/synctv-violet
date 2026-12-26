import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import { generate, media } from './fixtures.mjs';
import { launch } from './chrome.mjs';
import { playCase } from './player.mjs';
import { serve } from './server.mjs';

const args = Object.fromEntries(process.argv.slice(2).map(x => x.replace(/^--/, '').split('=')));
const options = {
  modes: (args.mode || 'native,reader').split(','),
  files: (args.files || 'front,tail,webm,mkv').split(','),
  cors: (args.cors || 'on').split(','),
  rate: +(args.rate ?? 512), shared: +(args.shared ?? 0), latency: +(args.latency ?? 135),
  start: +(args.start ?? 80.3), jump: +(args.jump ?? 275.5), back: +(args.back ?? 80.6),
  seconds: +(args.seconds ?? 0.8), timeout: +(args.timeout ?? 18000), repeat: +(args.repeat ?? 1),
  speed: +(args.speed ?? 1), sustain: +(args.sustain ?? 0),
  hd: args.hd === 'on',
  requireReader: args.strict === 'on', jitter: +(args.jitter ?? 0), sameOrigin: args.origin === 'same',
};
if (options.modes.some(m => !['native', 'reader'].includes(m)) ||
    options.files.some(k => !Object.hasOwn(media, k)) ||
    options.cors.some(c => !['on', 'off'].includes(c))) throw Error('Invalid mode, files or CORS');
for (const [name, value] of Object.entries(options)) {
  if (typeof value === 'number' && (!Number.isFinite(value) || value < 0)) throw Error('Invalid ' + name);
}
if (!Number.isInteger(options.repeat) || options.repeat < 1) throw Error('Invalid repeat count');
if (!options.speed || options.sustain * 1000 >= options.timeout) throw Error('Check speed and sustain vs timeout');

async function page(browser, server, id) {
  await browser.navigate(server.origin + '/?case=' + id);
  if (!await browser.evaluate(() => window.SyncTvP2pBridge.ready())) throw Error('Worker not ready');
}

async function checkCors(browser, server, cors) {
  const bytes = Buffer.from(Array.from({ length: 256 }, (_, i) => i));
  const path = '/range-check-' + cors;
  const log = server.begin({ bytes, mime: 'video/mp4', file: 'probe', cors, path });
  const probe = await browser.evaluate(async url => {
    try {
      const r = await fetch(url, { mode: 'cors', credentials: 'omit', headers: { Range: 'bytes=17-45' } });
      return [r.status, r.headers.get('Content-Range'), r.headers.get('Content-Length'),
        r.headers.get('ETag'), Array.from(new Uint8Array(await r.arrayBuffer()))];
    } catch {
      return null;
    }
  }, server.upstream + path);
  const expected = [206, 'bytes 17-45/256', '29', '"fixture-probe-256"', Array.from(bytes.subarray(17, 46))];
  if (!log.some(r => r.range === 'bytes=17-45') ||
      JSON.stringify(probe) !== JSON.stringify(cors === 'on' ? expected : null)) {
    throw Error('Range CORS check failed ' + cors);
  }
}

// Exclude startup and explicit seek delays from steady playback stalls.
function stallsDuringPlayback(result) {
  const stalls = [];
  for (const stage of result.stages) {
    let started;
    for (const event of result.events) {
      if (event.ms <= stage.playMs || event.ms > stage.untilMs) continue;
      if (event.kind === 'waiting') started ??= event.ms;
      if (event.kind === 'playing' && started !== undefined) {
        stalls.push({ stage: stage.kind, at: started, ms: event.ms - started });
        started = undefined;
      }
    }
    if (started !== undefined) stalls.push({ stage: stage.kind, at: started, ms: stage.untilMs - started });
  }
  return stalls;
}

async function trial(browser, server, id, bytes, file, mode, cors) {
  // Recreate the page to isolate the cooldown after a rejected CORS request.
  await page(browser, server, id);
  const [filename, mime, format] = media[file];
  const path = options.sameOrigin
    ? '/api/playback-providers/test/alist/ver/files/direct/0?sig=test' + id + '&uid=viewer&exp=2100000000'
    : '/sample/' + id + '/' + filename;
  const network = server.begin({ bytes, mime, file, cors, path });
  const url = (options.sameOrigin ? server.origin : server.upstream) + path;
  const result = await browser.evaluate(playCase, { ...options, mode, url, format });
  await wait(100);
  const count = network.filter(r => r.method === 'GET').length;
  const kib = Math.round(network.reduce((n, r) => n + r.bytes, 0) / 1024);
  const frames = result.stages.map(s => s.frameMs);
  const stalls = stallsDuringPlayback(result);
  const stallMs = stalls.reduce((n, s) => n + s.ms, 0);
  const permitted = options.sameOrigin || cors === 'on';
  const failed = !!result.error || frames.length !== (options.sustain ? 1 : 3) || !result.audioBytes || !count ||
    network.some(r => r.method === 'GET' && r.status !== 206) ||
    (mode === 'reader' && permitted && options.requireReader && !result.reader) ||
    (mode === 'reader' && !permitted && result.reader);
  console.log(file, cors, mode, result.reader ? 'via-reader' : 'native', 'frames-ms', frames.join('/'),
    'GET', count, 'KiB', kib, 'stalls-ms', stallMs, 'audio', result.audioBytes,
    'speed', result.stages.map(s => s.actualSpeed).join('/'),
    failed ? result.error || 'FAILED' : 'ok');
  if (failed) process.exitCode = 1;
  return { file, mode, cors, requests: count, kib, stalls, stallMs, failed, ...result, network };
}

const dir = mkdtempSync(join(tmpdir(), 'violet-reader-'));
const output = args.output ? resolve(args.output) : dir + '.json';
const report = { options, results: [] };
let browser, server;
try {
  generate(dir, options.files, options.hd);
  server = await serve(options);
  browser = await launch(dir);
  report.chrome = browser.version;
  await page(browser, server, 0);
  for (const cors of new Set(options.cors)) await checkCors(browser, server, cors);
  console.log(report.chrome, 'KiB/s per request', options.rate, 'shared', options.shared, 'latency', options.latency);
  for (let run = 1; run <= options.repeat; run++) {
    for (const file of options.files) {
      const bytes = readFileSync(join(dir, media[file][0]));
      for (const cors of options.cors) {
        for (const mode of options.modes) {
          const data = await trial(browser, server, report.results.length + 1, bytes, file, mode, cors);
          report.results.push({ run, ...data });
        }
      }
    }
  }
  writeFileSync(output, JSON.stringify(report, null, 2) + '\n', { flag: 'wx' });
  console.log('Report', output);
} finally {
  server?.close();
  await browser?.close();
  // This path is created by mkdtempSync above and cannot be selected by a caller.
  rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 150 });
}
