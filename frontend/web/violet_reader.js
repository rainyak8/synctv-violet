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
  // Only codes created here may cross into the player. Browser exceptions
  // and upstream responses may contain a signed URL.
  class ReaderError extends Error {}
  class ProxyBusy extends ReaderError {}

  function reason(error) {
    return error instanceof ReaderError ? error.message : 'network';
  }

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

  // Recognize only a conventional front index (ftyp, then moov). A tail
  // index, extended size or unfamiliar layout stays with the native demuxer.
  function frontIndex(block, size) {
    if (block.length !== BLOCK) return 0;
    const view = new DataView(block.buffer, block.byteOffset, block.length);
    const offset = view.getUint32(0);
    if (offset < 16 || offset > 4096 || view.getUint32(4) !== 0x66747970 ||
        view.getUint32(offset + 4) !== 0x6d6f6f76) return 0;
    const end = offset + view.getUint32(offset);
    return end >= MiB && end <= 8 * MiB && end < size ? Math.ceil(end / BLOCK) : 0;
  }

  // Undo the byte-wise differences and four columns of one index block.
  // Each block resets independently, including the first samples after moov.
  function restoreIndexBlock(input) {
    const block = new Uint8Array(BLOCK);
    for (let lane = 0; lane < 4; ++lane) {
      let value = 0, column = lane * (BLOCK / 4);
      for (let i = lane; i < BLOCK; i += 4) {
        value = (value + input[column++]) & 255;
        block[i] = value;
      }
    }
    return block;
  }

  // A reference may be unaligned or straddle two earlier 32 KiB blocks.
  // These views belong only to this response and reuse its decoded bytes.
  function indexWord(views, at) {
    const offset = at % BLOCK;
    if (offset <= BLOCK - 4) return views[Math.floor(at / BLOCK)].getUint32(offset);
    let word = 0;
    for (let i = at; i < at + 4; i++) {
      word = word * 256 + views[Math.floor(i / BLOCK)].getUint8(i % BLOCK);
    }
    return word;
  }

  function restoreReferencedBlock(record, views) {
    const header = new DataView(record.buffer, record.byteOffset, 12);
    const from = header.getUint16(0), count = header.getUint16(2);
    const ref = header.getUint32(4), rel = header.getUint32(8);
    const stop = views.length * BLOCK, bytes = count * 4;
    const invalid = count
      ? from < 4 || from + bytes > BLOCK || !ref || ref + bytes > stop || (rel && rel + bytes > stop)
      : from || ref || rel;
    if (invalid) throw new ReaderError('invalid-range');
    const block = restoreIndexBlock(record.subarray(12));
    const view = new DataView(block.buffer);
    for (let i = 0; i < bytes; i += 4) {
      const at = from + i;
      const prior = rel ? indexWord(views, rel + i) : view.getUint32(at - 4);
      view.setUint32(at, view.getUint32(at) + indexWord(views, ref + i) + prior);
    }
    views.push(view);
    return block;
  }

  // The worker can hide the navigation protocol. Prefer a recent, completed
  // request to our API. Do not infer a transport from a provider or a cache hit.
  function sameOriginH2() {
    const resources = performance.getEntriesByType?.('resource') || [];
    for (let i = resources.length - 1; i >= 0; --i) {
      const entry = resources[i];
      if (entry.nextHopProtocol && entry.transferSize !== 0 && entry.name.startsWith(location.origin + '/api/')) {
        return entry.nextHopProtocol === 'h2';
      }
    }
    const protocol = performance.getEntriesByType?.('navigation')?.[0]?.nextHopProtocol;
    return protocol ? protocol === 'h2' : null;
  }

  class Reader {
    constructor(source, format, video, report, key) {
      this.key = key;
      this.report = report;
      this.source = source;
      this.video = video;
      this.mime = MIME.get(format);
      this.local = source.origin === location.origin;
      // The same-origin proxy already runs two upstream windows. Splitting
      // its stream again makes the server assemble each bounded Range before
      // releasing any bytes, including the keyframe after a seek.
      this.proxyStream = this.local && (format === 'mp4' || format === 'm4v');
      this.h2 = this.proxyStream && sameOriginH2();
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
      this.parallel = this.h2 ? 'shared' : 'testing';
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

    fail(code, mode = 'range-failed') {
      // A failure callback may synchronously abort or replace this reader.
      // Revoke the handle and remember the reason before notifying it.
      this.dispose(mode, code);
      this.report(code);
    }

    dispose(reason, code) {
      if (this.closed) return;
      this.closed = true;
      this.detach?.();
      this.detach = null;
      clearTimeout(this.idle);
      sessions.delete(this.id);
      for (const job of this.jobs) job.abort.abort();
      for (const stream of this.streams) stream.finish('error');
      this.cache.clear();
      this.advance();
      if (reason) {
        if (cooling.size >= 16) cooling.delete(cooling.keys().next().value);
        const stop = ['denied', 'expired', 'busy'].includes(code) ||
          (this.local && code === 'invalid-range');
        const delay = stop ? Math.max(5000, this.retryAfter || 0) : 120000;
        cooling.set(this.key, {until: Date.now() + delay, code: stop ? code : 'cooldown'});
        last = {mode: stop ? 'closed' : 'native', reason};
      }
    }

    check() {
      if (this.closed || (this.expiry && Date.now() >= this.expiry)) throw new ReaderError('expired');
    }

    waitForPlayback(job) {
      const video = this.video, signal = job.abort.signal;
      return new Promise((resolve, reject) => {
        let settle;
        const done = () => {
          job.wake = null;
          clearTimeout(settle);
          clearTimeout(expiry);
          video.removeEventListener('play', activate);
          video.removeEventListener('seeking', activate);
          signal.removeEventListener('abort', wake);
        };
        const wake = () => { done(); resolve(); };
        const activate = () => {
          // A queued event may arrive after playback has paused again.
          if (!video.seeking && video.paused && Date.now() < this.expiry) return;
          if (!video.seeking || Date.now() >= this.expiry) return wake();
          // A distant seek cancels this stream shortly after seeking.
          // A seek within the native buffer can finish by itself.
          clearTimeout(settle);
          settle = setTimeout(() => {
            if (!video.paused || video.seeking || Date.now() >= this.expiry) wake();
          }, 32);
        };
        // The timer only releases a stale consumer. It never starts a GET.
        const expiry = setTimeout(() => {
          done();
          reject(new ReaderError(Date.now() >= this.expiry ? 'expired' : 'range-timeout'));
        }, Math.min(0x7fffffff, this.expiry - Date.now()));
        job.wake = wake;
        video.addEventListener('play', activate);
        video.addEventListener('seeking', activate);
        signal.addEventListener('abort', wake);
        if (signal.aborted) wake();
      });
    }

    // A simple single Range works without custom provider headers. An opaque
    // response, a redirect or an inaccessible Content-Range is not sufficient.
    async request(start, end, signal, continuous = false, indexJob = null, windowed = false) {
      this.check();
      this.metrics.requests++;
      const res = await fetch(this.source.href, {
        signal, mode: 'cors', credentials: 'omit', redirect: 'error',
        referrerPolicy: 'no-referrer', cache: 'no-store',
        headers: {
          Range: 'bytes=' + start + '-' + (continuous ? '' : end - 1),
          ...(indexJob && {'X-Violet-Index': 'gzip-delta4', 'X-Violet-Index-Blocks': 'refs-v1'}),
          ...(windowed && {'X-Violet-Window': 'stream'}),
        },
      });
      const h = res.headers;
      if ([429, 502, 503, 504].includes(res.status) && h.has('retry-after')) {
        const value = h.get('retry-after');
        const ms = /^\d+$/.test(value) ? Number(value) * 1000 : Date.parse(value) - Date.now();
        if (ms > 0) this.retryAfter = Math.min(ms, 120000);
      }
      if ([502, 503, 504].includes(res.status) && !h.has('retry-after')) {
        res.body?.cancel().catch(() => {});
        throw new ProxyBusy('busy');
      }
      // Only an explicitly requested, signed same-origin index can replace
      // the open probe. Other servers keep returning their ordinary 206.
      if (indexJob && res.status === 200 && h.get('content-type') === 'application/gzip') {
        const range = /^bytes 0-(\d+)\/(\d+)$/.exec(h.get('x-violet-index-range') || '');
        const stop = Number(range?.[1]) + 1, total = Number(range?.[2]);
        const validator = h.get('x-violet-index-validator');
        const stamp = h.get('x-violet-index-stamp');
        const modified = h.get('x-violet-index-last-modified');
        // Older servers return only the selected validator. New indexes
        // distinguish an absent ETag from one that happens to match the date.
        const validStamp = stamp === 'etag-v1' ? modified !== '' :
          stamp === 'last-modified-v1' ? modified === validator : stamp === null && modified === null;
        const filter = h.get('x-violet-index-filter');
        const refs = filter === 'delta4-refs-v1' && !!stamp;
        if (!res.body || !validator || !validStamp || (filter !== 'delta4' && !refs) ||
            h.has('content-range') || h.has('content-encoding') ||
            !Number.isSafeInteger(total) || stop >= total || stop < 12 * BLOCK ||
            stop > 4 * MiB || stop % BLOCK !== 0) {
          res.body?.cancel().catch(() => {});
          throw new ReaderError('invalid-range');
        }
        this.size = total;
        this.validator = validator;
        if (stamp) this.revision = {etag: stamp === 'etag-v1' ? validator : null, modified};
        indexJob.limit = stop / BLOCK;
        indexJob.index = true;
        indexJob.delta4 = true;
        indexJob.refs = refs;
        indexJob.prefix = false;
        this.metrics.indexBytes = stop;
        return res.body.pipeThrough(new DecompressionStream('gzip')).getReader();
      }
      const match = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(h.get('content-range') || '');
      const total = Number(match?.[3]);
      const etag = h.get('etag'), modified = h.get('last-modified');
      const validator = etag || modified || '';
      const stop = continuous ? total : Math.min(end, total);
      if (res.status !== 206 || !match || !res.body ||
          !Number.isSafeInteger(total) || total <= start ||
          +match[1] !== start || +match[2] !== stop - 1 ||
          (h.has('content-length') && +h.get('content-length') !== stop - start) ||
          (h.has('content-encoding') && h.get('content-encoding') !== 'identity') ||
          (this.size && (this.size !== total || this.validator !== validator)) ||
          (this.revision && (this.revision.etag !== etag || this.revision.modified !== modified))) {
        res.body?.cancel().catch(() => {});
        if ([401, 403, 410].includes(res.status)) throw new ReaderError('denied');
        if ([429, 502, 503, 504].includes(res.status)) throw new ReaderError('busy');
        if (res.status === 206 && !h.has('content-range')) throw new ReaderError('range-hidden');
        throw new ReaderError('invalid-range');
      }
      this.size = total;
      this.validator = validator;
      // A provider can reuse an ETag for a replacement of the same size.
      // Pin both proxy headers on the first 206, including after a legacy index.
      if (this.local) this.revision ??= {etag, modified};
      return res.body.getReader();
    }

    // Distinguish a per-connection limit from a shared bottleneck. Measure
    // body throughput after the first packet so RTT is not counted twice.
    sample(job) {
      const now = performance.now();
      job.firstPacket ??= now;
      // A proxy index handoff deliberately stops the first response early.
      // Only the two full, bounded CDN reads are useful as a speed sample.
      if (this.parallel !== 'testing' || (job.index && this.local)) return;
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
      if (this.parallel === 'shared' && !job.index) {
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
    async start(first, limit, options = {}) {
      const {probe, continuous, opening, rescue, primary, index} = options;
      const job = {first, start: first, limit, continuous, index, abort: new AbortController(), began: performance.now()};
      this.jobs.add(job);
      this.metrics.peak = Math.max(this.metrics.peak, this.jobs.size);
      let timeout, early, input;
      // A previously productive, versioned H2 stream can afford one
      // ordinary Range retry. Leave probes, speculative work, first opens
      // and transfers without a pinned ETag on their existing budgets.
      const needsWindow = () => {
        const v = this.video;
        return !this.closed && !job.abort.signal.aborted && this.revision?.etag &&
          this.windowWait != null && this.metrics.delivered > this.metrics.indexBytes &&
          (v.seeking || !v.paused) && !v.ended && !v.error && v.readyState > 0 && v.readyState < 3 &&
          this.streams.size === 1 && this.streams.values().next().value.index === job.first &&
          this.expiry > Date.now() + 8000;
      };
      const deadline = (ms, waitingFor) => {
        clearTimeout(timeout);
        clearTimeout(early);
        // Play can precede this timeout while the last few buffered frames
        // still make readyState look healthy.
        const pausedAtRead = waitingFor === 'body' && this.video.paused;
        // If a later window has already arrived but the demuxer is stuck
        // on this one, check halfway through the usual body timeout. Every
        // packet, even a partial block on a slow 206, resets both timers.
        if (waitingFor === 'body' && job.first > first && job.first < limit &&
            this.video.seeking && this.windowWait != null) {
          early = setTimeout(() => {
            if (!this.video.seeking || !this.cache.has(limit) || !needsWindow()) return;
            clearTimeout(timeout);
            this.metrics.cancelled++;
            input.cancel().catch(() => {});
          }, ms / 2);
        }
        timeout = setTimeout(() => {
          // A cold seek or the next H2 window can queue behind a slow fill.
          // Keep the same request for one more interval only if the demuxer
          // needs that exact offset.
          const v = this.video;
          const stalled = !v.paused && !v.ended &&
            !v.error && v.readyState > 0 && v.readyState < 3;
          // A large bounded H2 read can be waiting for the proxy to
          // assemble the whole range while native playback is healthy.
          // Keep that same GET once, for less than the contiguous runway.
          // No retry or change to the response body timeout.
          if (waitingFor === 'buffered' && !job.headers && !job.abort.signal.aborted &&
              this.jobs.size === 1 && this.streams.size === 1 && this.streams.has(consumer) &&
              consumer.index === first && !v.paused && !v.seeking && !v.error && !v.ended &&
              v.readyState >= 3 && v.playbackRate > 0) {
            const extra = Math.min(16000, Math.floor(1000 * this.runway() / v.playbackRate) - 500);
            if (extra >= 1000 && this.expiry > Date.now() + extra) {
              deadline(extra);
              return;
            }
          }
          if (((waitingFor === 'successor' && stalled) || (waitingFor === 'seek' && v.seeking)) &&
              !job.headers && !job.abort.signal.aborted && this.expiry > Date.now() + ms &&
              [...this.streams].some(s => s.index === first)) {
            // Spend the second interval on the same exact bytes through
            // an independently authorized bounded read. Never overlap it
            // with the silent request or retry a returned HTTP status.
            if (this.jobs.size === 1 && needsWindow()) {
              job.replace = this.streams.values().next().value;
              job.abort.abort();
              return;
            }
            deadline(ms);
            return;
          }
          // End a stalled, already validated window like a broken body.
          // The short-read path below can then request its missing suffix
          // once, without losing the MP4 index or retrying a speculative GET.
          const pause = (v.paused || pausedAtRead) && !v.seeking && !v.error && !v.ended &&
            v.readyState >= 3 && this.streams.size === 1;
          if (waitingFor === 'body' && (pause || stalled || (v.seeking && !v.error && !v.ended)) &&
              (job.first > first || needsWindow()) && job.first < limit && !job.abort.signal.aborted &&
              this.expiry > Date.now() + ms && [...this.streams].some(s => s.index === job.first)) {
            this.metrics.cancelled++;
            job.parked = pause && this.streams.values().next().value;
            input.cancel().catch(() => {});
            return;
          }
          job.timeout = true;
          job.abort.abort();
        }, ms);
      };
      let count = 0, record = BLOCK;
      const canRescue = this.proxyStream && !this.h2 && continuous && first > 0 && !this.retried &&
        this.jobs.size === 1 && this.video.duration > 0;
      const consumer = options.window && this.proxyStream && this.h2 && limit - first > 32 &&
        this.revision?.etag && !/^W\//i.test(this.revision.etag) && this.windowWait != null &&
        this.metrics.indexBytes > 0 && this.metrics.delivered > this.metrics.indexBytes &&
        this.jobs.size === 1 && this.streams.size === 1 && !this.video.paused && !this.video.seeking
        ? this.streams.values().next().value : null;
      try {
        if (options.seek) {
          job.target = this.video.currentTime;
          const settle = (this.resumeAt || 0) - job.began;
          this.resumeAt = 0;
          if (settle > 0) {
            // A superseded target can disappear before we submit its GET.
            // Keep it cancellable and check the grant after the wait.
            await new Promise(resolve => {
              timeout = setTimeout(resolve, settle);
              job.abort.signal.addEventListener('abort', resolve, {once: true});
            });
            if (job.abort.signal.aborted) return;
            job.began = performance.now();
          }
        }
        // Share the existing header budget between this seek and one rescue.
        const probeMs = this.h2 ? 3200 : 1600;
        // A bounded request makes the Rust proxy assemble every slice before
        // returning headers. During startup allow it to stream, then stop
        // at the planned boundary if the demuxer hasn't already moved on.
        job.prefix = this.local && (probe || opening);
        const indexJob = probe && this.proxyStream && typeof DecompressionStream === 'function'
          ? job : null;
        // Only a signed same-origin MP4 window can opt in. Never send the
        // extension on a provider request, probe, or permission check.
        let windowed = options.window && this.proxyStream && this.h2 && !!this.validator &&
          !/^W\//i.test(this.validator) && limit % 4 === 0 && limit * BLOCK <= this.size &&
          limit - first <= 32;
        const canWait = windowed && first > 0 && this.metrics.indexBytes > 0;
        if (options.window) job.pending = () => deadline(8000, canWait && 'successor');
        const waitFor = canWait ? 'seek' : consumer?.index === first && 'buffered';
        deadline(probe ? probeMs : canRescue || rescue ? 4000 : 8000, waitFor);
        input = await this.request(first * BLOCK, limit * BLOCK, job.abort.signal,
          continuous || job.prefix, indexJob, windowed);
        job.headers = true;
        const views = job.refs ? [] : null;
        if (views) record += 12;
        let length = views ? job.limit * record : Math.min(this.size, job.limit * BLOCK) - first * BLOCK;
        let block = new Uint8Array(Math.min(record, length));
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
          // On a shared H2 connection the first headers can wait behind
          // another response. Bound the whole first block, even if a
          // server sends one byte and then stops delivering the body.
          if (probe && this.h2 && count < record) {
            const left = probeMs - (performance.now() - job.began);
            if (left <= 0) throw new ReaderError('probe-timeout');
            deadline(Math.min(1600, left));
          } else {
            deadline(probe && !count ? 1600 : 8000, windowed && canWait && 'body');
          }
          let result;
          try {
            result = await input.read();
          } catch (error) {
            if (!windowed || job.abort.signal.aborted || count >= length) throw error;
            result = {done: true};
          }
          if (this.closed || job.abort.signal.aborted) return;
          const {done, value: packet} = result;
          if (done && windowed && count < length) {
            // The 206 and validator were checked before accepting any bytes.
            // Resume an interrupted body once, through a fresh ordinary Range.
            // Only complete blocks entered the cache. Discard the partial block.
            windowed = false;
            count -= used;
            used = 0;
            if (job.parked && this.video.paused && !this.video.seeking) {
              // Leave the pending consumer at the first incomplete block.
              // Closing or changing streams aborts the job without a new GET.
              input = null;
              await this.waitForPlayback(job);
              if (job.abort.signal.aborted) return;
            }
            job.parked = false;
            deadline(8000);
            input = await this.request(job.first * BLOCK, limit * BLOCK, job.abort.signal);
            continue;
          }
          if (done) break;
          if (!views) this.metrics.bytes += packet.length;
          this.sample(job);
          if (job.abort.signal.aborted) return;
          // A proxy can hold bounded reads until every slice is ready.
          // If the helper proved no gain before the split, keep the live pipe.
          if (this.parallel === 'testing' && count + packet.length >= (job.limit - first) * BLOCK &&
              (job.trial || (job.index && !primary && this.local &&
                [...this.jobs].some(j => j !== job && j.index && !j.firstPacket)))) {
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
          if (value.length + count > length) throw new ReaderError('invalid-range');
          for (let offset = 0; offset < value.length;) {
            const n = Math.min(block.length - used, value.length - offset);
            if (views) this.metrics.bytes += n - Math.min(n, Math.max(0, 12 - used));
            block.set(value.subarray(offset, offset + n), used);
            used += n;
            count += n;
            offset += n;
            if (used === block.length) {
              if (!job.first && !job.index && this.mime === 'video/mp4' && this.validator) {
                this.indexEnd = frontIndex(block, this.size);
              }
              // The next H2 window can be queued behind this response.
              // Count only completed blocks of its immediate predecessor
              // as progress, and only while still awaiting its headers.
              if (options.window) {
                for (const next of this.jobs) {
                  if (next.first === job.limit && !next.headers && !next.abort.signal.aborted) next.pending?.();
                }
              }
              if (views) block = restoreReferencedBlock(block, views);
              else if (job.delta4) block = restoreIndexBlock(block);
              this.cache.set(job.first++, block);
              if (this.cache.size > this.cap) this.cache.delete(this.cache.keys().next().value);
              this.advance();
              block = new Uint8Array(Math.min(record, length - count));
              used = 0;
            }
          }
          if (prefix && count === length) {
            await input.cancel().catch(() => {});
            break;
          }
        }
        if (count !== length) throw new ReaderError('invalid-range');
        const bytes = views ? job.limit * BLOCK : count;
        const rate = bytes * 1000 / Math.max(1, performance.now() - job.began);
        // A long seek can finish a whole window before the next one
        // starts arriving. Only its immediate successor may use that
        // spare slot. Ignore short gaps, the MP4 index and slow links.
        if (options.window) {
          this.windowWait = job.firstPacket - job.began;
          for (const next of this.jobs) {
            if (next.start !== job.limit || next.firstPacket != null) continue;
            next.previousEnd = performance.now();
            next.bestStart = Math.min(job.bestStart ?? Infinity, job.firstPacket - job.began);
            next.fastSeek = this.video.seeking && count >= 29 * BLOCK && rate > 1.5 * MiB;
          }
        }
        this.rate = this.rate ? this.rate * 0.65 + rate * 0.35 : rate;
      } catch (error) {
        if (job.replace && !this.closed) {
          if (error instanceof ReaderError) {
            this.fail(reason(error));
          } else if (this.streams.has(job.replace) && job.replace.index === first && this.jobs.size === 1) {
            this.metrics.cancelled++;
            void this.start(first, limit);
          }
          return;
        }
        if (!this.closed && (!job.abort.signal.aborted || job.timeout)) {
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
          // One stalled cold seek must not discard the decoder and force a
          // second download of the MP4 index. Retry the same offset once
          // with a bounded, independently authorized range. Never retry a
          // response, a speculative request, or a seek the worker dropped.
          if (canRescue && job.timeout && !job.headers && !this.retried && this.jobs.size === 1 &&
              [...this.streams].some(s => s.index === first)) {
            this.retried = true;
            void this.start(first, Math.min(limit, first + 8), {rescue: true});
            return;
          }
          this.fail(job.timeout ? (probe && count < record ? 'probe-timeout' : 'range-timeout') : reason(error),
            probe ? 'probe-unavailable' : 'range-failed');
        }
      } finally {
        clearTimeout(timeout);
        clearTimeout(early);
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

    // Both reads target an index that the browser is already consuming.
    // Never start a second lane for small headers or a fast response.
    readIndex(wanted) {
      const remaining = this.indexEnd - wanted;
      if (wanted < 8 || this.cache.size !== wanted || this.cache.has(wanted) || this.streams.size !== 1 ||
          remaining < 20 || !(this.solo > 0 && this.solo < remaining * BLOCK)) return false;
      // Chrome also reads the first samples immediately after the index.
      // Stop the helper within 128 KiB of it, even if the first lane stalls.
      const stop = Math.min(Math.ceil(this.size / BLOCK), this.indexEnd + 4);
      if (this.proxyStream) {
        const [primary] = this.jobs;
        if (this.jobs.size !== 1 || !primary.continuous || primary.abort.signal.aborted ||
            primary.first !== wanted || primary.firstPacket == null ||
            !this.single || performance.now() - this.single.now < 400) return false;
        const delay = this.solo * (primary.firstPacket - primary.began) / (1000 * BLOCK);
        const second = Math.min(64, Math.floor((remaining - delay) / 2));
        if (second < 12) return false;
        primary.index = primary.prefix = true;
        primary.continuous = false;
        primary.limit = this.indexEnd - second;
        void this.start(primary.limit, stop, {primary, opening: true, index: true});
      } else {
        if (this.jobs.size) return false;
        const middle = wanted + Math.min(32, Math.floor(remaining / 2));
        void this.start(wanted, middle, {index: true});
        void this.start(middle, Math.min(stop, middle + 32), {index: true});
      }
      this.indexEnd = 0;
      return true;
    }

    // Cancelling an HTTP/2 stream can't remove media already queued ahead
    // of the next seek or a clock response. Keep at most two finite ranges.
    // Start the next one early enough to cover proxy assembly and one RTT.
    readWindow(wanted, stop, reopened) {
      if (this.jobs.size >= 2) return;
      const available = i => this.cache.has(i) ||
        [...this.jobs].some(j => j.first <= i && i < j.limit);
      const [pending] = this.jobs;
      const lead = this.video.seeking && pending?.fastSeek && pending.first === wanted &&
        pending.firstPacket == null && !pending.abort.signal.aborted ? 32 : 24;
      let i = wanted;
      while (i < stop && i - wanted <= lead && available(i)) ++i;
      if (i === stop || i - wanted > lead) return;
      const runway = this.runway();
      if (i > wanted && ((this.video.paused && !this.video.seeking) || !this.video.readyState || runway >= 12 ||
          wanted * BLOCK < (this.metrics.indexBytes || 0))) return;
      // A slow in-order response can keep a speculative header
      // behind its tail for more than the 8 second stall limit.
      // Don't prefetch more than five seconds of measured progress.
      if (i > wanted) {
        const prior = [...this.jobs].find(j => j.limit === i && j.firstPacket);
        // A much later first packet right behind the previous window
        // suggests H2 queueing. Limit overlap to 512 KiB so a seek or
        // clock request can get through. Stable high RTT is not a queue.
        if (prior?.previousEnd && prior.firstPacket - prior.began >= Math.max(500, 1.5 * prior.bestStart) &&
            prior.firstPacket - prior.previousEnd <= 90 && i - prior.first > 16) return;
        if (prior) {
          const elapsed = performance.now() - prior.firstPacket;
          const received = prior.first - prior.start;
          if ((i - prior.first) * elapsed > 5000 * received) return;
          // Sharing a slow link too early makes a paused decoder cancel
          // and reopen adjacent ranges. Cover the larger of the last two
          // first-byte delays at the current body rate, capped at 384 KiB.
          if (this.video.paused && this.video.seeking && received * BLOCK * 1000 < 2 * MiB * elapsed) {
            let overlap = 12;
            if (reopened && this.windowWait != null && received > 1) {
              const wait = Math.max(this.windowWait, prior.firstPacket - prior.began);
              // The first block may have arrived with the first packet.
              overlap = Math.min(overlap, Math.max(2, Math.ceil(wait * (received - 1) / elapsed)));
            }
            if (i - prior.first > overlap) return;
          }
        }
      }
      const first = i++;
      const width = runway >= 4 && this.rate > MiB ? 64 : 32;
      // End on a 128 KiB boundary, even after an unaligned cold seek.
      const limit = Math.min(stop, first + width - first % 4);
      while (i < limit && !available(i)) ++i;
      const seek = first === wanted && this.video.paused && this.video.seeking;
      void this.start(first, i, {window: true, seek});
    }

    // Bias short, cold seeks toward the requested keyframe. Use a second
    // reader for low runway or slow transfers; release it as the buffer fills.
    plan(cursor, end, cold, reopened) {
      const {duration, playbackRate, seeking, paused, readyState} = this.video;
      // A worker-served page may only have a network timing once the
      // original index has completed or the demuxer switches to a new offset.
      if (this.h2 === null && cold && cursor > 0) {
        this.h2 = !!sameOriginH2();
        if (this.h2) this.parallel = 'shared';
      }
      const demand = duration > 0 ? this.size / duration * (playbackRate || 1) : 0;
      if (this.indexEnd && !readyState && !paused && !seeking && end === this.size &&
          this.parallel === 'testing' && this.readIndex(cursor / BLOCK)) return;
      if (this.proxyStream && end === this.size && (!this.split || this.parallel === 'shared')) {
        const wanted = Math.floor(cursor / BLOCK);
        const stop = Math.ceil(end / BLOCK);
        // Reuse the open probe as soon as the demuxer accepts this resource.
        // A different offset (tail index or seek) starts at its own block.
        for (const job of this.jobs) {
          if (job.abort.signal.aborted || !job.prefix || job.continuous || job.index) continue;
          if (job.first >= wanted && job.first <= wanted + 8) {
            job.continuous = true;
            job.limit = stop;
          }
        }
        const feeding = [...this.jobs].find(job => !job.abort.signal.aborted &&
          job.first <= wanted && wanted - job.first <= 8 && wanted < job.limit);
        if (this.h2 && !feeding?.continuous) return this.readWindow(wanted, stop, reopened);
        if (this.cache.has(wanted)) return;
        if (!feeding) {
          if (this.jobs.size < 2) void this.start(wanted, stop, {continuous: true});
          return;
        }
        // Only test a second lane when a sustained single transfer cannot
        // cover playback. Retain the current response through the next
        // window, then let the same throughput comparison decide as below.
        if (!feeding.continuous || feeding.firstPacket == null || this.jobs.size !== 1 ||
            this.parallel !== 'testing' ||
            !this.single || performance.now() - this.single.now < 800 ||
            seeking || paused || readyState < 2 || stop - wanted < 32 ||
            !(this.solo > 0 && this.solo < 0.92 * demand) || this.runway() >= 3) return;
        feeding.continuous = false;
        feeding.prefix = true;
        feeding.trial = true;
        // Leave time for the helper's first byte and the 200 ms overlap
        // sample. A fixed 256 KiB split expires too early on large files.
        const lead = this.solo * (feeding.firstPacket - feeding.began + 300) / 1000;
        feeding.limit = wanted + Math.min(24, Math.max(8, Math.ceil(lead / BLOCK)));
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
      // A paused window has released its connection. A finite Range
      // outside it can still fetch its own missing block.
      const slots = this.h2 && this.jobs.values().next().value?.wake && !available(wanted) ? 2 : lanes;
      while (this.jobs.size < slots && i < horizon) {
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
      // A paused decoder can cancel after a burst of cached blocks and
      // immediately reopen at the next byte. Tighten prefetch only on
      // that continuation. Keep the normal margin for variable latency.
      const target = this.h2 && this.video.seeking && this.video.paused &&
        data.method === 'GET' && end === this.size ? this.video.currentTime : null;
      const reopened = target != null && this.cut?.target === target && this.cut.cursor === cursor &&
        performance.now() - this.cut.at < 500;
      this.cut = null;
      let pulling = false, ready = false, wanted = false;
      const stream = {index: Math.floor(cursor / BLOCK), finish: type => {
        if (!this.streams.delete(stream)) return;
        if (!type && target != null && cursor > span[0] && this.video.currentTime === target) {
          this.cut = {target, cursor, at: performance.now()};
        }
        stream.auth?.abort();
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
          // A second consumer can reach a paused window after either a
          // membership probe or delivery of its own validated range.
          if ((stream.auth || cursor > span[0]) && !this.cache.has(index)) {
            for (const job of this.jobs) {
              if (job.parked !== stream && job.first <= index && index < job.limit) job.wake?.();
            }
          }
          while (this.streams.has(stream)) {
            this.check();
            this.plan(cursor, end, cursor === span[0], reopened);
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
        } catch (error) {
          if (this.streams.has(stream)) this.fail(reason(error));
        } finally { pulling = false; }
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
          const auth = stream.auth = new AbortController();
          // A decoder can reopen an already downloaded range while its H2
          // connection is still draining a cancelled window. Give this one
          // membership check the same budget as a cold seek. Nothing, even
          // cached metadata, may be served until it passes.
          const warm = this.h2 && this.revision?.etag &&
            this.metrics.delivered > (this.metrics.indexBytes || 0);
          const budget = warm ? 16000 : 4000;
          const timeout = setTimeout(() => auth.abort(), Math.min(budget, this.expiry - Date.now()));
          try {
            const input = await this.request(cursor, cursor + 1, auth.signal);
            await input.cancel();
            auth.signal.throwIfAborted();
            this.check();
          } finally { clearTimeout(timeout); }
          if (!this.streams.has(stream)) return;
        }
        this.used = true;
        port.postMessage({type: 'meta', status: data.range ? 206 : 200, headers});
        if (data.method === 'HEAD') { stream.finish('end'); return; }
        ready = true;
        await pull();
      } catch (error) {
        if (!this.streams.has(stream)) return;
        const failure = stream.auth?.signal.aborted ? 'range-timeout' : reason(error);
        // A session with a failed membership check must not retain
        // cached data or another transfer after its one terminal callback.
        this.fail(failure);
      }
    }

    trim() {
      for (const job of this.jobs) {
        if (job.abort.signal.aborted || [...this.streams].some(s =>
          job.continuous ? Math.abs(job.first - s.index) <= 8 :
            job.first <= s.index && s.index < job.limit)) continue;
        // A rapid change of target has just wasted a slow transfer. Coalesce
        // only the next cold paused seek, never a decoder reopening the same
        // target, a small correction or an in-memory rewind.
        if (job.target != null && this.video.paused && this.video.seeking &&
            Math.abs(job.target - this.video.currentTime) > 3 && job.firstPacket != null) {
          const now = performance.now();
          const elapsed = now - job.firstPacket;
          const bytes = (job.first - job.start) * BLOCK;
          if (now - job.began < 500 && bytes > 0 && bytes * 1000 < 2 * MiB * elapsed) {
            this.resumeAt = now + Math.min(120, elapsed * 2 / 3);
          }
        }
        job.abort.abort();
        if (!job.parked) this.metrics.cancelled++;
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
    // probeBytes affects only bounded CDN probes. onFailure receives a single
    // opaque code, including for a later terminal read, never a cancellation.
    async open(value, format, video, signal, options) {
      let reader, reported = false;
      const report = code => {
        if (reported || signal?.aborted) return;
        reported = true;
        try { options?.onFailure?.(code); } catch {}
      };
      try {
        const source = new URL(value);
        if (!worker?.controller || !MIME.has(format) || !allowed(source) || navigator.connection?.saveData) {
          report('unsupported');
          return null;
        }
        if (source.origin === location.origin && Number(source.searchParams.get('exp')) * 1000 <= Date.now()) {
          report('expired');
          return null;
        }
        // A denial belongs to one grant, not a whole site. Remember only
        // an in-memory digest so a renewed URL can be tried immediately.
        const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(source.href));
        const key = String.fromCharCode(...new Uint8Array(digest));
        const previous = cooling.get(key);
        if (previous && previous.until > Date.now()) {
          report(previous.code);
          return null;
        }
        if (!(await supported(worker.controller)) || signal?.aborted) {
          report('unsupported');
          return null;
        }
        reader = new Reader(source, format, video, report, key);
        if (signal) {
          const abort = () => reader.dispose();
          signal.addEventListener('abort', abort, {once: true});
          reader.detach = () => signal.removeEventListener('abort', abort);
        }
        const bytes = options?.probeBytes;
        const blocks = !reader.local && Number.isFinite(bytes) && bytes > 0
          ? Math.min(16, Math.ceil(bytes / BLOCK)) : 16;
        void reader.start(0, blocks, {probe: true});
        while (!reader.closed && !reader.cache.has(0)) await reader.changed;
        if (reader.closed) return null;
        sessions.set(reader.id, reader);
        return Object.freeze({url: reader.url, stats: () => reader.stats(),
          dispose: () => reader.dispose(), failed: () => reader.dispose('playback-error')});
      } catch {
        reader?.dispose('unavailable');
        report('unsupported');
        return null;
      }
    },
  });
})();
