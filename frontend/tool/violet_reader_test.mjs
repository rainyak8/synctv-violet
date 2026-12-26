import {strict as assert} from 'node:assert';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {runInNewContext} from 'node:vm';

const script = readFileSync(new URL('../web/violet_reader.js', import.meta.url), 'utf8');
const origin = 'https://watch.example';
const signed = origin + '/api/playback-providers/room/alist/version/files/direct/0?sig=a%2Fb&uid=viewer&exp=4102444800';
const direct = 'https://fixture.baidupcs.com/file/example?sign=not-a-real-grant';
const block = 32768;
const movie = Buffer.alloc(block * 115 + 321);
for (let i = 0; i < movie.length; i++) movie[i] = i % 251;
const video = {duration: 300, currentTime: 10, buffered: {length: 0}, readyState: 3};

function setup(t, alter = () => {}, flags = {}) {
  const requests = [];
  const window = {};
  let listen;
  const controller = {postMessage(data, [port]) {
    assert.equal(data.type, 'violet-reader-check');
    port.postMessage(flags.old ? 'old' : 'violet-reader-v1');
    port.close();
  }};
  const serviceWorker = {controller, addEventListener(_, handler) { listen = handler; }};
  const fetch = async (url, init) => {
    requests.push({url, init});
    const [, a, b] = /^bytes=(\d+)-(\d*)$/.exec(init.headers.Range);
    const start = +a, stop = b ? Math.min(movie.length, +b + 1) : movie.length;
    const row = {body: movie.subarray(start, stop), status: 206, headers: {
      'Content-Length': String(stop - start),
      'Content-Range': 'bytes ' + start + '-' + (stop - 1) + '/' + movie.length,
      'ETag': '"version-one"',
    }};
    await alter(row, requests.length, init.signal);
    return new Response(row.body, {status: row.status, headers: row.headers});
  };
  runInNewContext(script, {
    window, navigator: {serviceWorker, connection: {saveData: flags.saveData}},
    location: {origin}, fetch, crypto, performance: flags.clock || performance, URL, MessageChannel,
    AbortController, AbortSignal, clearTimeout, setTimeout,
  });
  async function open(url = direct, format = 'mp4', signal) {
    const session = await window.VioletReader.open(url, format, flags.video || video, signal);
    if (session) t.after(() => session.dispose());
    return session;
  }
  async function read(session, range, method = 'GET', source = controller) {
    const {port1, port2} = new MessageChannel();
    const id = new URL(session.url).pathname.split('/').at(-1);
    const chunks = [];
    let status, headers;
    return new Promise((resolve, reject) => {
      const deadline = setTimeout(() => {
        port1.close();
        reject(Error('read timed out'));
      }, 2000);
      port1.onmessage = ({data}) => {
        if (data.type === 'meta') {
          ({status, headers} = data);
        } else if (data.type === 'chunk') {
          chunks.push(Buffer.from(data.bytes));
          port1.postMessage({type: 'pull'});
        } else {
          clearTimeout(deadline);
          port1.close();
          resolve({status: data.status ?? status, headers, end: data.type, body: Buffer.concat(chunks)});
        }
      };
      listen({source, ports: [port2], data: {id, range, method, type: 'violet-reader-fetch'}});
      if (flags.advance) {
        const receive = port2.onmessage;
        port2.onmessage = event => { receive(event); flags.advance(); };
      }
      port1.postMessage({type: 'pull'});
    });
  }
  return {open, read, requests, api: window.VioletReader};
}

test('only eligible file sessions use the range worker', async t => {
  const {open, requests} = setup(t);
  for (const url of [
    'https://notbaidupcs.com/file/f', signed + '&debug=1', direct + '&BDUSS=secret',
    direct + '#t=3', direct.replace('https:', 'http:'), signed.replace('direct', 'violet_mkv'),
    signed.replace('4102444800', '1'), signed.replace('room', '../untrusted'),
  ]) assert.equal(await open(url), null);
  for (const format of ['hls', 'dash', 'flv', 'ts', 'unknown']) {
    assert.equal(await open(direct, format), null);
  }
  assert.equal(requests.length, 0);
  for (const flags of [{old: true}, {saveData: true}]) {
    const env = setup(t, undefined, flags);
    assert.equal(await env.open(), null);
    assert.equal(env.requests.length, 0);
  }
});

test('exact unaligned bytes, suffixes, EOF, validators and in-memory reuse', async t => {
  const {open, read, requests, api} = setup(t);
  const session = await open();
  assert.match(session.url, /^https:\/\/watch\.example\/__violet_stream__\/[a-f0-9]{32}$/);
  const start = 20 * block + 17, end = start + 1120088;
  const first = await read(session, 'bytes=' + start + '-' + (end - 1));
  assert.equal(first.status, 206);
  assert.equal(first.headers['Content-Range'], 'bytes ' + start + '-' + (end - 1) + '/' + movie.length);
  assert.deepEqual(first.body, movie.subarray(start, end));
  const count = requests.length;
  assert.deepEqual((await read(session, 'bytes=' + start + '-' + (end - 1))).body, first.body);
  assert.equal(requests.length, count);
  assert(session.stats().reused >= first.body.length);
  assert.deepEqual((await read(session, 'bytes=-199')).body, movie.subarray(-199));
  assert.deepEqual((await read(session, 'bytes=' + (movie.length - 67) + '-')).body, movie.subarray(-67));
  const head = await read(session, null, 'HEAD');
  assert.equal(head.status, 200);
  assert.equal(+head.headers['Content-Length'], movie.length);
  assert.equal(head.body.length, 0);
  for (const header of ['bytes=3-1', 'bytes=1-2,4-9', 'bytes=-0', 'bytes=999999999-']) {
    assert.equal((await read(session, header)).status, 416);
  }
  assert.equal((await read(session, 'bytes=0-1', 'GET', {})).status, 410);
  assert(session.stats().peak <= 2);
  assert(!JSON.stringify(api.status()).includes('grant'));
  for (const {url, init} of requests) {
    assert.equal(url, direct);
    assert.equal(init.credentials, 'omit');
    assert.equal(init.referrerPolicy, 'no-referrer');
    assert.equal(init.redirect, 'error');
    assert.deepEqual(Object.keys(init.headers), ['Range']);
  }
  session.dispose();
  assert.equal(session.stats().cachedBlocks, 0);
  assert.equal((await read(session, 'bytes=0-1')).status, 410);
});

test('proxy rewind rechecks room permission before serving memory', async t => {
  let denied = false;
  const {open, read, requests} = setup(t, row => { if (denied) row.status = 403; });
  const session = await open(signed);
  assert.equal(requests[0].init.headers.Range, 'bytes=0-');
  assert.deepEqual((await read(session, 'bytes=1-50')).body, movie.subarray(1, 51));
  denied = true;
  const second = await read(session, 'bytes=1-50');
  assert.equal(second.end, 'error');
  assert.equal(second.body.length, 0);
  assert.equal(requests.at(-1).init.headers.Range, 'bytes=1-1');
});

for (const [kind, alter] of [
  ['CORS', () => { throw TypeError(); }],
  ['hidden Content-Range', row => { delete row.headers['Content-Range']; }],
  ['wrong offset', row => { row.headers['Content-Range'] = 'bytes 1-524287/2000000'; }],
  ['encoded', row => { row.headers['Content-Encoding'] = 'gzip'; }],
  ['ignored range', row => { row.status = 200; }],
  ['rate limit', row => { row.status = 429; }],
  ['incomplete probe', row => { row.body = row.body.subarray(0, 19); }],
]) {
  test('native fallback and bounded cooldown on ' + kind, async t => {
    const {open, requests} = setup(t, alter);
    assert.equal(await open(), null);
    assert.equal(await open(), null);
    assert.equal(requests.length, 1);
  });
}

test('a different ETag aborts the session without emitting mixed bytes', async t => {
  const {open, read} = setup(t, (row, n) => {
    if (n > 1) row.headers.ETag = '"different"';
  });
  const session = await open();
  const result = await read(session, 'bytes=1048576-1048776');
  assert.equal(result.end, 'error');
  assert.equal(result.body.length, 0);
  assert.equal(session.stats().cachedBlocks, 0);
});

test('disposing during negotiation aborts the pending request', async t => {
  const cancel = new AbortController();
  const {open} = setup(t, (_, __, signal) => new Promise((_, reject) => {
    signal.addEventListener('abort', () => reject(Error('cancelled')));
    cancel.abort();
  }));
  assert.equal(await open(direct, 'webm', cancel.signal), null);
});

test('signed MP4 cold seek streams at the aligned byte and reuses the upstream response', async t => {
  const {open, read, requests} = setup(t);
  const session = await open(signed);
  const start = block * 36 + 71;
  const result = await read(session, 'bytes=' + start + '-');
  assert.deepEqual(result.body, movie.subarray(start));
  assert.deepEqual(requests.map(r => r.init.headers.Range), ['bytes=0-', 'bytes=' + block * 36 + '-']);
  assert.equal(session.stats().peak, 1);
  const again = await read(session, 'bytes=' + start + '-');
  assert.deepEqual(again.body, result.body);
  assert.equal(requests.at(-1).init.headers.Range, 'bytes=' + start + '-' + start);
});

test('explicit small requests stay bounded on the signed proxy', async t => {
  const {open, read, requests} = setup(t);
  const session = await open(signed);
  const start = block * 40 + 8;
  const result = await read(session, 'bytes=' + start + '-' + (start + 65535));
  assert.deepEqual(result.body, movie.subarray(start, start + 65536));
  assert.equal(requests.at(-1).init.headers.Range, 'bytes=' + block * 40 + '-' + (block * 43 - 1));
});


test('only a sustained playback deficit probes a second lane and a late helper is cancelled', async t => {
  for (const mode of ['slow', 'buffered', 'fast', 'paused', 'seeking', 'busy', 'denied', 'changed', 'retryAfter']) {
    let now = 100;
    const media = {...video, duration: 6, playbackRate: 1.5, paused: mode === 'paused',
      seeking: mode === 'seeking', currentTime: 1,
      buffered: {length: 1, start: () => 0, end: () => mode === 'buffered' ? 5 : 1.5}};
    let release;
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) return;
      if (n > 2) {
        if (mode === 'busy') { row.status = 503; return; }
        if (mode === 'denied') { row.status = 403; return; }
        if (mode === 'changed') { row.headers.ETag = '"replaced"'; return; }
        if (mode === 'retryAfter') {
          row.headers['Retry-After'] = '30';
          row.status = 503;
          return;
        }
        // Model an eager proxy which has not finished assembling the helper.
        return new Promise((_, reject) => signal.addEventListener('abort', () => reject(Error('cancelled'))));
      }
      const bytes = row.body;
      let offset = 0;
      row.body = new ReadableStream({
        start(controller) {
          release = () => {
            if (offset >= bytes.length) return;
            now += mode === 'fast' ? 5 : 85;
            controller.enqueue(bytes.subarray(offset, offset + block));
            offset += block;
            if (offset >= bytes.length) controller.close();
          };

        },
      });
    }, {clock: {now: () => now}, video: media, advance: () => release?.()});
    const session = await open(signed);
    const start = block * 32;
    const result = await read(session, 'bytes=' + start + '-');
    if (['denied', 'changed', 'retryAfter'].includes(mode)) {
      assert.equal(result.end, 'error', mode);
      assert.equal(session.stats().cachedBlocks, 0);
      assert.equal(requests.length, 3);
      continue;
    }
    assert.deepEqual(result.body, movie.subarray(start));
    assert.equal(session.stats().peak, ['slow', 'busy'].includes(mode) ? 2 : 1, mode);
    assert.equal(requests[1].init.headers.Range, 'bytes=' + start + '-');
    if (mode === 'slow' || mode === 'busy') {
      assert.equal(requests.length, 3);
      assert.equal(session.stats().parallel, 'shared');
      assert(requests[2].init.signal.aborted);
      assert.match(requests[2].init.headers.Range, /^bytes=\d+-\d+$/);
    } else {
      assert.equal(requests.length, 2);
    }
  }
});
