// Private companion to SyncTV's existing signed AList file route.
// Only the original provider authorizes a request. No URL parameter,
// upstream credentials, shared signing secret or public file server.
import http from 'node:http';
import {createHash} from 'node:crypto';
import {pathToFileURL} from 'node:url';
import {setTimeout as delay} from 'node:timers/promises';
import {gzipSync} from 'node:zlib';
import {readIndex, mediaWindow, subtitleCues, earlierText} from './index.mjs';
import {mux, subtitleAnchor} from './mux.mjs';
import {probeMovie, convertSegment} from './fallback.mjs';

const MiB = 1024 * 1024;
const prefix = '/api/violet-mkv/v1/';
const playlist = 'application/vnd.apple.mpegurl';
const resource = /^(master\.m3u8|external\.m3u8|video\.m3u8|cc-\d{1,8}\.m3u8|v-\d{1,5}\.ts|s-\d{1,8}-\d{1,5}\.vtt)(\/api\/playback-providers\/[\w~-]+\/alist\/[\w~-]+\/files\/violet_mkv\/0\?sig=[\w.%~-]+&uid=[\w.%~-]+&exp=\d{1,16})$/;
class Failure extends Error {
  constructor(status, message) { super(message); this.status = status; }
}
function requireThat(ok, code, message) { if (!ok) throw new Failure(code,message); }

function parse(url) {
  requireThat(url.length <= 1536 && url.startsWith(prefix),404,'unknown resource');
  const m = resource.exec(url.slice(prefix.length));
  requireThat(m,404,'invalid resource');
  return {name:m[1], source:m[2]};
}

// Cache only by exact signed resource, size and validator. Deduplicate
// concurrent work. Every HTTP request passes the authorization probe first.
class Cache {
  entries = new Map();
  pending = new Map();
  bytes = 0;
  constructor(cap, ttl) { this.cap = cap; this.ttl = ttl; }
  async get(key, signal, fill, weight = x=>x.length) {
    signal.throwIfAborted();
    const now = Date.now();
    for (const [k,item] of this.entries) {
      if (item.until > now) break;
      this.entries.delete(k);
      this.bytes -= item.bytes;
    }
    const hit = this.entries.get(key);
    if (hit) return hit.value;
    let load = this.pending.get(key);
    if (!load) {
      load = {controller:new AbortController(), readers:0};
      this.pending.set(key,load);
      load.promise = this.fill(key,load,fill,weight);
    }
    // A seek may cancel a background reader while a foreground request
    // already needs the same range. Only the final reader stops the work.
    load.readers++;
    const leave = ()=>{
      if (--load.readers===0 && this.pending.get(key)===load) {
        this.pending.delete(key);
        load.controller.abort();
      }
    };
    signal.addEventListener('abort',leave,{once:true});
    try {
      const value=await load.promise;
      signal.throwIfAborted();
      return value;
    } finally {
      signal.removeEventListener('abort',leave);
      if (!signal.aborted) leave();
    }
  }
  async fill(key,load,fill,weight) {
    try {
      const value=await fill(load.controller.signal);
      load.controller.signal.throwIfAborted();
      const bytes = weight(value);
      if (bytes <= this.cap) {
        while (this.bytes + bytes > this.cap || this.entries.size >= 512) {
          const oldest = this.entries.keys().next().value;
          this.bytes -= this.entries.get(oldest).bytes;
          this.entries.delete(oldest);
        }
        this.entries.set(key,{value,bytes,until:Date.now()+this.ttl});
        this.bytes += bytes;
      }
      return value;
    } finally {
      if (this.pending.get(key)===load) this.pending.delete(key);
    }
  }
}

function workers(slots, timeoutMs) {
  const waiting = [];
  const run = async (signal,job)=>{
    signal.throwIfAborted();
    requireThat(waiting.length < 10,503,'queue busy');
    if (!slots) await new Promise((resolve,reject)=>{
      const cancel=()=>{
        waiting.splice(waiting.indexOf(start),1);
        reject(signal.reason);
      };
      const start=()=>{
        signal.removeEventListener('abort',cancel);
        resolve();
      };
      signal.addEventListener('abort',cancel,{once:true});
      waiting.push(start);
    });
    else slots--;
    try {
      signal.throwIfAborted();
      return await job(timeoutMs ? AbortSignal.any([signal,AbortSignal.timeout(timeoutMs)]) : signal);
    }
    finally {
      if (waiting.length) waiting.shift()();
      else slots++;
    }
  };
  run.available=()=>slots;
  return run;
}

async function range(url, start, end, signal, expected) {
  const len = end - start;
  requireThat(len > 0 && len <= 48*MiB,422,'unsupported byte window');
  const request = () => fetch(url, {
    headers:{Range:`bytes=${start}-${end-1}`, 'Accept-Encoding':'identity'},
    redirect:'manual',signal
  });
  // Retry only a transient failure of this exact range. Keep a single
  // deadline across attempts and leave rate limits and denials to the client.
  let res;
  for (let attempt=0;attempt<2;attempt++) {
    try {
      res=await request();
      if (attempt || ![502,503,504].includes(res.status) || res.headers.has('retry-after')) break;
      await res.body?.cancel();
    } catch (error) {
      if (attempt || signal.aborted || !error.cause?.code) throw error;
    }
    await delay(400+Math.random()*200,undefined,{signal});
  }
  try {
    if ([401,403,404,410,429,503].includes(res.status)) throw new Failure(res.status,'provider rejected request');
    const match = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(res.headers.get('content-range')||'');
    const size = Number(match?.[3]);
    requireThat(res.status===206 && match && +match[1]===start && +match[2]===end-1 &&
      Number.isSafeInteger(size) && size>=end && !res.headers.get('content-encoding'),
      502,'invalid provider range');
    const validator = res.headers.get('etag') || res.headers.get('last-modified') || '';
    if (expected) requireThat(expected.size===size && expected.validator===validator,409,'source changed');
    const data = Buffer.allocUnsafe(len);
    let count=0;
    for await (const chunk of res.body) {
      requireThat(count+chunk.length<=len,502,'oversize range');
      data.set(chunk,count);
      count+=chunk.length;
    }
    requireThat(count===len,502,'short range');
    return {size,validator,data};
  } finally { if (res.body && !res.body.locked) await res.body.cancel().catch(()=>{}); }
}

function plan(index) {
  const {cues,duration} = index;
  const origin = cues[0].time;
  requireThat(origin<=0.25,422,'unsupported timeline');
  // Limit the advertised renditions, never reject a playable file for having
  // too many captions. Keep Chinese tracks even when they occur near the end.
  if (index.subtitles.length>32) {
    const priority=s=>Number(/^(zh|chi|zho)/i.test(s.lang));
    index.subtitles.sort((a,b)=>priority(b)-priority(a));
    index.subtitles.length=32;
  }
  const segments = [];
  let i=0;
  while (i<cues.length) {
    const start=cues[i].time;
    let j=i+1;
    while (j<cues.length && cues[j].time-start<3) j++;
    const end=cues[j]?.time ?? duration;
    requireThat(end>start && end-start<=20 && segments.length<12000,422,'unsupported GOP span');
    // Include the preceding and following clusters for decoder pre-roll,
    // E-AC-3 interleave, B frames and subtitle cues crossing a GOP.
    const lo=cues[Math.max(i-1,0)].offset;
    let k=j+1;
    while (k<cues.length && cues[k].offset===cues[j].offset) k++;
    const hi=cues[k]?.offset ?? index.end;
    requireThat(hi>lo && hi-lo<=48*MiB,422,'GOP exceeds window budget');
    const cuts = [...new Set([lo,...cues.slice(i,k).map(c=>c.offset),hi])];
    requireThat(cuts.length<=64,422,'too many clusters per segment');
    segments.push({start,end,lo,hi,cuts});
    i=j;
  }
  return {...index,segments,origin};
}

function master(index, link, external) {
  const lines=['#EXTM3U','#EXT-X-VERSION:3'];
  const subs=external?[]:index.subtitles;
  const preferred=subs.find(s=>/^(zh|chi|zho)/i.test(s.lang)) || subs[0];
  for (const sub of subs) {
    const lang = new Map([['eng','en'],['zho','zh'],['chi','zh']]).get(sub.lang) || sub.lang;
    lines.push(`#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="text",NAME="${lang} ${sub.track}",LANGUAGE="${lang}",DEFAULT=${sub===preferred?'YES':'NO'},AUTOSELECT=YES,URI="${link('cc-'+sub.track+'.m3u8')}"`);
  }
  const bandwidth=index.bandwidth ?? Math.ceil(Math.max(...index.segments.map(s=>8*(s.hi-s.lo)/(s.end-s.start))));
  lines.push('#EXT-X-STREAM-INF:BANDWIDTH='+bandwidth+(subs.length?',SUBTITLES="text"':''), link('video.m3u8'));
  return lines.join('\n')+'\n';
}

function list(index,link,track) {
  const target=Math.ceil(Math.max(...index.segments.map(s=>s.end-s.start)));
  const lines=['#EXTM3U','#EXT-X-VERSION:3','#EXT-X-PLAYLIST-TYPE:VOD',
    '#EXT-X-TARGETDURATION:'+target,'#EXT-X-MEDIA-SEQUENCE:0'];
  index.segments.forEach(({start,end},i)=>{
    lines.push('#EXTINF:'+(end-start).toFixed(6)+',',link(track?`s-${track}-${i}.vtt`:`v-${i}.ts`));
  });
  return lines.join('\n')+'\n#EXT-X-ENDLIST\n';
}

function timestamp(seconds) {
  const ms=Math.max(0,Math.round(seconds*1000));
  const two=v=>String(v).padStart(2,'0');
  return two(Math.floor(ms/3600000))+':'+two(Math.floor(ms/60000)%60)+':'+
    two(Math.floor(ms/1000)%60)+'.'+String(ms%1000).padStart(3,'0');
}

function vtt(data,index,span,track) {
  const lines=['WEBVTT','X-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:'+index.anchor,''];
  for (const c of subtitleCues(data,index,track)) {
    if (c.end<=span.start || c.start>=span.end) continue;
    lines.push(timestamp(c.start-index.origin)+' --> '+timestamp(c.end-index.origin),c.text,'');
  }
  return Buffer.from(lines.join('\n')+'\n');
}

export function createHandler(origin, report=()=>{}, {jobMs=105000, probeMs=30000, rangeBytes=128*1024, preload=false}={}) {
  requireThat(Number.isSafeInteger(rangeBytes) && rangeBytes>=65536 && rangeBytes<=48*MiB,500,'invalid range limit');
  const base=new URL(origin);
  requireThat(['http:','https:'].includes(base.protocol) && base.origin+'/'===base.href,500,'expected provider origin');
  const indexes=new Cache(32*MiB,600000);
  const chunks=new Cache(64*MiB,300000);
  const results=new Cache(96*MiB,300000);
  const io=workers(4);
  const metadata=workers(2,jobMs);
  const schedule=workers(2,jobMs);
  const encode=workers(1,jobMs);
  let warming;
  let requests=0;

  async function serve(req,res) {
    requireThat(req.method==='GET',405,'GET only');
    const {name,source}=parse(req.url);
    const url=base.origin+source;
    // A one-byte GET exercises the same access and Range path as all
    // subsequent reads. A stale or revoked URL cannot hit a warm cache.
    const client=new AbortController();
    res.once('close',()=>{ if(!res.writableFinished) client.abort(); });
    const auth=await range(url,0,1,AbortSignal.any([client.signal,AbortSignal.timeout(probeMs)]));
    const key=createHash('sha256').update(JSON.stringify([source,auth.size,auth.validator])).digest('hex');
    // Align requests with the provider's slice boundaries. Cache each
    // successful part independently, even if its neighbor times out.
    const readParts=async (cuts,signal,background=false)=>{
      const ranges=[], parts=[];
      for(let i=1;i<cuts.length;i++){
        for(let a=cuts[i-1];a<cuts[i];){
          const b=Math.min(cuts[i],a+rangeBytes-a%rangeBytes);
          ranges.push([a,b]);
          a=b;
        }
      }
      let next=0;
      async function fill(){
        while(next<ranges.length) {
          signal.throwIfAborted();
          if(background && (io.available()<4 || (res.destroyed && !res.writableFinished))) return;
          const i=next++, [a,b]=ranges[i];
          parts[i]=await chunks.get(key+':'+a+'-'+b,signal,shared=>io(shared,async ()=>{
            return (await range(url,a,b,shared,auth)).data;
          }));
        }
      }
      // A seek can span many blocks. Only submit the next few to the
      // shared I/O queue so other clients can make progress too.
      try {
        await Promise.all(Array.from({length:Math.min(background?1:4,ranges.length)},fill));
      } finally { next=ranges.length; }
      if(!background) return parts.length===1 ? parts[0] : Buffer.concat(parts);
    };
    const read=(a,b,signal)=>readParts([a,b],signal);
    const file={size:auth.size,block:read};
    const index=await indexes.get(key,client.signal,shared=>metadata(shared,async signal=>{
      let readError;
      try {
        const ix=await readIndex(async (a,b)=>{
          try { return await read(a,b,signal); }
          catch (err) { readError=err; throw err; }
        },auth.size);
        return plan(ix);
      } catch (err) {
        // Never retry an authorization, transport or version check as a codec
        // problem. Only media parsing and unsupported timeline errors qualify.
        if (readError || signal.aborted) throw err;
        return probeMovie(file,signal);
      }
    }),ix=>(ix.header?.length??0)+256*((ix.cues?.length??0)+(ix.subtitleOffsets?.length??0)+ix.segments.length+1));
    const link=child=>prefix+child+source;
    const send=(type,body)=>{
      // Each VOD playlist repeats the same signed path hundreds of times.
      // Compress just the text, never re-encode the video for transport.
      if(type===playlist && body.length>1024){
        res.setHeader('Vary','Accept-Encoding');
        if (req.headers['accept-encoding']?.split(',').some(v=>v.trim().toLowerCase()==='gzip')){
          body=gzipSync(body,{level:1});
          res.setHeader('Content-Encoding','gzip');
        }
      }
      res.writeHead(200,{'Content-Type':type,'Content-Length':Buffer.byteLength(body)});
      res.end(body);
    };
    if (name==='master.m3u8'||name==='external.m3u8') return send(playlist,master(index,link,name==='external.m3u8'));
    const track=Number(/^(?:cc|s)-(\d+)/.exec(name)?.[1]||0);
    if (name.startsWith('cc-')||name.startsWith('s-')) {
      requireThat(index.subtitles.some(s=>s.track===track),404,'unknown subtitle');
    }
    if (name.endsWith('.m3u8')) return send(playlist,list(index,link,track));
    const n=Number(/-(\d+)\./.exec(name)?.[1]);
    const span=index.segments[n];
    requireThat(span,404,'unknown segment');
    if (index.compat) {
      const body=await results.get(key+':compat:'+n,client.signal,shared=>encode(shared,async signal=>{
        const ts=await convertSegment(file,index,span,signal);
        report({n,start:span.start,end:span.end,bytes:ts.length,compat:true});
        return ts;
      }));
      return send('video/mp2t',body);
    }
    // Adjacent GOPs share pre-roll and look-ahead. Cache individual
    // ranges rather than fetching overlapping windows for every request.
    if (!track && warming?.key===key && n!==warming.next && n!==warming.next-1) {
      warming.controller.abort();
    }
    const readSpan=({cuts},signal)=>readParts(cuts,signal);
    const video=i=>results.get(key+':video:'+i,client.signal,shared=>schedule(shared,async signal=>{
      const segment=index.segments[i];
      const {start,end}=segment;
      const window=mediaWindow(await readSpan(segment,signal),index,start,end);
      const ts=await mux(index.header,window,index.origin,start,end,signal);
      if (i===0) index.anchor=subtitleAnchor(ts);
      report({n:i,start,end,bytes:ts.length});
      return ts;
    }));
    // Acquire the mapping before reserving a worker, including when the
    // subtitle playlist wins the initial load race.
    if (track && index.anchor==null) index.anchor=subtitleAnchor(await video(0));
    const body=track ? await results.get(key+':'+name,client.signal,shared=>schedule(shared,async signal=>{
      const early=await earlierText(index,span,track,(a,b)=>read(a,b,signal));
      const current=await readSpan(span,signal);
      return vtt(early.length?Buffer.concat([...early,current]):current,index,span,track);
    })) : await video(n);
    send(track?'text/vtt; charset=utf-8':'video/mp2t',body);
    // Read only the new bytes of the next segment. No speculative encoding,
    // no chaining, and at most one idle reader across all rooms.
    const following=index.segments[n+1];
    if(preload && !track && following && !warming && io.available()===4 && !res.destroyed){
      const cuts=[span.hi,...following.cuts.filter(pos=>pos>span.hi)];
      if(cuts.length>1 && following.hi-span.hi<=8*MiB){
        const controller=new AbortController();
        warming={key,next:n+1,controller};
        readParts(cuts,AbortSignal.any([controller.signal,AbortSignal.timeout(jobMs)]),true)
          .catch(()=>{}).finally(()=>{warming=undefined;});
      }
    }
  }
  return async (req,res)=>{
    res.setHeader('Cache-Control','private, no-store');
    res.setHeader('X-Content-Type-Options','nosniff');
    res.setHeader('Referrer-Policy','no-referrer');
    requests++;
    try {
      requireThat(requests<=24,503,'service busy');
      await serve(req,res);
    } catch(error) {
      if (res.destroyed) return;
      const status=error.status || (['TimeoutError','AbortError'].includes(error.name)?504:502);
      report({status,reason:error.message});
      if (!res.headersSent) res.writeHead(status,{'Content-Type':'text/plain'});
      res.end('Playback resource unavailable');
    } finally { requests--; }
  };
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
  const handler=createHandler(process.env.SYNCTV_ORIGIN, event=>{
    if (event.status) console.error('MKV request failed',event.status);
  },{preload:true});
  http.createServer(handler).listen(Number(process.env.PORT || 8097),process.env.BIND || '127.0.0.1');
}
