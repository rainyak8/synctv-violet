import {strict as assert} from 'node:assert';
import {getEventListeners} from 'node:events';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {runInNewContext} from 'node:vm';
import {gzipSync} from 'node:zlib';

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
  const content = flags.bytes || movie;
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
    const start = +a, stop = b ? Math.min(content.length, +b + 1) : content.length;
    const row = {body: content.subarray(start, stop), status: 206, headers: {
      'Content-Length': String(stop - start),
      'Content-Range': 'bytes ' + start + '-' + (stop - 1) + '/' + content.length,
      'ETag': '"version-one"',
    }};
    await alter(row, requests.length, init.signal);
    return new Response(row.body, {status: row.status, headers: row.headers});
  };
  runInNewContext(script, {
    window, navigator: {serviceWorker, connection: {saveData: flags.saveData}},
    location: {origin}, fetch, crypto, TextEncoder, performance: flags.clock || performance, URL, MessageChannel,
    AbortController, AbortSignal, clearTimeout: flags.clearTimer || clearTimeout, Date: flags.date || Date,
    DecompressionStream: flags.index ? DecompressionStream : undefined,
    setTimeout: flags.setTimer || ((fn, ms) => setTimeout(fn,
      flags.fastTimeout && [1600, 3200, 4000, 8000].includes(ms) ? 25 : ms)),
  });
  async function open(url = direct, format = 'mp4', signal, options) {
    const session = await window.VioletReader.open(url, format, flags.video || video, signal, options);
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
      const cancel = () => {
        port1.postMessage({type: 'cancel'});
        clearTimeout(deadline);
        port1.close();
        resolve({status, headers, end: 'cancel', body: Buffer.concat(chunks)});
      };
      flags.onStream?.(range, cancel);
      port1.onmessage = ({data}) => {
        if (data.type === 'meta') {
          ({status, headers} = data);
        } else if (data.type === 'chunk') {
          chunks.push(Buffer.from(data.bytes));
          if (flags.cancel?.(range, chunks.length)) return cancel();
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
      if (!flags.holdPull?.(range)) port1.postMessage({type: 'pull'});
    });
  }
  return {open, read, requests, api: window.VioletReader};
}

function indexResponse(row, stop = 36 * block) {
  row.status = 200;
  const filtered = Buffer.alloc(stop);
  for (let i = 0; i < stop; ++i) {
    const base = i - i % block;
    const col = (i % 4) * (block / 4);
    filtered[base + col + (i % block >> 2)] = movie[i] - (i < base + 4 ? 0 : movie[i - 4]);
  }
  row.body = gzipSync(filtered, {level: 2});
  row.headers = {
    'Content-Type': 'application/gzip',
    'X-Violet-Index-Filter': 'delta4',
    'X-Violet-Index-Range': 'bytes 0-' + (stop - 1) + '/' + movie.length,
    'X-Violet-Index-Validator': '"version-one"',
  };
}

test('signed MP4 prefix is decoded at the original offsets and never downloaded twice', async t => {
  const stop = 36 * block;
  const {open, read, requests} = setup(t, (row, n) => {
    if (n === 1) indexResponse(row, stop);
  }, {index: true});
  const session = await open(signed);
  assert(session);
  assert.equal(requests[0].init.headers['X-Violet-Index'], 'gzip-delta4');
  assert.equal(requests[0].init.headers.Range, 'bytes=0-');
  assert.equal(session.stats().indexBytes, stop);
  const first = await read(session, 'bytes=0-');
  assert.equal(first.status, 206);
  assert.equal(+first.headers['Content-Length'], movie.length);
  assert.deepEqual(first.body, movie);
  assert(requests.length > 1);
  for (const {init} of requests.slice(1)) {
    assert.equal(init.headers['X-Violet-Index'], undefined);
    assert.ok(Number(/^bytes=(\d+)-/.exec(init.headers.Range)[1]) >= stop);
  }
  const authIndex = requests.length;
  assert.deepEqual((await read(session, 'bytes=1200-1230')).body, movie.subarray(1200, 1231));
  assert.equal(requests[authIndex].init.headers.Range, 'bytes=1200-1200');
});

test('only a capable same-origin MP4 probe opts in and old servers keep their 206', async t => {
  for (const [url, format, index, expected] of [
    [signed, 'mp4', true, 'gzip-delta4'], [signed, 'mp4', false, undefined],
    [direct, 'mp4', true, undefined], [signed, 'webm', true, undefined],
  ]) {
    const {open, requests} = setup(t, undefined, {index});
    const session = await open(url, format);
    assert(session);
    assert.equal(requests[0].init.headers['X-Violet-Index'], expected);
    assert.equal(requests[0].init.headers['X-Violet-Index-Blocks'], expected ? 'refs-v1' : undefined);
    assert.equal(session.stats().indexBytes, undefined);
  }
});

test('reject malformed or unexpected compressed initialization segments', async t => {
  for (const alter of [
    row => delete row.headers['X-Violet-Index-Validator'],
    row => delete row.headers['X-Violet-Index-Filter'],
    row => row.headers['X-Violet-Index-Filter'] = 'unknown',
    row => row.headers['X-Violet-Index-Range'] = 'bytes 12-65535/5000000',
    row => row.headers['X-Violet-Index-Range'] = 'bytes 0-1048577/5000000',
    row => row.headers['X-Violet-Index-Range'] = 'bytes 0-5242879/6000000',
    row => row.headers['X-Violet-Index-Range'] = 'bytes 0-1048575/1048576',
    row => row.headers['Content-Encoding'] = 'gzip',
    row => row.headers['Content-Range'] = row.headers['X-Violet-Index-Range'],
    row => row.body = Buffer.from('broken'),
  ]) {
    const {open, requests} = setup(t, row => {
      indexResponse(row);
      alter(row);
    }, {index: true});
    assert.equal(await open(signed), null);
    assert.equal(requests.length, 1);
  }
  const {open} = setup(t, row => indexResponse(row), {index: true});
  assert.equal(await open(direct), null);
});

test('validator changes after a compressed index cannot splice two versions', async t => {
  const {open, read} = setup(t, (row, n) => {
    if (n === 1) indexResponse(row);
    else row.headers.ETag = '"version-two"';
  }, {index: true});
  const session = await open(signed);
  assert(session);
  const request = await read(session, 'bytes=' + 60 * block + '-');
  assert.equal(request.end, 'error');
  assert.equal(request.body.length, 0);
});

const bareTag = '0123456789abcdef0123456789abcdef';
const modified = 'Sun, 27 Dec 2026 01:02:03 GMT';
const replaced = 'Sun, 27 Dec 2026 01:02:04 GMT';

function versionHeaders(row, index, tag, date) {
  if (index) {
    indexResponse(row);
    row.headers['X-Violet-Index-Validator'] = tag ?? date;
    row.headers['X-Violet-Index-Stamp'] = tag ? 'etag-v1' : 'last-modified-v1';
    if (date != null) row.headers['X-Violet-Index-Last-Modified'] = date;
  } else {
    if (tag == null) delete row.headers.ETag;
    else row.headers.ETag = tag;
    if (date != null) row.headers['Last-Modified'] = date;
  }
}

test('signed indexes and ranges agree on both source headers without extra requests', async t => {
  for (const [tag, date] of [[bareTag, modified], ['"quoted"', modified], [bareTag, null], [null, modified]]) {
    const {open, read, requests} = setup(t, (row, n) => versionHeaders(row, n === 1, tag, date),
      {index: true, clock: timings()});
    const session = await open(signed);
    assert(session);
    const first = await read(session, 'bytes=0-');
    assert.deepEqual(first.body, movie);
    const count = requests.length;
    assert.equal(requests[1].init.headers.Range.split('-')[0], 'bytes=' + 36 * block);
    const cached = await read(session, 'bytes=17-53');
    assert.deepEqual(cached.body, movie.subarray(17, 54));
    assert.equal(requests.length, count + 1);
    assert.equal(requests.at(-1).init.headers.Range, 'bytes=17-17');
  }
});

test('unknown or contradictory compressed index stamps fail before mounting', async t => {
  for (const [stamp, date] of [
    ['etag-v2', modified], ['etag-v1, etag-v1', modified], ['', modified], [null, modified],
    ['etag-v1', ''], ['last-modified-v1', null], ['last-modified-v1', replaced],
  ]) {
    const failures = [];
    const {open, requests} = setup(t, row => {
      indexResponse(row);
      row.headers['X-Violet-Index-Validator'] = modified;
      if (stamp != null) row.headers['X-Violet-Index-Stamp'] = stamp;
      if (date != null) row.headers['X-Violet-Index-Last-Modified'] = date;
    }, {index: true});
    assert.equal(await open(signed, 'mp4', undefined, {onFailure: v => failures.push(v)}), null);
    assert.deepEqual(failures, ['invalid-range']);
    assert.equal(requests.length, 1);
  }
});

test('a changed or missing source header stops both signed 206 and compressed index reads', async t => {
  for (const index of [true, false]) {
    for (const [tag, date, nextTag, nextDate] of [
      [bareTag, modified, bareTag, replaced], [bareTag, modified, bareTag, null],
      [bareTag, null, bareTag, modified], ['"quoted"', modified, '"quoted"', replaced],
      [null, modified, modified, modified], [modified, modified, null, modified],
    ]) {
      const failures = [];
      const {open, read, requests} = setup(t, (row, n) => {
        if (n === 1) return versionHeaders(row, index, tag, date);
        versionHeaders(row, false, nextTag, nextDate);
        row.body = Buffer.alloc(row.body.length, 255);
      }, {index, clock: timings()});
      const session = await open(signed, 'mp4', undefined, {onFailure: v => failures.push(v)});
      assert(session);
      const result = await read(session, 'bytes=' + 42 * block + '-');
      assert.equal(result.end, 'error');
      assert.equal(result.body.length, 0);
      assert.deepEqual(failures, ['invalid-range']);
      assert.equal(session.stats().cachedBlocks, 0);
      assert.equal(await open(signed), null);
      assert.equal(requests.length, 2);
    }
  }
});

test('legacy indexes pin both headers on the first 206, including retries and cached rewinds', async t => {
  for (const mode of ['window', 'resume', 'cached']) {
    const failures = [];
    let stream;
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) {
        indexResponse(row);
        row.headers['X-Violet-Index-Validator'] = bareTag;
        return;
      }
      versionHeaders(row, false, bareTag, n === 2 ? modified : replaced);
      if (n > 2) row.body = Buffer.alloc(row.body.length, 255);
      else if (mode === 'window') {
        stream = steppedInput(row.body, signal, () => {});
        row.body = stream.body;
      } else if (mode === 'resume') row.body = row.body.subarray(0, 3 * block + 137);
    }, {index: true, clock: timings(), advance: () => stream?.advance()});
    const session = await open(signed, 'mp4', undefined, {onFailure: v => failures.push(v)});
    const start = 42 * block;
    const range = 'bytes=' + start + '-' + (mode === 'cached' ? start + block - 1 : '');
    if (mode === 'cached') assert.deepEqual((await read(session, range)).body, movie.subarray(start, start + block));
    const result = await read(session, range);
    assert.equal(result.end, 'error', mode);
    assert.deepEqual(result.body, movie.subarray(start, start + result.body.length));
    assert.equal(requests.length, 3);
    assert.equal(requests[1].init.headers['X-Violet-Window'], mode === 'cached' ? undefined : 'stream');
    if (mode === 'cached') {
      assert.equal(requests[1].init.headers.Range, range);
      assert.equal(requests[2].init.headers.Range, 'bytes=' + start + '-' + start);
      assert.equal(result.body.length, 0);
    } else if (mode === 'resume') {
      assert.equal(requests[2].init.headers.Range, 'bytes=' + 45 * block + '-' + (72 * block - 1));
      assert.equal(requests[2].init.headers['X-Violet-Window'], undefined);
    } else {
      assert(requests[1].init.signal.aborted);
      assert.equal(requests[2].init.headers['X-Violet-Window'], 'stream');
    }
    assert.deepEqual(failures, ['invalid-range']);
    assert.equal(session.stats().cachedBlocks, 0);
  }
});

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

test('a disposed or failed reader releases its listener on a long-lived player signal', async t => {
  const player = new AbortController();
  const {open} = setup(t);
  for (const release of ['dispose', 'failed']) {
    const session = await open(signed, 'mp4', player.signal);
    assert(session);
    assert.equal(getEventListeners(player.signal, 'abort').length, 1);
    session[release]();
    assert.equal(getEventListeners(player.signal, 'abort').length, 0);
    assert.equal(session.stats().cachedBlocks, 0);
  }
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
          signal.addEventListener('abort', () => controller.error(Error('cancelled')), {once: true});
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

test('optional direct probe is block aligned and never changes the signed proxy stream', async t => {
  for (const [url, probeBytes, range] of [
    [direct, block, 'bytes=0-32767'],
    [direct, block + 1, 'bytes=0-65535'],
    [direct, 1, 'bytes=0-32767'],
    [direct, 10e6, 'bytes=0-524287'],
    [direct, NaN, 'bytes=0-524287'],
    [signed, block, 'bytes=0-'],
  ]) {
    const {open, requests} = setup(t);
    const failures = [];
    const session = await open(url, 'mp4', undefined, {probeBytes, onFailure: code => failures.push(code)});
    assert(session);
    assert.equal(requests[0].init.headers.Range, range);
    session.dispose();
    assert.deepEqual(failures, []);
  }
});

test('failure callback reports only fixed codes once, without provider data', async t => {
  for (const [expected, alter] of [
    ['range-hidden', row => { delete row.headers['Content-Range']; }],
    ['invalid-range', row => { row.headers['Content-Range'] = signed; }],
    ['denied', row => { row.status = 403; }],
    ['busy', row => { row.status = 429; }],
    ['busy', row => { row.status = 503; }],
    ['network', () => { throw Error(direct); }],
  ]) {
    const {open, requests} = setup(t, alter);
    const failures = [];
    const options = {onFailure(code) { failures.push(code); throw Error('consumer unavailable'); }};
    assert.equal(await open(direct, 'mp4', undefined, options), null);
    assert.deepEqual(failures, [expected]);
    assert.equal(await open(direct, 'mp4', undefined, options), null);
    assert.deepEqual(failures, [expected, ['denied', 'busy'].includes(expected) ? expected : 'cooldown']);
    assert.equal(requests.length, 1);
  }
  for (const [url, expected] of [[signed.replace('4102444800', '1'), 'expired'], [direct + '#t=0', 'unsupported']]) {
    const {open, requests} = setup(t);
    const failures = [];
    assert.equal(await open(url, 'mp4', undefined, {onFailure: code => failures.push(code)}), null);
    assert.deepEqual(failures, [expected]);
    assert.equal(requests.length, 0);
  }
});

function untilAborted(signal) {
  return new Promise((_, reject) => signal.addEventListener('abort', () => reject(Error(signed)), {once: true}));
}

test('probe and playback timeouts are distinct, a cancelled open is silent', async t => {
  for (const [phase, expected] of [['probe', 'probe-timeout'], ['media', 'range-timeout'], ['cancel', null]]) {
    const controller = new AbortController();
    const failures = [];
    const {open, read} = setup(t, (_, n, signal) => {
      if (phase === 'media' && n === 1) return;
      const pending = untilAborted(signal);
      if (phase === 'cancel') controller.abort();
      return pending;
    }, {fastTimeout: true});
    const session = await open(direct, 'mp4', controller.signal, {onFailure: code => failures.push(code)});
    if (phase === 'media') {
      assert.equal((await read(session, 'bytes=2000000-2000003')).end, 'error');
    } else {
      assert.equal(session, null);
    }
    assert.deepEqual(failures, expected ? [expected] : []);
  }
});

test('disposing a cached rewind releases its pending permission check without reporting an error', async t => {
  const pending = Promise.withResolvers();
  const failures = [];
  const {open, read} = setup(t, (_, n, signal) => {
    if (n === 1) return;
    pending.resolve(signal);
    return untilAborted(signal);
  });
  const session = await open(signed, 'mp4', undefined, {onFailure: code => failures.push(code)});
  assert.equal((await read(session, 'bytes=0-1')).body.length, 2);
  const result = read(session, 'bytes=0-1');
  const signal = await pending.promise;
  session.dispose();
  assert.equal((await result).end, 'error');
  assert.equal(signal.aborted, true);
  assert.deepEqual(failures, []);
});

test('one stalled signed seek resumes at the same offset without reloading the MP4 header', async t => {
  for (const scenario of ['recovered', 'twice', 'denied', 'changed', 'busy', 'truncated']) {
    const failures = [];
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 2 || (scenario === 'twice' && n === 4)) return untilAborted(signal);
      if (n !== 3) return;
      if (scenario === 'denied') row.status = 403;
      if (scenario === 'changed') row.headers.ETag = '"new-version"';
      if (scenario === 'busy') row.status = 429;
      if (scenario === 'truncated') row.body = row.body.subarray(0, 19);
    }, {fastTimeout: true});
    const session = await open(signed, 'mp4', undefined, {onFailure: code => failures.push(code)});
    const first = 40 * block, next = first + 8 * block;
    const result = await read(session, 'bytes=' + (first + 23) + '-');
    assert.deepEqual(requests.map(r => r.init.headers.Range), [
      'bytes=0-', 'bytes=' + first + '-', 'bytes=' + first + '-' + (next - 1),
      ...(['twice', 'recovered'].includes(scenario) ? ['bytes=' + next + '-'] : []),
    ], scenario);
    assert(requests[1].init.signal.aborted);
    if (scenario === 'recovered') {
      assert.equal(result.end, 'end');
      assert.deepEqual(result.body, movie.subarray(first + 23));
      assert.deepEqual(failures, []);
    } else {
      assert.equal(result.end, 'error');
      const expected = {twice: 'range-timeout', denied: 'denied', busy: 'busy'};
      assert.deepEqual(failures, [expected[scenario] || 'invalid-range']);
      if (scenario !== 'twice') assert.equal(result.body.length, 0);
    }
  }
});

// Supply one full block per worker pull so tests exercise backpressure and
// measurement time without depending on OS timer precision.
function steppedInput(bytes, signal, step) {
  let offset = 0, release;
  const body = new ReadableStream({
    start(controller) {
      signal.addEventListener('abort', () => controller.error(Error('cancelled')), {once: true});
      release = () => {
        if (offset >= bytes.length) return;
        step(offset);
        controller.enqueue(bytes.subarray(offset, offset + block));
        offset += block;
        if (offset >= bytes.length) controller.close();
      };
      release();
    },
    cancel() { release = null; },
  });
  let primed = true;
  return {body, advance: () => {
    if (!primed) release?.();
    primed = false;
  }};
}

test('large front indexes use disjoint reads, without weakening version and access checks', async t => {
  for (const url of [signed, direct]) {
    for (const mode of ['slow', 'fast', 'unknown', 'paused', 'late', 'denied', 'changed']) {
      if (url === direct && mode === 'late') continue;
      const bytes = Buffer.from(movie);
      bytes.writeUInt32BE(32, 0);
      bytes.write('ftyp', 4);
      bytes.writeUInt32BE(64 * block - 32, 32);
      bytes.write(mode === 'unknown' ? 'mdat' : 'moov', 36);
      let now = 100, stream;
      const {open, read, requests} = setup(t, (row, n, signal) => {
        if (n === 1) {
          stream = steppedInput(row.body, signal, () => { now += mode === 'fast' ? 2 : 50; });
          row.body = stream.body;
        } else if (n === 2) {
          if (mode === 'late') return untilAborted(signal);
          if (mode === 'denied') row.status = 403;
          if (mode === 'changed') row.headers.ETag = '"different"';
        }
      }, {bytes, clock: {now: () => now}, advance: () => stream?.advance(),
        video: {...video, duration: 0, readyState: 0, paused: mode === 'paused'}});
      const session = await open(url);
      const result = await read(session, 'bytes=0-');
      if (mode === 'denied' || mode === 'changed') {
        assert.equal(result.end, 'error', mode);
        assert.equal(session.stats().cachedBlocks, 0);
        assert(result.body.length < 16 * block + 1);
        continue;
      }
      assert.deepEqual(result.body, bytes);
      assert.equal(session.stats().peak, ['slow', 'late'].includes(mode) ? 2 : 1, mode);
      if (mode === 'late') assert(requests[1].init.signal.aborted);
      if (mode === 'slow') {
        const ranges = requests.map(r => r.init.headers.Range);
        if (url === signed) {
          assert.match(ranges[1], /^bytes=\d+-$/);
          assert.equal(ranges[2], 'bytes=' + 68 * block + '-');
        } else {
          assert.equal(ranges[1], 'bytes=' + 16 * block + '-' + (40 * block - 1));
          assert.equal(ranges[2], 'bytes=' + 40 * block + '-' + (68 * block - 1));
        }
      }
    }
  }
});

test('a fast but insufficient lane leaves enough time to measure a high latency helper', async t => {
  let now = 100, stream, position, split;
  const first = 24;
  const {open, read} = setup(t, (row, n, signal) => {
    if (n === 2) {
      stream = steppedInput(row.body, signal, offset => {
        now += offset === 0 ? 250 : 40;
        position = first + offset / block + 1;
      });
      row.body = stream.body;
    }
    if (n === 3) {
      split = +row.headers['Content-Range'].match(/^bytes (\d+)-/)[1] / block - position;
      return untilAborted(signal);
    }
  }, {clock: {now: () => now}, advance: () => stream?.advance(),
    video: {...video, duration: 4, playbackRate: 1.5}});
  const session = await open(signed);
  const result = await read(session, 'bytes=' + first * block + '-');
  assert.deepEqual(result.body, movie.subarray(first * block));
  assert(split * 40 >= 450 && split <= 24, 'split after ' + split + ' blocks');
  assert.equal(session.stats().parallel, 'shared');
});

// Simulate the navigation information available before and after a worker claims the page.
function timings(protocol = 'h2', resources = []) {
  return {now: () => performance.now(), getEntriesByType: type =>
    type === 'navigation' ? [{nextHopProtocol: protocol}] : resources};
}

test('only confirmed same-origin HTTP/2 uses finite proxy windows', async t => {
  const api = nextHopProtocol => ({name: origin + '/api/public/time', nextHopProtocol});
  const offsite = {name: origin + '.invalid/api/foo', nextHopProtocol: 'h2'};
  for (const [clock, bounded] of [
    [timings(), true], [timings('http/1.1'), false], [timings(''), false],
    [timings('', [api('h2'), api(''), offsite]), true],
    [timings('h2', [api('h2'), api('http/1.1')]), false],
    [timings('', [offsite]), false], [timings('h3'), false],
  ]) {
    const {open, read, requests} = setup(t, (row, n) => {
      if (n === 1) indexResponse(row);
    }, {clock, index: true});
    const session = await open(signed);
    const first = 42 * block;
    const result = await read(session, 'bytes=' + (first + 23) + '-');
    assert.deepEqual(result.body, movie.subarray(first + 23));
    const prefix = 'bytes=' + first + '-';
    assert.equal(requests[1].init.headers.Range, prefix + (bounded ? 72 * block - 1 : ''));
    if (!bounded) continue;
    const spans = requests.slice(1).map(r => r.init.headers.Range);
    assert.deepEqual(spans, [
      prefix + (72 * block - 1),
      'bytes=' + 72 * block + '-' + (104 * block - 1),
      'bytes=' + 104 * block + '-' + (116 * block - 1),
    ]);
    assert(session.stats().peak <= 2);
    // A nonzero seek can cancel the still decoding prefix after the first block.
    const prefixBytes = session.stats().bytes - (movie.length - first);
    assert(prefixBytes >= block && prefixBytes <= 36 * block);
  }
});

test('HTTP/2 with a legacy 206 probe does not start a second open index transfer', async t => {
  const bytes = Buffer.from(movie);
  bytes.writeUInt32BE(32, 0);
  bytes.write('ftyp', 4);
  bytes.writeUInt32BE(64 * block - 32, 32);
  bytes.write('moov', 36);
  let now = 0, stream;
  const {open, read, requests} = setup(t, (row, n, signal) => {
    if (n !== 1) return;
    stream = steppedInput(row.body, signal, () => { now += 50; });
    row.body = stream.body;
  }, {index: true, bytes, clock: {...timings(), now: () => now}, advance: () => stream?.advance(),
    video: {...video, duration: 0, readyState: 0}});
  const session = await open(signed);
  const result = await read(session, 'bytes=0-');
  assert.deepEqual(result.body, bytes);
  assert.deepEqual(requests.map(r => r.init.headers.Range), ['bytes=0-']);
});

test('HTTP/2 waits for the first body before prefetch and does not restart a queued seek', async t => {
  for (const mode of ['timeout', 'cancel', 'expired']) {
    let now = Date.now();
    const signal = new AbortController();
    const pending = Promise.withResolvers(), failures = [];
    const {open, read, requests} = setup(t, (row, n, input) => {
      if (n === 1) return indexResponse(row);
      if (mode === 'expired') { now = 4102444800000; return; }
      pending.resolve();
      return untilAborted(input);
    }, {index: true, clock: timings(), date: {now: () => now}, fastTimeout: true});
    const session = await open(signed, 'mp4', signal.signal, {onFailure: code => failures.push(code)});
    const result = read(session, 'bytes=' + 42 * block + '-');
    if (mode === 'cancel') {
      await pending.promise;
      signal.abort();
    }
    const reply = await result;
    assert.equal(reply.end, 'error', mode);
    assert.equal(reply.body.length, 0, mode);
    assert.equal(requests.length, 2, mode);
    assert.deepEqual(failures, mode === 'cancel' ? [] : [mode === 'timeout' ? 'range-timeout' : 'expired']);
  }
});

test('a cold HTTP/2 seek keeps the original response for one extra interval only', async t => {
  for (const mode of ['slow', 'denied', 'stalled', 'cancel', 'playback', 'expiring']) {
    const state = {...video, seeking: true, paused: true};
    const pending = Promise.withResolvers(), reply = Promise.withResolvers();
    const abort = new AbortController(), failures = [];
    let tick;
    const {open, read, requests} = setup(t, async (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n !== 2) return;
      pending.resolve(signal);
      await Promise.race([reply.promise, untilAborted(signal)]);
      if (mode === 'denied') row.status = 403;
    }, {
      index: true, video: state, clock: timings(),
      date: {now: () => mode === 'expiring' ? 4102444799000 : Date.now()},
      setTimer: (fn, ms) => ms === 8000 ? (tick = fn) : setTimeout(fn, ms),
      clearTimer: handle => {
        if (handle === tick) tick = undefined;
        else if (typeof handle !== 'function') clearTimeout(handle);
      },
    });
    const session = await open(signed, 'mp4', abort.signal, {onFailure: code => failures.push(code)});
    const result = read(session, 'bytes=' + 40 * block + '-');
    const signal = await pending.promise;
    if (mode === 'playback') state.seeking = false;
    tick();
    const extra = !['playback', 'expiring'].includes(mode);
    assert.equal(signal.aborted, !extra, mode);
    assert.equal(requests.length, 2, mode);
    if (mode === 'cancel') abort.abort();
    else if (mode === 'stalled') tick();
    else if (extra) reply.resolve();
    const received = await result;
    if (mode === 'slow') {
      assert.deepEqual(received.body, movie.subarray(40 * block));
    } else {
      assert.equal(received.body.length, 0, mode);
      assert.equal(requests.length, 2, mode);
    }
    assert.deepEqual(failures, ['slow', 'cancel'].includes(mode) ? [] :
      [mode === 'denied' ? 'denied' : 'range-timeout'], mode);
  }
});

test('HTTP/2 stops both windows on authorization, validator or throttling failures', async t => {
  for (const [mode, expected] of [
    ['denied', 'denied'], ['changed', 'invalid-range'], ['throttled', 'busy'],
    ['retryAfter', 'busy'], ['badLength', 'invalid-range'],
  ]) {
    const failures = [];
    let stream, progress = 0;
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n === 2) {
        stream = steppedInput(row.body, signal, offset => { progress = offset + block; });
        row.body = stream.body;
        return;
      }
      if (mode === 'denied') row.status = 403;
      if (mode === 'changed') row.headers.ETag = '"other"';
      if (mode === 'throttled') row.status = 429;
      if (mode === 'retryAfter') { row.status = 503; row.headers['Retry-After'] = '6'; }
      if (mode === 'badLength') row.headers['Content-Length'] = '13';
    }, {index: true, clock: timings(), advance: () => stream?.advance()});
    const session = await open(signed, 'mp4', undefined, {onFailure: code => failures.push(code)});
    const result = await read(session, 'bytes=' + 42 * block + '-');
    assert.equal(result.end, 'error', mode);
    assert.equal(requests.length, 3);
    assert(progress >= 6 * block && progress < 30 * block);
    assert(requests[1].init.signal.aborted);
    assert.deepEqual(failures, [expected]);
    assert.equal(session.stats().cachedBlocks, 0);
    assert.equal(session.stats().peak, 2);
    assert(result.body.length < 30 * block);
  }
});

test('a proven HTTP/2 seek can retry one silent window with a fresh, exact grant',async t=>{
  for (const mode of ['missing','empty','partial','denied','changed','busy','abort','again','shortGrant','slow']) {
    const state={...video,paused:true,seeking:false,readyState:4};
    const content=Buffer.concat([movie,movie]), offset=120*block;
    const target='bytes='+offset+'-'+(152*block-1);
    const abort=new AbortController(), failures=[], attempts=[];
    const entered=Promise.withResolvers(), resume=Promise.withResolvers();
    const {open,read,requests}=setup(t,(row,n,signal)=>{
      if (n===1) {
        indexResponse(row);
        row.headers['X-Violet-Index-Range']='bytes 0-'+(36*block-1)+'/'+content.length;
        return;
      }
      if (!row.headers['Content-Range'].startsWith('bytes '+offset+'-')) return;
      attempts.push(n);
      if (attempts.length===1) {
        entered.resolve();
        if (mode==='empty'||mode==='partial') {
          const bad=Buffer.alloc(1701,255);
          row.body=new ReadableStream({start(c) {
            if(mode==='partial') c.enqueue(bad);
            signal.addEventListener('abort',()=>c.error(Error('abort')),{once:true});
          }});
          return;
        }
        if(mode==='slow') return resume.promise;
        return untilAborted(signal);
      }
      if (mode==='denied')row.status=403;
      if (mode==='busy')row.status=429;
      if (mode==='changed')row.headers.ETag='"different"';
      if (mode==='again')return untilAborted(signal);
    },{
      index:true,clock:timings(),video:state,bytes:content,fastTimeout:true,
      cancel:(range,n)=>range==='bytes=0-'&&n===68,
      date:{now:()=>mode==='shortGrant'?4102444794000:Date.now()},
    });
    const session=await open(signed,'mp4',abort.signal,{onFailure:x=>failures.push(x)});
    assert.equal((await read(session,'bytes=0-')).end,'cancel');
    Object.assign(state,{seeking:true,currentTime:190,readyState:1});
    const pending=read(session,'bytes='+(offset+37)+'-');
    await entered.promise;
    if(mode==='abort')abort.abort();
    if(mode==='slow')resume.resolve();
    const result=await pending;
    const retry=!['slow','shortGrant','abort'].includes(mode);
    assert.equal(attempts.length,retry?2:1,mode);
    for (const [i,n] of attempts.entries()) {
      assert.equal(requests[n-1].init.headers.Range,target,mode);
      assert.equal(requests[n-1].init.headers['X-Violet-Window'],i?undefined:'stream',mode);
    }
    assert.equal(requests.filter(r=>r.init.headers['X-Violet-Index']).length,1);
    assert(session.stats().peak<=2);
    if (['missing','empty','partial','slow'].includes(mode)) {
      assert.equal(result.end,'end',mode);
      assert.deepEqual(result.body,content.subarray(offset+37));
      assert.deepEqual(failures,[]);
    } else {
      assert.equal(result.end,'error',mode);
      assert.equal(result.body.length,0);
      assert.deepEqual(failures,mode==='abort'?[]:
        [{denied:'denied',changed:'invalid-range',busy:'busy'}[mode]||'range-timeout'],mode);
    }
  }
});

test('HTTP/2 checks membership again even when all rewind bytes are cached', async t => {
  let revoked = false;
  const failures = [];
  const {open, read, requests} = setup(t, (row, n) => {
    if (n === 1) return indexResponse(row);
    if (revoked) row.status = 403;
  }, {clock: timings(), index: true});
  const session = await open(signed, 'mp4', undefined, {onFailure: code => failures.push(code)});
  const start = 42 * block;
  assert.deepEqual((await read(session, 'bytes=' + start + '-')).body, movie.subarray(start));
  revoked = true;
  const result = await read(session, 'bytes=' + start + '-' + (start + 100));
  assert.equal(requests.at(-1).init.headers.Range, 'bytes=' + start + '-' + start);
  assert.equal(result.body.length, 0);
  assert.equal(result.end, 'error');
  assert.deepEqual(failures, ['denied']);
});

test('a slow H2 membership probe gates every byte of a cached reopen', async t => {
  for (const status of [206,403,410]) {
    const failures=[], timers=[];
    const blocked=Promise.withResolvers(), begun=Promise.withResolvers();
    const {open,read,requests}=setup(t,async (row,n,signal)=>{
      if(n===1) return indexResponse(row);
      if(row.body.length!==1)return;
      begun.resolve();
      await blocked.promise;
      signal.throwIfAborted();
      row.status=status;
    },{clock:timings(),index:true,setTimer(fn,ms){
      const handle=setTimeout(fn,ms);
      timers.push({handle,ms,fn});
      return handle;
    }});
    const session=await open(signed,'mp4',undefined,{onFailure:code=>failures.push(code)});
    const start=42*block;
    assert.deepEqual((await read(session,'bytes='+start+'-')).body,movie.subarray(start));
    const delivered=session.stats().delivered;
    timers.length=0;
    const next=read(session,'bytes='+start+'-'+(start+100));
    await begun.promise;
    const timer=timers.at(-1);
    assert.equal(requests.at(-1).init.headers.Range,'bytes='+start+'-'+start);
    const expectedBudget=timer.ms;
    if(timer.ms<=4000)timer.fn();
    assert.equal(session.stats().delivered,delivered);
    blocked.resolve();
    const result=await next;
    assert.equal(expectedBudget,16000);
    assert.deepEqual(failures,status===206?[]:['denied']);
    assert.equal(result.end,status===206?'end':'error');
    assert.deepEqual(result.body,status===206?movie.subarray(start,start+101):Buffer.alloc(0));
  }
});

test('a worker-controlled page can learn HTTP/2 after the index probe', async t => {
  const resources = [];
  const {open, read, requests} = setup(t, (row, n) => {
    if (n === 1) indexResponse(row);
  }, {clock: timings('', resources), index: true});
  const session = await open(signed);
  resources.push({name: signed, transferSize: 300, nextHopProtocol: 'h2'});
  const result = await read(session, 'bytes=' + 42 * block + '-');
  assert.deepEqual(result.body, movie.subarray(42 * block));
  assert.equal(requests[1].init.headers.Range, 'bytes=' + 42 * block + '-' + (72 * block - 1));
});

test('denial on a cached HTTP/2 rewind closes the other pending media transfer', async t => {
  const pending = Promise.withResolvers();
  const failures = [];
  const {open, read, requests} = setup(t, (row, n, signal) => {
    if (n === 1) return indexResponse(row);
    if (n === 2) {
      pending.resolve(signal);
      return untilAborted(signal);
    }
    row.status = 403;
  }, {clock: timings(), index: true});
  const session = await open(signed, 'mp4', undefined, {onFailure: code => failures.push(code)});
  assert.deepEqual((await read(session, 'bytes=0-31')).body, movie.subarray(0, 32));
  const current = read(session, 'bytes=' + 42 * block + '-');
  const signal = await pending.promise;
  const back = await read(session, 'bytes=0-31');
  assert.equal(back.end, 'error');
  assert.equal(back.body.length, 0);
  assert.equal(requests.at(-1).init.headers.Range, 'bytes=0-0');
  assert.equal(signal.aborted, true);
  assert.equal((await current).end, 'error');
  assert.equal(session.stats().cachedBlocks, 0);
  assert.deepEqual(failures, ['denied']);
});

test('streaming hints only apply to authorized, aligned proxy MP4 windows', async t => {
  for (const [url, format, protocol, expected] of [
    [signed, 'mp4', 'h2', true], [signed, 'm4v', 'h2', true],
    [signed, 'mp4', 'http/1.1', false], [signed, 'webm', 'h2', false],
    [direct, 'mp4', 'h2', false],
  ]) {
    const {open, read, requests} = setup(t, undefined, {clock: timings(protocol)});
    const session = await open(url, format);
    const first = 42 * block;
    assert.deepEqual((await read(session, 'bytes=' + first + '-')).body, movie.subarray(first));
    assert.equal(requests[0].init.headers['X-Violet-Window'], undefined);
    const hints = requests.filter(r => r.init.headers['X-Violet-Window'] !== undefined);
    assert.equal(hints.length > 0, expected);
    for (const {url, init} of hints) {
      assert.equal(url, signed);
      assert.equal(init.headers['X-Violet-Window'], 'stream');
      const [, start, end] = /^bytes=(\d+)-(\d+)$/.exec(init.headers.Range);
      assert.equal((+end + 1) % (4 * block), 0);
      assert(+end < movie.length && +end + 1 - start <= 32 * block);
    }
    if (expected) {
      await read(session, 'bytes=' + first + '-' + (first + 31));
      assert.equal(requests.at(-1).init.headers['X-Violet-Window'], undefined);
    }
  }
});

test('an interrupted validated HTTP/2 window resumes once at its first incomplete block', async t => {
  const first = 42 * block, stop = 72 * block;
  for (const mode of ['reset', 'short', 'twice', 'denied', 'changed', 'busy', 'retryAfter',
    'expired', 'cancel', 'missing', 'weak', 'badRange', 'unavailable']) {
    const failures = [];
    const abort = new AbortController();
    let now = Date.now();
    const {open, read, requests} = setup(t, (row, n) => {
      if (mode === 'missing') delete row.headers.ETag;
      if (mode === 'weak') row.headers.ETag = 'W/"weak"';
      if (n === 2) {
        if (mode === 'badRange') { row.headers['Content-Range'] = 'bytes 2-8/9'; return; }
        if (mode === 'unavailable') { row.status = 403; return; }
        const bytes = Buffer.from(row.body.subarray(0, 3 * block + 117));
        bytes.fill(255, 3 * block); // Corrupt the incomplete block on purpose.
        let sent = false;
        row.body = new ReadableStream({
          pull(controller) {
            if (!sent) { sent = true; controller.enqueue(bytes); return; }
            if (mode === 'expired') now = 4102444800000;
            if (mode === 'cancel') abort.abort();
            if (mode === 'short') controller.close();
            else controller.error(new TypeError('interrupted'));
          },
        }, {highWaterMark: 0});
      }
      if (n === 3) {
        if (mode === 'twice') row.body = row.body.subarray(0, 13);
        if (mode === 'denied') row.status = 403;
        if (mode === 'changed') row.headers.ETag = '"other"';
        if (mode === 'busy') row.status = 429;
        if (mode === 'retryAfter') { row.status = 503; row.headers['Retry-After'] = '6'; }
      }
    }, {clock: timings(), date: {now: () => now}});
    const session = await open(signed, 'mp4', abort.signal, {onFailure: code => failures.push(code)});
    const result = await read(session, 'bytes=' + (first + 17) + '-');
    const retried = !['expired', 'cancel', 'missing', 'weak', 'badRange', 'unavailable'].includes(mode);
    assert.equal(requests[1].init.headers['X-Violet-Window'],
      ['missing', 'weak'].includes(mode) ? undefined : 'stream', mode);
    if (retried) {
      assert.equal(requests[2].init.headers.Range, 'bytes=' + (first + 3 * block) + '-' + (stop - 1));
      assert.equal(requests[2].init.headers['X-Violet-Window'], undefined);
    }
    if (mode === 'reset' || mode === 'short') {
      assert.equal(result.end, 'end');
      assert.deepEqual(result.body, movie.subarray(first + 17));
      assert.deepEqual(failures, []);
    } else {
      assert.equal(result.end, 'error', mode);
      assert.equal(requests.length, retried ? 3 : 2, mode);
      const codes = {denied: 'denied', busy: 'busy', retryAfter: 'busy', expired: 'expired',
        missing: 'network', weak: 'network', unavailable: 'denied'};
      assert.deepEqual(failures, mode === 'cancel' ? [] : [codes[mode] || 'invalid-range'], mode);
      assert(result.body.length <= 3 * block);
    }
  }
});

test('only signed HTTP/2 MP4 startup gets the longer header budget', async t => {
  for (const [url, format, protocol, expected] of [
    [signed, 'mp4', 'h2', 3200], [signed, 'm4v', 'h2', 3200],
    [signed, 'mp4', 'http/1.1', 1600], [signed, 'mp4', '', 1600],
    [signed, 'webm', 'h2', 1600], [direct, 'mp4', 'h2', 1600],
  ]) {
    const timers = [], failures = [];
    const {open, requests} = setup(t, (_, n, signal) => untilAborted(signal), {
      index: true, clock: timings(protocol),
      setTimer: (fn, ms) => {
        if (ms === 250) return setTimeout(fn, ms);
        timers.push(ms);
        return setTimeout(fn, 0);
      },
    });
    assert.equal(await open(url, format, undefined, {onFailure: x => failures.push(x)}), null);
    assert.equal(requests.length, 1);
    assert.deepEqual(timers, [expected]);
    assert.deepEqual(failures, ['probe-timeout']);
  }
});

test('a partial first block cannot restart the HTTP/2 probe budget', async t => {
  for (const delay of [300, 3000, 3300]) {
    const timers = [], failures = [];
    let now = 0;
    const {open, requests} = setup(t, (row, n, signal) => {
      now = delay;
      row.body = new ReadableStream({start(controller) {
        controller.enqueue(movie.subarray(0, 9));
        signal.addEventListener('abort', () => controller.error(Error('cancelled')), {once: true});
      }});
    }, {
      clock: {...timings(), now: () => now},
      setTimer: (fn, ms) => {
        if (ms === 250) return setTimeout(fn, ms);
        timers.push(ms);
        return setTimeout(fn, ms === 3200 ? ms : 0);
      },
    });
    assert.equal(await open(signed, 'mp4', undefined, {onFailure: x => failures.push(x)}), null);
    assert.equal(requests.length, 1);
    assert(requests[0].init.signal.aborted);
    const left = Math.min(1600, 3200 - delay);
    assert.deepEqual(timers, left > 0 ? [3200, left, left] : [3200]);
    assert.deepEqual(failures, ['probe-timeout']);
  }
});

test('slow HTTP/2 playback postpones the next range without losing bytes', async t => {
  for (const delay of [10, 900]) {
    let now = 0, stream, count = 0, prefetched;
    const {open, read} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n === 2) {
        stream = steppedInput(row.body, signal, () => { now += delay; count++; });
        row.body = stream.body;
      }
      if (n === 3) prefetched = count;
    }, {index: true, clock: {...timings(), now: () => now}, advance: () => stream?.advance()});
    const session = await open(signed);
    const result = await read(session, 'bytes=' + 42 * block + '-');
    assert.deepEqual(result.body, movie.subarray(42 * block));
    assert(prefetched < 30 && (delay === 10 ? prefetched <= 8 : prefetched >= 24), String(prefetched));
    assert.equal(session.stats().peak, 2);
  }
});

test('a contiguous HTTP/2 prefetch survives a slowdown only while the first range progresses', async t => {
  let now = 0, stream, started, done;
  const timers = new Map(), gate = Promise.withResolvers();
  const {open, read} = setup(t, (row, n, signal) => {
    if (n === 1) return indexResponse(row);
    if (n === 2) {
      stream = steppedInput(row.body, signal, offset => {
        now += offset < 10 * block ? 10 : 900;
        for (const [fn, end] of timers) if (now >= end) fn();
        if (offset + block === 30 * block) { done = now; gate.resolve(); }
      });
      row.body = stream.body;
    }
    if (n === 3) {
      started = now;
      return Promise.race([gate.promise, untilAborted(signal)]);
    }
  }, {
    index: true, clock: {...timings(), now: () => now}, advance: () => stream?.advance(),
    setTimer: (fn, ms) => {
      if (ms !== 8000) return setTimeout(fn, ms);
      timers.set(fn, now + ms);
      return fn;
    },
    clearTimer: handle => { if (!timers.delete(handle)) clearTimeout(handle); },
  });
  const session = await open(signed);
  const result = await read(session, 'bytes=' + 42 * block + '-');
  assert.deepEqual(result.body, movie.subarray(42 * block));
  assert(done - started > 8000);
  assert.equal(timers.size, 0);
});

test('a rejected grant does not fall through to native on reopen or cool a fresh signature', async t => {
  for (const [status, code] of [[403, 'denied'], [429, 'busy']]) {
    let now = 2000000000000;
    const failures = [];
    const {open, requests, api} = setup(t, (row, n) => {
      if (n === 1) row.status = status;
    }, {date: {now: () => now}});
    const options = {onFailure: failure => failures.push(failure)};
    assert.equal(await open(signed, 'mp4', undefined, options), null);
    assert.equal(await open(signed, 'mp4', undefined, options), null);
    assert.deepEqual(failures, [code, code]);
    assert.equal(requests.length, 1);
    assert(!JSON.stringify(api.status()).includes('sig='));
    const renewed = await open(signed.replace('a%2Fb', 'new'), 'mp4', undefined, options);
    assert(renewed);
    assert.equal(requests.length, 2);
    now += 6000;
    assert(await open(signed, 'mp4', undefined, options));
    assert.equal(requests.length, 3);
  }
});

test('an abort from the failure callback cannot erase the grant denial', async t => {
  const failures = [], abort = new AbortController();
  const {open, read, requests} = setup(t, (row, n) => { if (n === 2) row.status = 403; });
  const session = await open(signed, 'mp4', abort.signal, {onFailure: code => {
    failures.push(code);
    abort.abort();
  }});
  assert.equal((await read(session, 'bytes=0-2')).body.length, 3);
  assert.equal((await read(session, 'bytes=0-2')).body.length, 0);
  assert.equal(session.stats().cachedBlocks, 0);
  assert.equal(await open(signed, 'mp4', undefined, {onFailure: code => failures.push(code)}), null);
  assert.equal(requests.length, 2);
  assert.deepEqual(failures, ['denied', 'denied']);
});

test('signed data cannot survive expiry during a worker pull', async t => {
  let now = 4102444799000;
  const failures = [];
  const {open, read, requests} = setup(t, undefined, {
    date: {now: () => now}, advance: () => { now = 4102444800000; },
  });
  const session = await open(signed, 'mp4', undefined, {onFailure: code => failures.push(code)});
  const result = await read(session, 'bytes=0-131071');
  assert.equal(result.end, 'error');
  assert(result.body.length < 131072);
  assert.equal(session.stats().cachedBlocks, 0);
  assert.equal(session.stats().mode, 'closed');
  assert.equal((await read(session, 'bytes=0-1')).status, 410);
  assert.deepEqual(failures, ['expired']);
  assert.equal(requests.length, 1);
});

test('a failed membership check cannot leave an unreportable signed session', async t => {
  for (const failure of ['network', 'range-timeout']) {
    const failures = [];
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 2) {
        if (failure === 'network') throw TypeError('private');
        return untilAborted(signal);
      }
      if (n > 2) row.status = 403;
    }, {fastTimeout: true});
    const session = await open(signed, 'mp4', undefined, {onFailure: code => failures.push(code)});
    assert.equal((await read(session, 'bytes=1-2')).body.length, 2);
    assert.equal((await read(session, 'bytes=1-2')).body.length, 0);
    assert.equal(session.stats().mode, 'closed');
    assert.equal((await read(session, 'bytes=1-2')).status, 410);
    assert.equal(session.stats().cachedBlocks, 0);
    assert.equal(requests.length, 2);
    assert.deepEqual(failures, [failure]);
  }
});

test('direct rejections and Retry-After are scoped to one resource', async t => {
  for (const [url, status, reason] of [
    [direct, 403, 'denied'], [direct, 429, 'busy'], [signed, 503, 'busy'],
  ]) {
    let now = 2000000000000;
    const {open, requests, api} = setup(t, (row, n) => {
      if (n === 1) {
        row.status = status;
        if (reason === 'busy') row.headers['Retry-After'] = '30';
      }
    }, {date: {now: () => now}});
    const failures = [];
    const options = {onFailure: reason => failures.push(reason)};
    assert.equal(await open(url, 'mp4', undefined, options), null);
    now += reason === 'busy' ? 25000 : 3000;
    assert.equal(await open(url, 'mp4', undefined, options), null);
    assert.deepEqual(failures, [reason, reason]);
    assert.equal(requests.length, 1);
    assert(!/grant|viewer|sign=|sig=/.test(JSON.stringify(api.status())));
    const renewed = url === signed ? signed.replace('a%2Fb', 'new') : direct.replace('grant', 'new');
    assert(await open(renewed));
    assert.equal(requests.length, 2);
    now += 5100;
    assert(await open(url));
    assert.equal(requests.length, 3);
  }
});

test('expiry takes priority over a transport cooldown', async t => {
  let now = 4102444799000;
  const failures = [];
  const {open, requests} = setup(t, () => { throw TypeError('private'); }, {date: {now: () => now}});
  const options = {onFailure: code => failures.push(code)};
  assert.equal(await open(signed, 'mp4', undefined, options), null);
  now += 2000;
  assert.equal(await open(signed, 'mp4', undefined, options), null);
  assert.equal(requests.length, 1);
  assert.deepEqual(failures, ['network', 'expired']);
});

test('a paused HTTP/2 seek can overlap the next range until the target is buffered', async t => {
  for (const phase of ['seeking', 'fast', 'playing', 'paused', 'no-metadata', 'buffered', 'revoked']) {
    const state = {
      ...video, paused: phase !== 'playing', seeking: phase !== 'paused',
      readyState: phase === 'no-metadata' ? 0 : 1,
      buffered: phase === 'buffered' ? {length: 1, start: () => 0, end: () => 30} : video.buffered,
    };
    let stream, blocks = 0, requested, now = 1;
    const failures = [];
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n === 2) {
        stream = steppedInput(row.body, signal, () => {
          blocks++;
          now += phase === 'fast' ? 10 : 24;
        });
        row.body = stream.body;
      }
      if (n === 3) {
        requested = blocks;
        if (phase === 'revoked') row.status = 403;
      }
    }, {index: true, video: state, clock: {...timings(), now: () => now}, advance: () => stream?.advance()});
    const session = await open(signed, 'mp4', undefined, {onFailure: x => failures.push(x)});
    const result = await read(session, 'bytes=' + 42 * block + '-');
    // The first window spans 30 blocks. Keep 24 blocks of overlap for
    // playback and fast transfers, 12 for a slower paused seek.
    const overlap = {fast: 24, playing: 24, seeking: 12, revoked: 12};
    assert.equal(30 - requested, overlap[phase] ?? 0, phase);
    assert(session.stats().peak <= 2);
    if (phase === 'revoked') {
      assert.equal(result.end, 'error');
      assert.deepEqual(failures, ['denied']);
      assert.equal(requests.length, 3);
      assert.equal(session.stats().cachedBlocks, 0);
      assert(requests[1].init.signal.aborted);
    } else {
      assert.equal(result.end, 'end');
      assert.deepEqual(result.body, movie.subarray(42 * block));
      assert.deepEqual(failures, []);
    }
  }
});

test('a paused HTTP/2 seek adapts to first-byte delay only after a same-position restart', async t => {
  for (const [priorWait, wait, expected, mode] of [
    [120, 120, 5], [192, 120, 8], [120, 192, 8], [24, 24, 2], [480, 480, 12],
    [120, 120, 12, 'ordinary'], [120, 120, 12, 'different offset'],
    [120, 120, 12, 'different target'], [120, 120, 12, 'late'],
  ]) {
    const state = {...video, paused: true, seeking: true};
    const old = 'bytes=' + 40 * block + '-';
    const stopped = Promise.withResolvers();
    const first = mode === 'different offset' ? 43 : 42;
    let stream, now = 1, blocks = 0, requested;
    const {open, read} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      const offset = parseInt(row.headers['Content-Range'].slice(6), 10);
      if (offset === 106 * block) now += priorWait;
      if (offset === 40 * block) {
        signal.addEventListener('abort', () => stopped.resolve(), {once: true});
        stream = steppedInput(row.body, signal, () => { now += 24; });
        row.body = stream.body;
      }
      if (offset === first * block) {
        stream = steppedInput(row.body, signal, () => {
          now += blocks++ === 0 ? wait : 24;
        });
        row.body = stream.body;
      }
      if (offset === 72 * block) requested = blocks;
    }, {
      video: state, index: true, clock: {...timings(), now: () => now},
      advance: () => stream?.advance(),
      cancel(range, count) {
        if (range !== old || count !== 2) return false;
        stream = null;
        return true;
      },
    });
    const session = await open(signed);
    const warm = await read(session, 'bytes=' + 106 * block + '-');
    assert.deepEqual(warm.body, movie.subarray(106 * block));
    if (mode !== 'ordinary') {
      const partial = await read(session, old);
      assert.equal(partial.end, 'cancel');
      assert.deepEqual(partial.body, movie.subarray(40 * block, 42 * block));
      await stopped.promise;
      await new Promise(resolve => setImmediate(resolve));
      if (mode === 'different target') state.currentTime += 0.3;
      if (mode === 'late') now += 501;
    }
    const seek = await read(session, 'bytes=' + first * block + '-');
    assert.equal(72 - first - requested, expected, mode || [priorWait, wait].join('/'));
    assert.deepEqual(seek.body, movie.subarray(first * block));
    assert.equal(session.stats().peak, 2);
  }
});

test('only a superseded slow paused seek coalesces the next cold target and still checks the grant', async t => {
  for (const mode of ['slow', 'fast', 'playing', 'nearby', 'settled', 'late',
    'again', 'overlap', 'dispose', 'denied', 'changed', 'expired']) {
    const state = {...video, paused: mode !== 'playing', seeking: true};
    const old = 'bytes=' + 42 * block + '-';
    const middle = 'bytes=' + (mode === 'overlap' ? 64 : 72) * block + '-';
    const stopped = Promise.withResolvers(), failures = [], delays = [];
    let session, stream, cancelPending, now = 1, expired = false;
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n === 2) {
        signal.addEventListener('abort', () => stopped.resolve(), {once: true});
        stream = steppedInput(row.body, signal, () => { now += mode === 'fast' ? 10 : mode === 'late' ? 100 : 32; });
        row.body = stream.body;
      }
      if (n === 3 && mode === 'denied') row.status = 403;
      if (n === 3 && mode === 'changed') row.headers.ETag = '"changed"';
    }, {
      index: true, video: state, clock: {...timings(), now: () => now},
      date: {now: () => expired ? 4102444800000 : Date.now()},
      advance: () => stream?.advance(),
      onStream(range, cancel) {
        if (range === middle) cancelPending = cancel;
      },
      cancel(range, count) {
        if (range !== old || count !== 6) return false;
        stream = null;
        state.currentTime += mode === 'nearby' ? 0.3 : 155;
        state.seeking = mode !== 'settled';
        return true;
      },
      setTimer(fn, ms) {
        if (ms > 120) return setTimeout(fn, ms);
        delays.push(ms);
        if (mode === 'again' || mode === 'overlap') {
          state.currentTime += 60;
          cancelPending();
          return setTimeout(fn, ms);
        }
        return setTimeout(() => {
          if (mode === 'dispose') session.dispose();
          expired = mode === 'expired';
          now += ms;
          fn();
        }, 0);
      },
    });
    session = await open(signed, 'mp4', undefined, {onFailure: reason => failures.push(reason)});
    const prior = await read(session, old);
    assert.equal(prior.end, 'cancel');
    await stopped.promise;
    if (mode === 'again' || mode === 'overlap') {
      const skipped = await read(session, middle);
      assert.equal(skipped.end, 'cancel');
      assert.equal(skipped.body.length, 0);
    }
    const final = await read(session, 'bytes=' + 108 * block + '-');
    const immediate = ['fast', 'playing', 'nearby', 'settled', 'late'].includes(mode);
    assert.equal(delays.length, immediate ? 0 : 1, mode);
    // A replacement overlapping the old in-flight range still checks
    // membership even when its full transfer never starts.
    if (mode === 'overlap') assert.equal(requests[2].init.headers.Range, middle + 64 * block);
    const count = {dispose: 2, expired: 2, overlap: 4}[mode] || 3;
    assert.equal(requests.length, count,
      mode + ': ' + requests.map(r => r.init.headers.Range).join(', '));
    const expected = {denied: 'denied', changed: 'invalid-range', expired: 'expired'}[mode];
    assert.deepEqual(failures, expected ? [expected] : []);
    if (expected || mode === 'dispose') {
      assert.equal(final.end, 'error');
      assert.equal(final.body.length, 0);
      assert.equal(session.stats().cachedBlocks, 0);
    } else {
      assert.equal(final.end, 'end');
      assert.deepEqual(final.body, movie.subarray(108 * block));
      assert.equal(requests.at(-1).init.headers.Range, 'bytes=' + 108 * block + '-' + (116 * block - 1));
    }
  }
});

test('only a fast ongoing HTTP/2 seek fills the free slot behind a pending range', async t => {
  for (const phase of ['fast', 'slow', 'playing', 'settled', 'denied', 'changed']) {
    const videoState = {...video, paused: phase !== 'playing', seeking: phase !== 'playing'};
    const second = Promise.withResolvers(), failures = [];
    let now = 1, pulls = 0, stream, secondAt, thirdAt;
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n === 2) {
        stream = steppedInput(row.body, signal, () => { now += phase === 'slow' ? 80 : 10; });
        row.body = stream.body;
      }
      if (n === 3) {
        secondAt = pulls;
        return Promise.race([second.promise, untilAborted(signal)]);
      }
      if (n === 4) {
        thirdAt = pulls;
        if (phase === 'denied') row.status = 403;
        if (phase === 'changed') row.headers.ETag = '"new"';
      }
    }, {
      video: videoState, index: true, clock: {...timings(), now: () => now},
      advance() {
        stream?.advance();
        if (++pulls === 30 && phase === 'settled') videoState.seeking = false;
        // Block 72 starts the second window. Hold its headers until the
        // decoder has asked for it and the first response is fully consumed.
        if (pulls === 31) second.resolve();
      },
    });
    const session = await open(signed, 'mp4', undefined, {onFailure: x => failures.push(x)});
    const result = await read(session, 'bytes=' + 42 * block + '-');
    const failed = phase === 'denied' || phase === 'changed';
    assert(secondAt >= 6 && secondAt < 30, phase + ':' + secondAt);
    assert(phase === 'fast' || failed ? thirdAt === 30 : thirdAt > 30, phase + ':' + thirdAt);
    assert.equal(session.stats().peak, 2, phase);
    assert.equal(requests.length, 4, phase);
    if (failed) {
      assert.equal(result.end, 'error');
      assert(requests[2].init.signal.aborted);
      assert.deepEqual(failures, [phase === 'denied' ? 'denied' : 'invalid-range']);
      assert.equal(session.stats().cachedBlocks, 0);
      assert.equal(result.body.length, 30 * block);
    } else {
      assert.equal(result.end, 'end');
      assert.deepEqual(failures, []);
      assert.deepEqual(result.body, movie.subarray(42 * block));
    }
  }
});

test('HTTP/2 shortens prefetch only for a late body queued behind the previous one', async t => {
  for (const phase of ['queued', 'prompt', 'late-source', 'high-rtt']) {
    let now = 1, stream, pulls = 0, blocks = 0, overlap;
    const second = Promise.withResolvers();
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n === 2) {
        stream = steppedInput(row.body, signal, offset => {
          if (phase === 'high-rtt' && !offset) now += 800;
          now += phase === 'prompt' ? 10 : 40;
        });
        row.body = stream.body;
      }
      if (n === 3) {
        return second.promise.then(() => {
          if (phase === 'late-source') now += 300;
          stream = steppedInput(row.body, signal, () => { blocks++; now += 20; });
          stream.advance();
          row.body = stream.body;
        });
      }
      if (n === 4) overlap = 32 - blocks;
    }, {
      index: true, clock: {...timings(), now: () => now},
      advance() {
        stream?.advance();
        if (++pulls === 31) second.resolve();
      },
    });
    const session = await open(signed);
    const result = await read(session, 'bytes=' + 42 * block + '-');
    assert.equal(overlap, phase === 'queued' ? 16 : 24, phase);
    assert.deepEqual(result.body, movie.subarray(42 * block));
    assert.equal(session.stats().peak, 2);
    assert.equal(requests.length, 4);
  }
});

test('a stalled HTTP/2 player waits one more interval for a queued successor, never its body', async t => {
  for (const mode of ['late', 'silent', 'paused', 'ready', 'ended', 'error', 'expired', 'body', 'denied', 'changed']) {
    const state = {...video, paused: false, readyState: mode === 'ready' ? 3 : 2,
      seeking: false, ended: mode === 'ended'};
    let stream, now = 0, expired = false;
    const gate = Promise.withResolvers(), atBoundary = Promise.withResolvers();
    const timers = new Set(), failures = [];
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n === 2) {
        stream = steppedInput(row.body, signal, () => { now += 500; });
        row.body = stream.body;
      }
      if (n === 3) {
        if (mode === 'body') {
          row.body = new ReadableStream({start(c) {
            signal.addEventListener('abort', () => c.error(Error('aborted')), {once: true});
          }});
          return;
        }
        if (mode === 'denied') row.status = 403;
        if (mode === 'changed') row.headers.ETag = '"new"';
        return Promise.race([gate.promise, untilAborted(signal)]);
      }
    }, {
      index: true, video: state, clock: {...timings(), now: () => now},
      date: {now: () => expired ? 4102444795000 : Date.now()},
      advance: () => stream?.advance(),
      cancel: (_, count) => { if (count === 30) atBoundary.resolve(); },
      setTimer: (fn, ms) => {
        if (ms !== 8000) return setTimeout(fn, ms);
        timers.add(fn);
        return fn;
      },
      clearTimer: id => { if (typeof id === 'function') timers.delete(id); else clearTimeout(id); },
    });
    const session = await open(signed, 'mp4', undefined, {onFailure: x => failures.push(x)});
    const result = read(session, 'bytes=' + 42 * block + '-');
    await atBoundary.promise;
    // Let the consumer's pull for block 72 reach the reader.
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(requests.length, 3, mode);
    function tick() {
      assert.equal(timers.size, 1, mode);
      now += 8000;
      const [fn] = timers;
      timers.delete(fn);
      fn();
    }
    expired = mode === 'expired';
    state.paused = mode === 'paused';
    if (mode === 'error') state.error = {code: 2};
    tick();
    if (['late', 'silent', 'denied', 'changed'].includes(mode)) {
      assert(!requests[2].init.signal.aborted, mode);
      if (mode === 'silent') tick();
      else gate.resolve();
    }
    const response = await result;
    if (mode === 'late') {
      assert.deepEqual(response.body, movie.subarray(42 * block));
      assert.deepEqual(failures, []);
      assert.equal(requests.length, 4);
    } else {
      assert.equal(response.end, 'error', mode);
      assert.deepEqual(failures, [{denied: 'denied', changed: 'invalid-range'}[mode] || 'range-timeout'], mode);
      assert.equal(requests.length, 3, mode);
      assert.equal(session.stats().cachedBlocks, 0, mode);
    }
    assert.equal(timers.size, 0, mode);
  }
});


function referencedIndex(data) {
  const payload = Buffer.alloc(12 * (block + 12));
  const rows = [
    null, [5, 8190, 1, 0], [4, 33, block - 1, block - 2],
    [7, 1, 2 * block - 3, block + 5], [block - 4, 1, 4 * block - 4, 4 * block - 4],
    [8, 2048, block + 5, 0], [block - 8, 2, 4 * block - 5, 2 * block - 3],
  ];
  for (let b = 0; b < 12; b++) {
    const start = b * block, offset = b * (block + 12);
    const raw = Buffer.from(data.subarray(start, start + block));
    if (rows[b]) {
      const [from, count, ref, rel] = rows[b];
      payload.writeUInt16BE(from, offset);
      payload.writeUInt16BE(count, offset + 2);
      payload.writeUInt32BE(ref, offset + 4);
      payload.writeUInt32BE(rel, offset + 8);
      for (let i = 0; i < count * 4; i += 4) {
        const pos = start + from + i;
        const prior = data.readUInt32BE(rel ? rel + i : pos - 4);
        raw.writeUInt32BE((data.readUInt32BE(pos) - data.readUInt32BE(ref + i) - prior) >>> 0, from + i);
      }
    }
    for (let i = 0; i < block; ++i) {
      payload[offset + 12 + (i % 4) * block / 4 + (i >> 2)] = raw[i] - (i < 4 ? 0 : raw[i - 4]);
    }
  }
  return payload;
}

function refsResponse(row, payload, level = 2) {
  row.status = 200;
  row.body = gzipSync(payload, {level});
  row.headers = {
    'Content-Type': 'application/gzip',
    'X-Violet-Index-Filter': 'delta4-refs-v1',
    'X-Violet-Index-Range': 'bytes 0-' + (12 * block - 1) + '/' + movie.length,
    'X-Violet-Index-Validator': '"version-one"',
    'X-Violet-Index-Stamp': 'etag-v1',
  };
}

test('signed MP4 references use only reconstructed, possibly unaligned earlier words', async t => {
  const data = Buffer.from(movie);
  data.fill(255, 0, 32);
  data.writeUInt32BE(1, block + 5);
  data.writeUInt32BE(0xffffffff, block + 9);
  data.writeUInt32BE(0, 2 * block + 4);
  const {open, read, requests} = setup(t, (row, n) => {
    if (n === 1) refsResponse(row, referencedIndex(data));
  }, {index: true, bytes: data});
  const session = await open(signed);
  assert(session);
  assert.equal(requests[0].init.headers['X-Violet-Index-Blocks'], 'refs-v1');
  assert.equal(session.stats().indexBytes, 12 * block);
  const result = await read(session, 'bytes=0-');
  assert.equal(result.end, 'end');
  assert.deepEqual(result.body, data);
  assert.equal(session.stats().bytes, data.length);
  for (const {init} of requests.slice(1)) {
    assert.equal(init.headers['X-Violet-Index-Blocks'], undefined);
    assert.ok(parseInt(init.headers.Range.slice(6), 10) >= 12 * block);
  }
  session.dispose();
  assert.equal(session.stats().cachedBlocks, 0);
});

test('the first referenced block is available while later gzip records are pending', async t => {
  let finish;
  const {open, read, requests} = setup(t, (row, n) => {
    if (n !== 1) return;
    refsResponse(row, referencedIndex(movie), 0);
    const wire = row.body;
    row.body = new ReadableStream({start(c) {
      c.enqueue(wire.subarray(0, block + 100));
      finish = () => {
        for (let i = block + 100; i < wire.length; i += 503) c.enqueue(wire.subarray(i, i + 503));
        c.close();
      };
    }});
  }, {index: true});
  const session = await open(signed);
  assert(session);
  assert.equal(session.stats().cachedBlocks, 1);
  assert.equal(requests.length, 1);
  finish();
  assert.deepEqual((await read(session, 'bytes=0-')).body, movie);
});

test('a malformed reference, stamp or record length stops that prefix', async t => {
  const payload = referencedIndex(movie), second = block + 12;
  for (const change of [
    (_, h) => delete h['X-Violet-Index-Stamp'],
    (_, h) => h['X-Violet-Index-Stamp'] = 'other',
    (_, h) => h['X-Violet-Index-Stamp'] = 'last-modified-v1',
    b => b.writeUInt16BE(4, 0),
    b => b.writeUInt32BE(1, 4),
    b => b.writeUInt32BE(1, 8),
    b => { b.writeUInt16BE(4, 0); b.writeUInt16BE(1, 2); b.writeUInt32BE(1, 4); },
    b => b.writeUInt16BE(0, second + 2),
    b => b.writeUInt16BE(3, second),
    b => b.writeUInt16BE(8191, second + 2),
    b => b.writeUInt32BE(0, second + 4),
    b => b.writeUInt32BE(9, second + 4),
    b => b.writeUInt32BE(9, second + 8),
    b => b.writeUInt32BE(0xffffffff, second + 4),
    b => b.writeUInt32BE(0xffffffff, second + 8),
    b => b.subarray(0, -1),
    b => Buffer.concat([b, Buffer.from([0])]),
  ]) {
    const failures = [];
    const {open, requests} = setup(t, row => {
      const bytes = Buffer.from(payload);
      refsResponse(row, payload);
      const replacement = change(bytes, row.headers);
      row.body = gzipSync(Buffer.isBuffer(replacement) ? replacement : bytes);
    }, {index: true});
    const session = await open(signed, 'mp4', undefined, {onFailure: x => failures.push(x)});
    for (let i = 0; !failures.length && i < 100; i++) await new Promise(r => setTimeout(r, 5));
    assert.deepEqual(failures, ['invalid-range'], String(change));
    assert.equal(requests.length, 1);
    if (session) assert.equal(session.stats().cachedBlocks, 0);
  }
});

test('referenced indexes retain both source headers across the next range', async t => {
  for (const [tag, date, replace] of [[bareTag, modified, true], [null, modified, false]]) {
    const failures = [];
    const {open, read, requests} = setup(t, (row, n) => {
      if (n === 1) {
        refsResponse(row, referencedIndex(movie));
        row.headers['X-Violet-Index-Stamp'] = tag ? 'etag-v1' : 'last-modified-v1';
        row.headers['X-Violet-Index-Validator'] = tag ?? date;
        row.headers['X-Violet-Index-Last-Modified'] = date;
      } else {
        versionHeaders(row, false, tag, replace ? replaced : date);
      }
    }, {index: true});
    const session = await open(signed, 'mp4', undefined, {onFailure: x => failures.push(x)});
    assert(session);
    const first = 20 * block;
    const result = await read(session, 'bytes=' + first + '-');
    if (replace) {
      assert.equal(result.end, 'error');
      assert.equal(result.body.length, 0);
      assert.equal(requests.length, 2);
      assert.deepEqual(failures, ['invalid-range']);
    } else {
      assert.deepEqual(result.body, movie.subarray(first));
      assert.deepEqual(failures, []);
    }
  }
});

test('the reference header cannot complete a partial first-block probe', async t => {
  const failures = [];
  const {open, requests} = setup(t, (row, n, signal) => {
    refsResponse(row, referencedIndex(movie), 0);
    const partial = row.body.subarray(0, block + 20);
    row.body = new ReadableStream({start(c) {
      c.enqueue(partial);
      signal.addEventListener('abort', () => c.error(Error('aborted')), {once: true});
    }});
  }, {index: true, fastTimeout: true, clock: timings()});
  assert.equal(await open(signed, 'mp4', undefined, {onFailure: x => failures.push(x)}), null);
  assert.equal(requests.length, 1);
  assert.deepEqual(failures, ['probe-timeout']);
});

test('a stalled signed window with usable blocks gets only one exact ordinary Range continuation', async t => {
  const start = 42 * block, delivered = 3 * block;
  for (const mode of ['seek', 'playing', 'again', 'denied', 'changed', 'partial', 'expiry', 'ready', 'ended', 'paused', 'error', 'cancel']) {
    const state = {...video, seeking: mode === 'seek', paused: mode === 'paused' || mode === 'seek',
      ended: mode === 'ended', readyState: mode === 'ready' ? 3 : 1, error: mode === 'error' ? {code: 2} : null};
    let expired = false, stopped = 0, ticks = 0;
    const timers = new Set(), failures = [], consumed = Promise.withResolvers(), retry = Promise.withResolvers();
    const {open, read, requests} = setup(t, (row, n, signal) => {
      if (n === 1) return indexResponse(row);
      if (n === 3) {
        if (mode === 'denied') row.status = 403;
        if (mode === 'changed') row.headers.ETag = '"other"';
      }
      if (n === 2 || (n === 3 && mode === 'again')) {
        const data = Buffer.from(row.body.subarray(0, (mode === 'partial' ? 0 : delivered) + 117));
        data.fill(255, data.length - 117);
        row.body = new ReadableStream({
          start(c) {
            c.enqueue(data);
            if (mode === 'partial') consumed.resolve();
            signal.addEventListener('abort', () => c.error(Error('aborted')), {once: true});
          },
          cancel() { stopped++; },
        });
      }
    }, {
      index: true, video: state, clock: timings(),
      date: {now: () => expired ? 4102444795000 : Date.now()},
      cancel: (_, n) => {
        if (n === 3) consumed.resolve();
        if (n === 6) retry.resolve();
        return mode === 'cancel' && n === 3;
      },
      setTimer(fn, ms) {
        if (ms !== 8000) return setTimeout(fn, ms);
        timers.add(fn);
        return fn;
      },
      clearTimer(id) { if (typeof id === 'function') timers.delete(id); else clearTimeout(id); },
    });
    const session = await open(signed, 'mp4', undefined, {onFailure: reason => failures.push(reason)});
    const result = read(session, 'bytes=' + start + '-');
    async function tick() {
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(timers.size, 1, mode + ++ticks);
      const [timeout] = timers;
      timers.delete(timeout);
      timeout();
    }
    await consumed.promise;
    expired = mode === 'expiry';
    if (mode !== 'cancel') await tick();
    if (mode === 'again') { await retry.promise; await tick(); }
    const response = await result;
    const resume = ['seek', 'playing', 'again', 'denied', 'changed'].includes(mode);
    assert.equal(stopped, resume ? 1 : 0, mode);
    if (resume) {
      assert.equal(requests[2].init.headers.Range, 'bytes=' + (start + delivered) + '-' + (72 * block - 1));
      assert.equal(requests[2].init.headers['X-Violet-Window'], undefined);
    } else {
      assert.equal(requests.length, 2, mode);
    }
    if (mode === 'seek' || mode === 'playing') {
      assert.equal(response.end, 'end');
      assert.deepEqual(response.body, movie.subarray(start));
      assert.deepEqual(failures, []);
    } else if (mode === 'cancel') {
      assert.equal(response.end, 'cancel');
      assert.deepEqual(failures, []);
    } else {
      assert.equal(response.end, 'error', mode);
      assert.deepEqual(failures, [{denied: 'denied', changed: 'invalid-range'}[mode] || 'range-timeout'], mode);
      assert.equal(requests.length, resume ? 3 : 2, mode);
    }
  }
});

async function idleWindow(t, mode) {
  const start = 42 * block, delivered = 3 * block;
  const expiry = 4102444800000;
  let now = expiry - 100000, cancel, stopped = 0;
  const timers = new Map(), failures = [], controller = new AbortController();
  const state = Object.assign(new EventTarget(), video, {readyState: 4, paused: true, seeking: false});
  if (mode === 'register') {
    const add = state.addEventListener.bind(state);
    state.addEventListener = (...args) => { add(...args); controller.abort(); };
  }
  const consumed = Promise.withResolvers(), resumed = Promise.withResolvers();
  const checking = Promise.withResolvers(), checked = Promise.withResolvers();
  const {open, read, requests} = setup(t, (row, n, signal) => {
    if (n === 1) {
      indexResponse(row);
      if (mode === 'finite-split') {
        // A jump can cancel the gzip prefix before block 35 arrives.
        const firstHalf = row.body.subarray(0, Math.floor(row.body.length / 2));
        row.body = new ReadableStream({start(c) {
          c.enqueue(firstHalf);
          signal.addEventListener('abort', () => c.error(Error('aborted')), {once: true});
        }});
      }
      return;
    }
    if (n === 3 && mode.startsWith('sw-')) {
      checking.resolve();
      if (mode === 'sw-denied') row.status = 403;
      if (mode === 'sw-changed') row.headers.ETag = '"replacement"';
      return checked.promise;
    }
    if (n === 3 && mode === 'denied') row.status = 403;
    if (n === 3 && mode === 'changed') row.headers.ETag = '"other"';
    if (n !== 2 && !(n === 3 && mode === 'again')) return;
    const data = Buffer.from(row.body.subarray(0, delivered + 117));
    data.fill(255, delivered);
    row.body = new ReadableStream({
      start(c) {
        c.enqueue(data);
        signal.addEventListener('abort', () => c.error(Error('aborted')), {once: true});
      },
      cancel() {
        stopped++;
        if (mode === 'before') controller.abort();
      },
    });
  }, {
    index: true, video: state, clock: timings(), date: {now: () => now},
    onStream: (_, stop) => { cancel = stop; },
    holdPull: range => mode === 'sw-idle' && range !== 'bytes=' + start + '-',
    cancel(_, n) {
      if (n === 3) consumed.resolve();
      if (n === 6) resumed.resolve();
      return false;
    },
    setTimer(fn, ms) { timers.set(fn, ms); return fn; },
    clearTimer(fn) { timers.delete(fn); },
  });
  const session = await open(signed, 'mp4', controller.signal, {onFailure: reason => failures.push(reason)});
  if (mode === 'finite-warm') {
    for (let i = 0; i < 1000 && session.stats().cachedBlocks < 36; ++i) {
      await new Promise(resolve => setTimeout(resolve, 1));
    }
    assert.equal(session.stats().cachedBlocks, 36);
  }
  const result = read(session, 'bytes=' + start + '-');
  const settle = () => new Promise(resolve => setImmediate(resolve));
  async function tick(ms) {
    await settle();
    const entry = [...timers].find(([,delay]) => delay === ms);
    assert.ok(entry, mode + ' expected ' + ms + 'ms');
    timers.delete(entry[0]);
    now += ms;
    entry[0]();
    await settle();
  }
  const listeners = count => {
    for (const type of ['play', 'seeking']) assert.equal(getEventListeners(state, type).length, count, mode);
  };
  await consumed.promise;
  const prior = session.stats().cancelled;
  if (mode === 'race') state.paused = false;
  await tick(8000);
  if (!['race', 'register', 'before'].includes(mode)) {
    assert.equal(stopped, 1);
    assert.deepEqual(failures, []);
    assert.equal(session.stats().mode, 'ranges');
    assert.equal(session.stats().cancelled, prior + 1);
    assert.equal(requests.length, 2);
    listeners(1);
  }
  if (mode.startsWith('finite')) {
    const cancelFirst = cancel;
    const pair = mode === 'finite-split' || mode === 'finite-warm';
    const next = pair ? 35 * block : mode === 'finite' ? 86 * block : mode === 'finite-cross' ? start - block : 0;
    const stop = mode === 'finite' ? next + 123 : start + delivered + 123;
    const other = read(session, 'bytes=' + next + '-' + (stop - 1));
    for (let i = 0; i < 20 && requests.length === 2; ++i) await settle();
    assert.ok(requests.length > 2, mode + ' stalled behind an idle window');
    assert.deepEqual((await other).body, movie.subarray(next, stop));
    if (mode === 'finite') {
      assert.equal(requests[2]?.init.headers.Range, 'bytes=' + next + '-' + (next + block - 1));
      assert.equal(requests.length, 3);
      listeners(1);
      cancelFirst();
    } else {
      const offset = start + delivered;
      const fromCache = mode === 'finite-cached' || mode === 'finite-warm';
      if (fromCache) assert.equal(requests[2].init.headers.Range, 'bytes=' + next + '-' + next);
      if (pair) {
        const gap = mode === 'finite-warm' ? 36 * block : next;
        assert.equal(requests[fromCache ? 3 : 2].init.headers.Range, 'bytes=' + gap + '-' + (start - 1));
      }
      const suffix = requests.findIndex(r => r.init.headers.Range === 'bytes=' + offset + '-' + (72 * block - 1));
      assert.ok(suffix >= (fromCache ? 4 : 3));
      assert.ok(requests[suffix - 1].init.headers.Range.endsWith('-' + (start - 1)));
      listeners(0);
    }
    const original = await result;
    if (mode !== 'finite') assert.deepEqual(original.body, movie.subarray(start));
    assert.deepEqual(failures, []);
    session.dispose();
    await settle();
    listeners(0);
    assert.equal(timers.size, 0);
    return;
  }
  if (mode.startsWith('sw-')) {
    const cancelFirst = cancel;
    if (mode === 'sw-after') {
      state.seeking = true;
      state.dispatchEvent(new Event('seeking'));
      state.seeking = false;
      await tick(32);
    }
    const first = start + delivered;
    const next = mode === 'sw-prefix' ? start - block :
      mode === 'sw-next' ? first + block : mode === 'sw-cache' ? first - block : first;
    const range = 'bytes=' + next + '-' + (mode === 'sw-cache' ? first - 1 : '');
    const other = read(session, range, mode === 'sw-head' ? 'HEAD' : 'GET');
    await checking.promise;
    assert.equal(requests[2].init.headers.Range, 'bytes=' + next + '-' + (mode === 'sw-prefix' ? start - 1 : next));
    const advance = ['sw-same', 'sw-next', 'sw-after', 'sw-both', 'sw-prefix'].includes(mode);
    const keep = mode === 'sw-both' || mode === 'sw-prefix';
    if (advance && !keep) cancelFirst();
    await settle();
    assert.equal(requests.length, 3, mode);
    const rejected = {'sw-denied': 'denied', 'sw-changed': 'invalid-range', 'sw-expired': 'expired'}[mode];
    if (mode === 'sw-expired') now = expiry;
    checked.resolve();
    if (advance) {
      for (let i = 0; i < 20 && requests.length === 3; ++i) await settle();
      assert.ok(requests.length >= 4, mode + ' stayed parked');
      assert.equal(requests[3].init.headers.Range, 'bytes=' + first + '-' + (72 * block - 1));
      assert.equal(requests[3].init.headers['X-Violet-Window'], undefined);
      assert.deepEqual((await other).body, movie.subarray(next));
      if (keep) assert.deepEqual((await result).body, movie.subarray(start));
      else assert.equal((await result).end, 'cancel');
    } else {
      if (mode === 'sw-idle') { await settle(); await settle(); cancel(); }
      assert.equal((await other).end, mode === 'sw-idle' ? 'cancel' : rejected ? 'error' : 'end');
      await settle();
      assert.equal(requests.length, 3, mode);
      if (!rejected) { listeners(1); cancelFirst(); }
      await result;
    }
    assert.deepEqual(failures, rejected ? [rejected] : []);
    session.dispose();
    await settle();
    listeners(0);
    assert.equal(timers.size, 0, mode);
    return;
  }
  if (mode === 'stale') {
    state.dispatchEvent(new Event('play'));
    state.dispatchEvent(new Event('seeking'));
    await settle();
    listeners(1);
    assert.equal(requests.length, 2);
  }
  if (mode === 'close') controller.abort();
  if (mode === 'cancel') cancel();
  if (mode === 'seek-cancel' || mode === 'cached' || mode === 'near') {
    state.seeking = true;
    state.dispatchEvent(new Event('seeking'));
    assert.equal(requests.length, 2);
    if (mode === 'seek-cancel') cancel();
    else {
      if (mode === 'cached') state.seeking = false;
      await tick(32);
      if (mode === 'cached') {
        listeners(1);
        assert.equal(requests.length, 2);
      }
    }
  }
  if (mode === 'natural') await tick(92000);
  if (['play', 'denied', 'expired', 'again', 'changed', 'cached', 'stale'].includes(mode)) {
    now = mode === 'expired' ? expiry : now + 60000;
    state.paused = false;
    state.dispatchEvent(new Event('play'));
  }
  if (mode === 'again') { await resumed.promise; await tick(8000); }
  const response = await result;
  await settle();
  listeners(0);
  const noResume = ['register', 'before', 'cancel', 'close', 'seek-cancel', 'expired', 'natural'].includes(mode);
  if (noResume) assert.equal(requests.length, 2, mode);
  else {
    assert.equal(requests[2].init.headers.Range, 'bytes=' + (start + delivered) + '-' + (72 * block - 1));
    assert.equal(requests[2].init.headers['X-Violet-Window'], undefined);
  }
  if (['play', 'race', 'near', 'cached', 'stale'].includes(mode)) {
    assert.equal(response.end, 'end');
    assert.deepEqual(response.body, movie.subarray(start));
    assert.deepEqual(failures, []);
  } else if (['before', 'register', 'close', 'cancel', 'seek-cancel'].includes(mode)) {
    assert.equal(response.end, ['cancel', 'seek-cancel'].includes(mode) ? 'cancel' : 'error');
    assert.deepEqual(failures, []);
  } else {
    assert.equal(response.end, 'error');
    assert.deepEqual(failures, [{denied: 'denied', changed: 'invalid-range', again: 'range-timeout'}[mode] || 'expired']);
    assert.equal(requests.length, noResume ? 2 : 3);
  }
  assert.equal(session.stats().cancelled, prior + 1, mode);
  session.dispose();
  assert.equal(session.stats().cachedBlocks, 0);
  assert.equal(timers.size, 0, mode);
}

test('an idle displayed frame waits for play or a pending seek and resumes at the first incomplete block', async t => {
  for (const mode of ['play', 'race', 'near', 'cached', 'stale']) await idleWindow(t, mode);
});

test('an idle signed window stops on expiry, denial, replacement, or a second timeout', async t => {
  for (const mode of ['expired', 'natural', 'denied', 'changed', 'again']) await idleWindow(t, mode);
});

test('cancelling during listener setup or a new seek leaves no idle timer or stale request', async t => {
  for (const mode of ['before', 'register', 'close', 'cancel', 'seek-cancel']) await idleWindow(t, mode);
});

for (const mode of ['same', 'next', 'after', 'both', 'prefix', 'idle', 'head', 'cache', 'denied', 'changed', 'expired']) {
  test('a second worker request during an idle window respects authorized demand ' + mode,
    t => idleWindow(t, 'sw-' + mode));
}

for (const mode of ['finite', 'finite-cross', 'finite-cached', 'finite-split', 'finite-warm']) {
  test('a finite range alongside a parked consumer can progress ' + mode, t => idleWindow(t, mode));
}

async function bufferedWindow(t, mode) {
  const content = Buffer.concat([movie, movie], 136 * block);
  const start = 42 * block, split = 72 * block;
  const state = {...video, paused: false, readyState: 4, playbackRate: mode === 'faster' ? 1.5 : 1};
  const timers = new Map(), failures = [], gate = Promise.withResolvers(), held = Promise.withResolvers();
  const logout = new AbortController(), cancelled = Promise.withResolvers();
  let now = 0, epoch = 2e12, cancel;
  const {open, read, requests} = setup(t, (row, n, signal) => {
    if (n === 1) {
      indexResponse(row, 24 * block);
      row.headers['X-Violet-Index-Range'] = 'bytes 0-' + (24 * block - 1) + '/' + content.length;
      if (mode === 'weak') row.headers['X-Violet-Index-Validator'] = 'W/"weak"';
    }
    if (n === 2) {
      // Finish one window before the decoder asks for the next 2 MiB.
      if (mode === 'weak') row.headers.ETag = 'W/"weak"';
      state.buffered = {length: 2, start: i => i ? 60 : 0,
        end: i => i ? 160 : mode === 'gap' && now ? 18.5 : mode === 'faster' ? 40 : 36};
    }
    if (n === 3) {
      if (mode === 'revoked') row.status = 403;
      if (mode === 'busy') row.status = 429;
      if (mode === 'modified') row.headers['Last-Modified'] = 'Sun, 06 Nov 1994 08:49:37 GMT';
      if (mode === 'changed') row.headers.ETag = '"other"';
      if (mode === 'body') row.body = new ReadableStream({start(c) {
        signal.addEventListener('abort', () => c.error(Error('cancelled')), {once: true});
      }});
      signal.addEventListener('abort', () => cancelled.resolve(), {once: true});
      held.resolve();
      return Promise.race([gate.promise, untilAborted(signal)]);
    }
    if (mode === 'account' && n === 4) row.status = 403;
  }, {
    bytes: content, index: true, video: state, clock: {...timings(), now: () => now}, date: {now: () => epoch + now},
    onStream: (_, stop) => { cancel = stop; },
    setTimer(fn, ms) {
      if (ms < 8000 || ms > 16000) return setTimeout(fn, ms);
      timers.set(fn, ms);
      return fn;
    },
    clearTimer(id) { if (!timers.delete(id)) clearTimeout(id); },
  });
  const session = await open(signed, 'mp4', logout.signal, {onFailure: code => failures.push(code)});
  const result = read(session, 'bytes=' + start + '-');
  await Promise.race([held.promise, result.then(() => assert.fail(mode))]);
  const third = requests[2].init;
  assert.equal(third.headers.Range, 'bytes=' + split + '-' + (content.length - 1), mode);
  assert.equal(third.headers['X-Violet-Window'], undefined);
  function tick(ms) {
    assert.deepEqual([...timers.values()], [ms], mode);
    const [timer] = timers.keys();
    timers.delete(timer);
    now += ms;
    state.currentTime += ms / 1000 * state.playbackRate;
    timer();
  }
  if (mode === 'short') epoch = 4102444788000;
  if (mode === 'paused') state.paused = true;
  if (mode === 'seeking') state.seeking = true;
  tick(8000);
  if (!['gap', 'paused', 'seeking', 'short', 'weak'].includes(mode)) {
    const extra = mode === 'faster' ? 11500 : 16000;
    assert(!third.signal.aborted, mode);
    assert.deepEqual([...timers.values()], [extra], mode);
    assert.equal(requests.length, 3);
    assert(session.stats().cachedBlocks > 0);
    if (mode === 'pause-later') state.paused = true;
    if (mode === 'expired') epoch = 4102444800000;
    if (mode === 'account') {
      const other = signed.replace('viewer', 'guest').replace('a%2Fb', 'renewed');
      const denied = [];
      assert.equal(await open(other, 'mp4', undefined, {onFailure: x => denied.push(x)}), null);
      assert.deepEqual(denied, ['denied']);
      assert.equal(requests[3].url, other);
      assert(!third.signal.aborted);
    }
    if (mode === 'seek-later') {
      state.seeking = true;
      cancel();
      assert.equal((await result).end, 'cancel');
      await cancelled.promise;
      gate.resolve();
      assert.deepEqual((await read(session, 'bytes=' + 120 * block + '-')).body, content.subarray(120 * block));
      // A reconnect racing the previous stream's removal can still
      // require a one-byte membership check. Never duplicate the body.
      const next = 'bytes=' + 120 * block + '-';
      const ranges = requests.slice(3).map(r => r.init.headers.Range);
      if (ranges.length === 2) assert.equal(ranges.shift(), next + 120 * block);
      assert.deepEqual(ranges, [next + (content.length - 1)]);
      assert.deepEqual(failures, []);
      assert.equal(timers.size, 0);
      return;
    }
    if (mode === 'logout') logout.abort();
    else if (mode === 'silent') tick(extra);
    else {
      now += 10000;
      gate.resolve();
      if (mode === 'body') {
        await new Promise(resolve => setImmediate(resolve));
        tick(8000);
      }
    }
  }
  const response = await result;
  assert.equal(requests.length, mode === 'account' ? 4 : 3, mode);
  assert.equal(timers.size, 0, mode);
  if (['late', 'faster', 'pause-later', 'account'].includes(mode)) {
    assert.deepEqual(failures, [], mode);
    assert.equal(response.end, 'end');
    assert(response.body.equals(content.subarray(start)), mode);
  } else {
    assert.equal(response.end, 'error', mode);
    assert.equal(session.stats().cachedBlocks, 0);
    const code = {revoked: 'denied', changed: 'invalid-range', modified: 'invalid-range',
      expired: 'expired', busy: 'busy'}[mode] || 'range-timeout';
    assert.deepEqual(failures, mode === 'logout' ? [] : [code], mode);
    assert(response.body.equals(content.subarray(start, split)), mode);
  }
}

for (const mode of ['late', 'faster', 'silent', 'body', 'gap', 'paused', 'seeking', 'short',
  'pause-later', 'seek-later', 'logout', 'revoked', 'expired', 'weak', 'changed', 'modified', 'busy', 'account']) {
  test('buffered H2 MP4 playback keeps at most one pending full range ' + mode, t => bufferedWindow(t, mode));
}
