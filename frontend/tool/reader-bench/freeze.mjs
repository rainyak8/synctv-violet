import { strict as assert } from 'node:assert';
import { lstatSync, mkdtempSync, readFileSync, realpathSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import { launch } from './chrome.mjs';
import { generate } from './fixtures.mjs';
import { serve } from './server.mjs';

const file = 'front.mp4';
const path = '/api/playback-providers/local/alist/v1/files/direct/0?sig=test&uid=1&exp=4102444800';
const parent = realpathSync(tmpdir());
const dir = mkdtempSync(join(parent, 'reader-freeze-'));
let browser, server;

async function open() {
  await browser.navigate(server.origin + '/');
  await browser.evaluate(async () => {
    if (!await window.SyncTvP2pBridge.ready()) throw Error('Worker not ready');
    let startupError;
    window.addEventListener('synctv-startup-error', e => { startupError = e.detail; });
    const script = document.createElement('script');
    script.onerror = () => { startupError = Error('Build the Flutter freeze test first'); };
    script.src = '/flutter_bootstrap.js';
    document.body.append(script);
    for (let i = 0; i < 200 && !window.readerTest; i++) {
      if (startupError) throw startupError;
      await new Promise(r => setTimeout(r, 50));
    }
    if (!window.readerTest) throw Error('Flutter freeze test startup timed out');
    await readerTest('open');
    window.player = document.getElementById('synctv-video-element-771');
    player.style.cssText = 'position:absolute;left:0;top:0;width:480px;height:270px';
    window.transitions = [];
    for (const type of ['freeze', 'resume']) {
      document.addEventListener(type, e => { if (e.isTrusted) transitions.push(type); });
    }
    await readerTest('play');
  });
  for (let i = 0; i < 70; i++) {
    if (await browser.evaluate(() =>
      player.currentTime > 80.8 && !player.seeking && VioletReader.status().mode === 'ranges')) return;
    await wait(100);
  }
  throw Error('Reader did not start');
}

async function trial(mode) {
  await open();
  const show = await browser.background(mode === 'tab' ? 0 : 1200);
  const states = await browser.evaluate(() => {
    if (!document.hidden) throw Error('Expected a background document');
    return transitions;
  });
  assert.deepEqual(states, mode === 'tab' ? [] : ['freeze', 'resume']);
  await browser.evaluate(() => readerTest('play'));
  if (mode === 'pending') await browser.evaluate(() => { player.currentTime = 81.4; });
  await wait(400);
  await show();
  await wait(150);
  const start = await browser.evaluate(async mode => {
    if (document.hidden || player.paused) throw Error('Expected a visible playing element');
    window.seeks = 0;
    player.addEventListener('seeking', () => seeks++);
    if (mode === 'pause') await readerTest('pause');
    return { time: player.currentTime, events: playerEvents.length };
  }, mode);
  await wait(2800);
  if (mode === 'pending') {
    // A hidden seek may have to wait for the previous request to go idle.
    for (let i = 0; i < 50 && await browser.evaluate(() => player.seeking); i++) await wait(200);
    await wait(700);
  }
  const result = await browser.evaluate(n => ({
    visible: !document.hidden, time: player.currentTime, paused: player.paused, seeks,
    events: playerEvents.slice(n), error: !!player.error || playerEvents.includes('error'),
  }), start.events);
  assert(result.visible && !result.error);
  assert.equal(result.paused, mode === 'pause');
  if (mode === 'pause') assert(Math.abs(result.time - start.time) < 0.1);
  else {
    assert(result.time > start.time + 0.3, 'Playback did not resume after ' + mode);
    assert(!result.events.includes('pause'));
  }
  assert(result.seeks <= (mode === 'freeze' || mode === 'pending' ? 1 : 0));
  await browser.evaluate(() => readerTest('dispose'));
  console.log(mode, 'advanced', (result.time - start.time).toFixed(3), 'seeks', result.seeks);
}

try {
  generate(dir, ['front']);
  server = await serve({ sameOrigin: true, freezeTest: true, latency: 30, rate: 1100 });
  server.begin({ path, file, bytes: readFileSync(join(dir, file)), mime: 'video/mp4' });
  browser = await launch(dir);
  console.log(browser.version);
  for (const mode of ['tab', 'pause', 'freeze', 'pending']) await trial(mode);
} finally {
  try { await browser?.close(); }
  finally {
    server?.close();
    assert.equal(dirname(dir), parent);
    assert.match(basename(dir), /^reader-freeze-[a-zA-Z0-9]{6}$/);
    assert(!lstatSync(dir).isSymbolicLink());
    assert.equal(realpathSync(dir), dir);
    rmSync(dir, { recursive: true, force: true, maxRetries: 8, retryDelay: 150 });
  }
}
