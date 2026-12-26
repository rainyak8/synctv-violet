'use strict';

// Keep the native demuxer, decoder, captions and clock. Only the file reader
// changes. The worker receives an opaque per-tab handle, never a signed URL.
(() => {
  const BLOCK = 32 * 1024;
  const MiB = 1024 * 1024;
  const MIME = new Map([
    ['mp4', 'video/mp4'], ['m4v', 'video/mp4'], ['mov', 'video/quicktime'],
    ['webm', 'video/webm'], ['mkv', 'video/x-matroska'],
  ]);
  const sessions = new Map();
  const worker = navigator.serviceWorker;
  const cooling = new Map();
  let last = {mode: 'native', reason: 'idle'};
  class ProxyBusy extends Error {}

  function supported(controller) {
    return new Promise(resolve => {
      const {port1, port2} = new MessageChannel();
      function finish(ok) {
        clearTimeout(timer);
        port1.close();
        resolve(ok);
      }
      const timer = setTimeout(() => finish(false), 250);
      port1.onmessage = e => finish(e.data === 'violet-reader-v1');
      try { controller.postMessage({type: 'violet-reader-check'}, [port2]); }
      catch { finish(false); }
    });
  }

  function allowed(url) {
    if (url.hash || url.username || url.password) return false;
    if (url.origin === location.origin &&
        /^\/api\/playback-providers\/[\w~-]+\/alist\/[\w~-]+\/files\/direct\/0$/.test(url.pathname) &&
        /^\?sig=[\w.%~-]+&uid=[\w.%~-]+&exp=\d{1,16}$/.test(url.search)) return true;
    return url.protocol === 'https:' && !url.port &&
      /^(?:[a-z0-9-]+\.)+baidupcs\.com$/.test(url.hostname) &&
      url.pathname.startsWith('/file/') && ![...url.searchParams.keys()].some(
        key => /^(access_token|refresh_token|cookie|bduss)$/i.test(key));
  }

  function bounds(header, size) {
    if (header == null) return [0, size];
    const m = /^bytes=(\d*)-(\d*)$/i.exec(header);
    if (!m || (!m[1] && !m[2])) return;
    const a = Number(m[1]), b = Number(m[2]);
    if (!Number.isSafeInteger(a) || !Number.isSafeInteger(b)) return;
    if (!m[1]) return b ? [Math.max(0, size - b), size] : undefined;
    if (a >= size || (m[2] && b < a)) return;
    return [a, m[2] ? Math.min(b + 1, size) : size];
  }

  class Reader {
    constructor(source, format, video) {
      this.source = source;
      this.video = video;
      this.mime = MIME.get(format);
      this.local = source.origin === location.origin;
      // The same-origin proxy already runs two upstream windows. Splitting
      // its stream again makes the server assemble each bounded Range before
      // releasing any bytes, including the keyframe after a seek.
      this.proxyStream = this.local && (format === 'mp4' || format === 'm4v');
      this.expiry = this.local ? Number(source.searchParams.get('exp')) * 1000 : 0;
      this.id = Array.from(crypto.getRandomValues(new Uint8Array(16)),
        n => n.toString(16).padStart(2, '0')).join('');
      this.url = location.origin + '/__violet_stream__/' + this.id;
      this.cache = new Map();
      this.jobs = new Set();
      this.streams = new Set();
      this.cap = (navigator.deviceMemory <= 4 ? 12 : 32) * MiB / BLOCK;
      this.size = 0;
      this.rate = 0;
      this.solo = 0;
      this.parallel = 'testing';
      this.metrics = {requests: 0, bytes: 0, delivered: 0, reused: 0, cancelled: 0, peak: 0};
      this.advance();
    }

    stats() {
      return {mode: this.closed ? 'closed' : 'ranges', ...this.metrics,
        parallel: this.parallel, cachedBlocks: this.cache.size, bytesPerSecond: Math.round(this.rate)};
    }

    advance() {
      this.notify?.();
      this.changed = new Promise(resolve => { this.notify = resolve; });
    }

    dispose(reason) {
      if (this.closed) return;
      this.closed = true;
      clearTimeout(this.idle);
      sessions.delete(this.id);
      for (const job of this.jobs) job.abort.abort();
      for (const stream of this.streams) stream.finish('error');
      this.cache.clear();
      this.advance();
      if (reason) {
        if (cooling.size >= 16) cooling.delete(cooling.keys().next().value);
        cooling.set(this.source.origin, Date.now() + 120000);
        last = {mode: 'native', reason};
      }
    }

    check() {
      if (this.closed || (this.expiry && Date.now() >= this.expiry)) throw Error('expired');
    }

    // A simple single Range works without custom provider headers. An opaque
    // response, a redirect or an inaccessible Content-Range is not sufficient.
    async request(start, end, signal, continuous = false) {
      this.check();
      this.metrics.requests++;
      const res = await fetch(this.source.href, {
        signal, mode: 'cors', credentials: 'omit', redirect: 'error',
        referrerPolicy: 'no-referrer', cache: 'no-store',
        headers: {Range: 'bytes=' + start + '-' + (continuous ? '' : end - 1)},
      });
      const h = res.headers;
      if ([502, 503, 504].includes(res.status) && !h.has('retry-after')) {
        res.body?.cancel().catch(() => {});
        throw new ProxyBusy();
      }
      const match = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(h.get('content-range') || '');
      const total = Number(match?.[3]);
      const validator = h.get('etag') || h.get('last-modified') || '';
      const stop = continuous ? total : Math.min(end, total);
      if (res.status !== 206 || !match || !res.body ||
          !Number.isSafeInteger(total) || total <= start ||
          +match[1] !== start || +match[2] !== stop - 1 ||
          (h.has('content-length') && +h.get('content-length') !== stop - start) ||
          (h.has('content-encoding') && h.get('content-encoding') !== 'identity') ||
          (this.size && (this.size !== total || this.validator !== validator))) {
        res.body?.cancel().catch(() => {});
        throw Error('range');
      }
      this.size = total;
      this.validator = validator;
      return res.body.getReader();
    }

    // Distinguish a per-connection limit from a shared bottleneck. Measure
    // body throughput after the first packet so RTT is not counted twice.
    sample(job) {
      const now = performance.now();
      job.firstPacket ??= now;
      if (this.parallel !== 'testing') return;
      const live = [...this.jobs].filter(j => j.firstPacket && !j.abort.signal.aborted);
      const bytes = this.metrics.bytes;
      if (live.length === 1) {
        this.pair = null;
        this.single ??= {now, bytes};
        const elapsed = now - this.single.now;
        if (elapsed >= 150) this.solo = 1000 * (bytes - this.single.bytes) / elapsed;
        return;
      }
      this.single = null;
      if (!this.solo) return;
      this.pair ??= {now, bytes};
      const elapsed = now - this.pair.now;
      if (elapsed < 200) return;
      const combined = 1000 * (bytes - this.pair.bytes) / elapsed;
      this.parallel = combined > this.solo * 1.3 ? 'beneficial' : 'shared';
      if (this.parallel === 'shared') {
        // Keep an open-ended proxy response that is already feeding the
        // playhead instead of closing it at the next window boundary.
        for (const active of live) {
          if (active.prefix && [...this.streams].some(s =>
            s.index <= active.first && active.first - s.index <= 8)) {
            active.continuous = true;
            active.limit = Math.ceil(this.size / BLOCK);
          }
        }
        this.trim();
      }
    }

    // Windows are split as data arrives. Deliver a complete 32 KiB block
    // without waiting for the rest of the window. Never cache a partial block.
    async start(first, limit, {probe = false, continuous = false, opening = false, primary} = {}) {
      const job = {first, limit, continuous, abort: new AbortController()};
      this.jobs.add(job);
      this.metrics.peak = Math.max(this.metrics.peak, this.jobs.size);
      let timeout;
      const deadline = ms => {
        clearTimeout(timeout);
        timeout = setTimeout(() => { job.timeout = true; job.abort.abort(); }, ms);
      };
      const began = performance.now();
      let count = 0;
      try {
        deadline(probe ? 1600 : 8000);
        // A bounded request makes the Rust proxy assemble every slice before
        // returning headers. During startup allow it to stream, then stop
        // at the planned boundary if the demuxer hasn't already moved on.
        job.prefix = this.local && (probe || opening);
        const input = await this.request(first * BLOCK, limit * BLOCK, job.abort.signal, continuous || job.prefix);
        let length = Math.min(this.size, limit * BLOCK) - first * BLOCK;
        let block = new Uint8Array(Math.min(BLOCK, length));
        let used = 0;
        while (true) {
          // For a shared bottleneck keep one ordinary bytes=N- connection.
          // Stop pulling once it leads the browser by 256 KiB; a far seek
          // releases the old reader instead of streaming the skipped part.
          if (job.continuous) {
            clearTimeout(timeout);
            while (!job.abort.signal.aborted && ![...this.streams].some(s =>
              job.first <= s.index + 8 && s.index <= job.first + 8)) {
              // Downstream backpressure is not a slow network sample.
              if (this.proxyStream) this.single = null;
              await this.changed;
            }
            if (job.abort.signal.aborted) return;
          }
          deadline(probe && !count ? 1600 : 8000);
          const {done, value: packet} = await input.read();
          if (this.closed || job.abort.signal.aborted) return;
          if (done) break;
          this.metrics.bytes += packet.length;
          this.sample(job);
          if (job.abort.signal.aborted) return;
          // A proxy can hold bounded reads until every slice is ready.
          // If the helper proved no gain before the split, keep the live pipe.
          if (job.trial && this.parallel === 'testing' &&
              count + packet.length >= (job.limit - first) * BLOCK) {
            this.parallel = 'shared';
            job.continuous = true;
            job.limit = Math.ceil(this.size / BLOCK);
            this.trim();
          }
          if (job.continuous || job.prefix) {
            length = Math.min(this.size, job.limit * BLOCK) - first * BLOCK;
          }
          const prefix = job.prefix && !job.continuous;
          const value = prefix ? packet.subarray(0, length - count) : packet;
          if (value.length + count > length) throw Error('oversize');
          for (let offset = 0; offset < value.length;) {
            const n = Math.min(block.length - used, value.length - offset);
            block.set(value.subarray(offset, offset + n), used);
            used += n;
            count += n;
            offset += n;
            if (used === block.length) {
              this.cache.set(job.first++, block);
              if (this.cache.size > this.cap) this.cache.delete(this.cache.keys().next().value);
              this.advance();
              block = new Uint8Array(Math.min(BLOCK, length - count));
              used = 0;
            }
          }
          if (prefix && count === length) {
            await input.cancel().catch(() => {});
            break;
          }
        }
        if (count !== length) throw Error('truncated');
        const rate = count * 1000 / Math.max(1, performance.now() - began);
        this.rate = this.rate ? this.rate * 0.65 + rate * 0.35 : rate;
      } catch (error) {
        if (!job.abort.signal.aborted || job.timeout) {
          job.abort.abort();
          // The helper is speculative. If the proxy is busy before it sends
          // any bytes, keep the already authorized response feeding playback.
          // A denial, invalid validator or malformed range must still fail.
          if (error instanceof ProxyBusy && primary && this.jobs.has(primary) &&
              !primary.abort.signal.aborted && this.parallel === 'testing') {
            this.parallel = 'shared';
            primary.continuous = true;
            primary.limit = Math.ceil(this.size / BLOCK);
            return;
          }
          this.dispose(probe ? 'probe-unavailable' : 'range-failed');
        }
      } finally {
        clearTimeout(timeout);
        this.jobs.delete(job);
        if (job.trial && this.parallel === 'testing') this.split = false;
        this.pair = this.single = null;
        this.advance();
      }
    }

    runway() {
      const {currentTime, buffered} = this.video;
      for (let i = 0; i < buffered.length; i++) {
        if (buffered.start(i) <= currentTime && currentTime < buffered.end(i)) {
          return buffered.end(i) - currentTime;
        }
      }
      return 0;
    }

    // Bias short, cold seeks toward the requested keyframe. Use a second
    // reader for low runway or slow transfers; release it as the buffer fills.
    plan(cursor, end, cold) {
      const {duration, playbackRate, seeking, paused, readyState} = this.video;
      const demand = duration > 0 ? this.size / duration * (playbackRate || 1) : 0;
      if (this.proxyStream && end === this.size && (!this.split || this.parallel === 'shared')) {
        const wanted = Math.floor(cursor / BLOCK);
        const stop = Math.ceil(end / BLOCK);
        // Reuse the open probe as soon as the demuxer accepts this resource.
        // A different offset (tail index or seek) starts at its own block.
        for (const job of this.jobs) {
          if (job.abort.signal.aborted || !job.prefix || job.continuous) continue;
          if (job.first >= wanted && job.first <= wanted + 8) {
            job.continuous = true;
            job.limit = stop;
          }
        }
        if (this.cache.has(wanted)) return;
        const feeding = [...this.jobs].find(job => !job.abort.signal.aborted &&
          job.first <= wanted && wanted - job.first <= 8 && wanted < job.limit);
        if (!feeding) {
          if (this.jobs.size < 2) void this.start(wanted, stop, {continuous: true});
          return;
        }
        // Only test a second lane when a sustained single transfer cannot
        // cover playback. Retain the current response through the next
        // window, then let the same throughput comparison decide as below.
        if (!feeding.continuous || this.jobs.size !== 1 || this.parallel !== 'testing' ||
            !this.single || performance.now() - this.single.now < 800 ||
            seeking || paused || readyState < 2 || stop - wanted < 32 ||
            !(this.solo > 0 && this.solo < 0.92 * demand) || this.runway() >= 3) return;
        feeding.continuous = false;
        feeding.prefix = true;
        feeding.trial = true;
        feeding.limit = wanted + 8;
        this.split = true;
        this.rate = this.solo;
      }
      const runway = this.runway();
      // Don't spend a second connection before the demuxer has read the
      // index. It often switches from the head to the tail immediately.
      const initial = !this.video.readyState ||
        (this.video.played?.length === 0 && this.video.readyState < 2);
      const parallel = !initial && this.parallel !== 'shared' &&
        (runway < 3 || (runway < 12 && this.rate < 1.2 * demand));
      const lanes = parallel ? 2 : 1;
      // Amortize request/authorization latency once two proxy transfers
      // have proved faster and we can play through a window's download.
      const bufferedPair = this.proxyStream && this.parallel === 'beneficial' &&
        runway * this.rate >= MiB * (playbackRate || 1);
      const width = this.rate > 2 * MiB ? 64 :
        this.parallel === 'shared' || this.rate > MiB / 2 || bufferedPair ? 32 : 16;
      const stop = Math.ceil(end / BLOCK);
      const available = i => this.cache.has(i) ||
        [...this.jobs].some(job => job.first <= i && i < job.limit);
      const wanted = Math.floor(cursor / BLOCK);
      if (this.parallel === 'shared' && end === this.size && !this.jobs.size &&
          !this.cache.has(wanted)) {
        void this.start(wanted, stop, {continuous: true});
        return;
      }
      let i = wanted;
      const horizon = Math.min(stop, i + width * lanes);
      while (this.jobs.size < lanes && i < horizon) {
        while (i < horizon && available(i)) i++;
        if (i === horizon) break;
        const first = i++;
        // Give a parallel seek a short leading request, followed by an
        // independent, non-overlapping window for the next frames.
        const span = cold && wanted === first && parallel ? 8 : width;
        while (i < stop && i - first < span && !available(i)) i++;
        const primary = [...this.jobs].find(j => j.trial && j.limit === first);
        void this.start(first, i, {opening: initial && cold && end === this.size, primary});
      }
    }

    async connect(data, port) {
      const span = bounds(data.range, this.size);
      if (!span) {
        port.postMessage({type: 'meta', status: 416,
          headers: {'Content-Range': 'bytes */' + this.size, 'Cache-Control': 'no-store'}});
        port.postMessage({type: 'end'});
        port.close();
        return;
      }
      let [cursor, end] = span;
      const headers = {'Content-Type': this.mime, 'Accept-Ranges': 'bytes',
        'Content-Length': String(end - cursor), 'Cache-Control': 'no-store'};
      if (data.range) headers['Content-Range'] = 'bytes ' + cursor + '-' + (end - 1) + '/' + this.size;
      const before = new Set(this.cache.keys());
      let pulling = false, ready = false, wanted = false;
      const stream = {index: Math.floor(cursor / BLOCK), finish: type => {
        if (!this.streams.delete(stream)) return;
        if (type) port.postMessage({type});
        port.close();
        if (!this.closed) this.trim();
      }};
      const pull = async () => {
        if (!ready || !wanted || pulling || !this.streams.has(stream)) return;
        wanted = false;
        pulling = true;
        try {
          const index = Math.floor(cursor / BLOCK);
          while (this.streams.has(stream)) {
            this.check();
            this.plan(cursor, end, cursor === span[0]);
            const block = this.cache.get(index);
            if (!block) { await this.changed; continue; }
            const offset = cursor % BLOCK;
            const bytes = block.slice(offset, Math.min(block.length, offset + end - cursor));
            this.cache.delete(index);
            this.cache.set(index, block);
            cursor += bytes.length;
            stream.index = Math.floor(cursor / BLOCK);
            if (this.proxyStream || this.parallel === 'shared') this.advance();
            this.metrics.delivered += bytes.length;
            if (before.has(index)) this.metrics.reused += bytes.length;
            port.postMessage({type: 'chunk', bytes: bytes.buffer}, [bytes.buffer]);
            if (cursor === end) stream.finish('end');
            break;
          }
        } catch { stream.finish('error'); }
        finally { pulling = false; }
      };
      clearTimeout(this.idle);
      this.streams.add(stream);
      const covered = [...this.jobs].some(job =>
        job.first <= stream.index && stream.index < job.limit &&
        (!job.continuous || stream.index - job.first <= 8));
      if (!covered && !before.has(stream.index)) this.trim();
      port.onmessage = e => {
        if (e.data.type === 'cancel') stream.finish();
        if (e.data.type === 'pull') { wanted = true; void pull(); }
      };
      try {
        this.check();
        // The proxy checks room membership on each new HTTP request. Even
        // a rewind entirely in memory must first pass that check.
        if (this.local && this.used && (covered || before.has(stream.index) || data.method === 'HEAD')) {
          const auth = await this.request(cursor, cursor + 1, AbortSignal.timeout(4000));
          await auth.cancel();
          if (!this.streams.has(stream)) return;
        }
        this.used = true;
        port.postMessage({type: 'meta', status: data.range ? 206 : 200, headers});
        if (data.method === 'HEAD') { stream.finish('end'); return; }
        ready = true;
        await pull();
      } catch { stream.finish('error'); }
    }

    trim() {
      for (const job of this.jobs) {
        if (job.abort.signal.aborted || [...this.streams].some(s =>
          job.continuous ? Math.abs(job.first - s.index) <= 8 :
            job.first <= s.index && s.index < job.limit)) continue;
        job.abort.abort();
        this.metrics.cancelled++;
      }
      this.advance();
      if (!this.streams.size) this.idle = setTimeout(() => this.cache.clear(), 60000);
    }
  }

  worker?.addEventListener('message', e => {
    if (e.data?.type !== 'violet-reader-fetch' || !e.ports[0]) return;
    const session = sessions.get(e.data.id);
    if (!session || e.source !== worker.controller) {
      e.ports[0].postMessage({type: 'error', status: 410});
      e.ports[0].close();
      return;
    }
    void session.connect(e.data, e.ports[0]);
  });

  window.VioletReader = Object.freeze({
    status: () => [...sessions.values()].at(-1)?.stats() || {...last},
    async open(value, format, video, signal) {
      let reader;
      try {
        const source = new URL(value);
        if (!worker?.controller || !MIME.has(format) || !allowed(source) ||
            navigator.connection?.saveData || (cooling.get(source.origin) || 0) > Date.now() ||
            !(await supported(worker.controller)) || signal?.aborted) return null;
        reader = new Reader(source, format, video);
        signal?.addEventListener('abort', () => reader.dispose(), {once: true});
        void reader.start(0, 16, {probe: true});
        while (!reader.closed && !reader.cache.has(0)) await reader.changed;
        if (reader.closed) return null;
        sessions.set(reader.id, reader);
        return Object.freeze({url: reader.url, stats: () => reader.stats(),
          dispose: () => reader.dispose(), failed: () => reader.dispose('playback-error')});
      } catch {
        reader?.dispose('unavailable');
        return null;
      }
    },
  });
})();
