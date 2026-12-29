// Private companion to SyncTV's existing signed AList file route.
// Only the original provider authorizes a request. No URL parameter,
// upstream credentials, shared signing secret or public file server.
import http from 'node:http';
import {createHash} from 'node:crypto';
import {pathToFileURL} from 'node:url';
import {setTimeout as delay} from 'node:timers/promises';
import {gzipSync} from 'node:zlib';
import {readIndex, packetWindow, subtitleCues, indexedSubtitleCues, earlierText, adjacentPackets} from './index.mjs';
import {mux, subtitleAnchor} from './mux.mjs';
import {movieDemuxer, isMp4, renditions, compatibilityLevel, renditionSize, probeMovie, convertSegment} from './fallback.mjs';

const MiB = 1024 * 1024;
const prefix = '/api/violet-mkv/v1/';
const playlist = 'application/vnd.apple.mpegurl';
const signedFile = /^\/api\/playback-providers\/([\w~-]+)\/alist\/[\w~-]+\/files\/(violet_mkv|direct)\/(0)\?sig=[\w.%~-]+&uid=[\w.%~-]+&exp=\d{1,16}$/;
const original = /^(?:master\.m3u8|external\.m3u8|video\.m3u8|cc-\d{1,8}\.m3u8|v-\d{1,5}\.ts|s-\d{1,8}-\d{1,5}\.vtt)$/;
const quality = /^(?:adaptive\.m3u8|(?:smooth|hd)(?:\.m3u8|-\d{1,5}\.ts))$/;
const captioned = /^(?:(?:adaptive|smooth|hd|cc-\d{1,8})\.m3u8|s-\d{1,8}-\d{1,5}\.vtt)$/;
class Failure extends Error {
  constructor(status, message) { super(message); this.status = status; }
}
function requireThat(ok, code, message) { if (!ok) throw new Failure(code,message); }

function parse(url) {
  requireThat(url.length <= 1536 && url.startsWith(prefix),404,'unknown resource');
  const slash=url.indexOf('/',prefix.length);
  const resource=url.slice(prefix.length,slash);
  const allowHevc=resource.startsWith('hevc-');
  const text=resource.startsWith('text-');
  const name=allowHevc||text?resource.slice(5):resource;
  const source=url.slice(slash);
  const [,room,mode,fileIndex]=signedFile.exec(source)??[];
  // Only the additional quality routes can accept a signed direct file.
  // The original alias, subtitle and mux routes remain MKV-only.
  const variant=!allowHevc && !text && quality.test(name);
  requireThat(mode && (variant || (mode==='violet_mkv' &&
    (text?captioned:original).test(name))),404,'invalid resource');
  return {name,source,room,mode,fileIndex,variant,allowHevc,text};
}

// Keep pending work, source bytes, indexes and subtitles private to each
// signed grant. Only completed encodes may use the provider's render scope.
export class Cache {
  entries = new Map();
  pending = new Map();
  bytes = 0;
  constructor(cap, ttl) { this.cap = cap; this.ttl = ttl; }
  peek(key) {
    const item=this.entries.get(key);
    if (item && item.until>Date.now()) return item.value;
  }
  store(key,value,bytes=value.length) {
    if (!(bytes>=0 && bytes<=this.cap)) return;
    const previous=this.entries.get(key);
    if (previous) {
      this.entries.delete(key);
      this.bytes-=previous.bytes;
    }
    while (this.bytes+bytes>this.cap || this.entries.size>=512) {
      const oldest=this.entries.keys().next().value;
      this.bytes-=this.entries.get(oldest).bytes;
      this.entries.delete(oldest);
    }
    this.entries.set(key,{value,bytes,until:Date.now()+this.ttl});
    this.bytes+=bytes;
  }
  async get(key, signal, fill, weight = x=>x.length, touch = false) {
    signal.throwIfAborted();
    const now = Date.now();
    for (const [k,item] of this.entries) {
      if (item.until > now) break;
      this.entries.delete(k);
      this.bytes -= item.bytes;
    }
    const hit = this.entries.get(key);
    // Recency can move a reused rendition header behind a newer block.
    // Check its own fixed expiry even when the oldest entry is still fresh.
    if (hit) {
      if (hit.until>now) {
        if (touch) {
          this.entries.delete(key);
          this.entries.set(key,hit);
        }
        return hit.value;
      }
      this.entries.delete(key);
      this.bytes-=hit.bytes;
    }
    let load = this.pending.get(key);
    if (!load) {
      load = {controller:new AbortController(), readers:new Set()};
      this.pending.set(key,load);
      this.fill(key,load,fill,weight).then(
        value=>{ for (const reader of load.readers) reader.resolve(value); },
        error=>{ for (const reader of load.readers) reader.reject(error); }
      );
    }
    // Release a disconnected request's own slot immediately. A shared
    // encode or upstream read continues only for its remaining readers.
    const reader = Promise.withResolvers();
    load.readers.add(reader);
    const cancel = ()=>{
      reader.reject(signal.reason);
      load.readers.delete(reader);
      if (!load.readers.size && this.pending.get(key)===load) {
        this.pending.delete(key);
        load.controller.abort();
      }
    };
    signal.addEventListener('abort',cancel,{once:true});
    if (signal.aborted) cancel();
    try {
      const value=await reader.promise;
      signal.throwIfAborted();
      return value;
    } finally {
      signal.removeEventListener('abort',cancel);
      load.readers.delete(reader);
    }
  }
  async fill(key,load,fill,weight) {
    try {
      const value=await fill(load.controller.signal);
      load.controller.signal.throwIfAborted();
      this.store(key,value,weight(value));
      return value;
    } catch (error) {
      // One range can fail while its siblings still occupy I/O slots.
      // Drop this fill's interest in them without cancelling other readers.
      load.controller.abort();
      throw error;
    } finally {
      if (this.pending.get(key)===load) this.pending.delete(key);
    }
  }
}

function workers(slots, timeoutMs) {
  const waiting = [];
  const drain = ()=>{
    while (waiting.length && waiting[0].cost<=slots) {
      const ticket=waiting.shift();
      slots-=ticket.cost;
      ticket.start();
    }
  };
  const run = async (signal,job,cost=1)=>{
    signal.throwIfAborted();
    requireThat(waiting.length < 10,503,'queue busy');
    if (waiting.length || slots<cost) await new Promise((resolve,reject)=>{
      const cancel=()=>{
        waiting.splice(waiting.indexOf(ticket),1);
        reject(signal.reason);
        drain();
      };
      const ticket={cost,start(){
        signal.removeEventListener('abort',cancel);
        resolve();
      }};
      signal.addEventListener('abort',cancel,{once:true});
      waiting.push(ticket);
    });
    else slots-=cost;
    try {
      signal.throwIfAborted();
      return await job(timeoutMs ? AbortSignal.any([signal,AbortSignal.timeout(timeoutMs)]) : signal);
    }
    finally {
      slots+=cost;
      drain();
    }
  };
  run.available=()=>slots;
  return run;
}

class SplitWindow extends Error {}

const interruptedBody = new Set(['UND_ERR_SOCKET','UND_ERR_BODY_TIMEOUT','ECONNRESET','ETIMEDOUT']);

async function range(url, start, end, signal, expected, windowed=false) {
  const len = end - start;
  const probe = !expected && start===0 && end===1;
  requireThat(len > 0 && len <= 48*MiB,422,'unsupported byte window');
  let data, count=0;
  for (let attempt=0;attempt<2;attempt++) {
    if (attempt) {
      await delay(400+Math.random()*200,undefined,{signal});
      // Preserve the small-block fallback for a failed large window.
      // A verified partial read only needs its exact missing suffix.
      if (!count && windowed) throw new SplitWindow();
    }
    const first=start+count;
    let res;
    try {
      res=await fetch(url,{
        headers:{Range:`bytes=${first}-${end-1}`, 'Accept-Encoding':'identity',
          ...(probe && {'X-Violet-Render-Scope':'1'})},
        redirect:'manual',signal
      });
    } catch (error) {
      if (attempt || signal.aborted || !error.cause?.code) throw error;
      continue;
    }
    try {
      if (!attempt && [502,503,504].includes(res.status) && !res.headers.has('retry-after')) continue;
      if ([401,403,404,410,429,503].includes(res.status)) throw new Failure(res.status,'provider rejected request');
      const match = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(res.headers.get('content-range')||'');
      const size = Number(match?.[3]);
      requireThat(res.status===206 && match && +match[1]===first && +match[2]===end-1 &&
        Number.isSafeInteger(size) && size>=end && !res.headers.get('content-encoding'),
        502,'invalid provider range');
      const etag = res.headers.get('etag');
      // OpenList can supply an unquoted tag together with Last-Modified.
      // A weak or unquoted tag alone must not mask a change to the date.
      const strong = etag && /^"[\x21\x23-\x7e\x80-\xff]+"$/.test(etag);
      const date = res.headers.get('last-modified');
      const modified = strong ? null : date;
      if (expected) requireThat(expected.size===size && expected.etag===etag &&
        expected.modified===modified && (!expected.scope || expected.date===date),409,'source changed');
      data??=Buffer.allocUnsafe(len);
      try {
        for await (const chunk of res.body) {
          requireThat(count+chunk.length<=len,502,'oversize range');
          data.set(chunk,count);
          count+=chunk.length;
        }
      } catch (error) {
        // An interrupted response can spend the same single retry only
        // if it matches the strong ETag from the signed access probe.
        if (attempt || signal.aborted || !interruptedBody.has(error.cause?.code) ||
            !count || count>=len || len>2*MiB || res.headers.has('retry-after') ||
            res.headers.get('content-length')!==String(len) || !strong ||
            etag!==expected?.etag) throw error;
        continue;
      }
      requireThat(count===len,502,'short range');
      const group=probe && res.headers.get('x-violet-render-scope');
      // A header from the trusted provider is only a grouping hint. OpenList
      // can return a bare content digest. Require a canonical HTTP date too,
      // and refuse missing, weak, malformed or duplicated validators.
      const scope=group && /^[a-f0-9]{64}$/.test(group) &&
        /^("?)(?:[0-9a-f]{32}|[0-9a-f]{64})\1$/i.test(etag) &&
        date && Date.parse(date)>0 && new Date(date).toUTCString()===date ? group : null;
      return {size,etag,modified,data,scope,date};
    } finally { if (res.body && !res.body.locked) await res.body.cancel().catch(()=>{}); }
  }
}

export function plan(index) {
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
    const from=cues[i].offset, to=cues[j]?.offset ?? index.end;
    // Reserve 16 MiB of the existing 48 MiB budget for the two filtered
    // neighbors. Each input read must itself fit in the smaller budget.
    const compact=index.hevc && hi-lo>16*MiB && to>from &&
      Math.max(from-lo,to-from,hi-to)<=32*MiB;
    requireThat(hi>lo && (compact || hi-lo<=48*MiB),422,'GOP exceeds window budget');
    const cuts = [...new Set([lo,...cues.slice(i,k).map(c=>c.offset),hi])];
    requireThat(cuts.length<=64,422,'too many clusters per segment');
    const span={start,end,lo,hi,cuts,preStart:cues[Math.max(i-1,0)].time};
    if (compact) span.core={from,to};
    segments.push(span);
    i=j;
  }
  return {...index,segments,origin};
}

// Keep the original cuts as cache keys. On a cold seek discard the
// unused part of each neighbor before acquiring the next large buffer.
export async function compactSpan(span,index,read) {
  const {lo,hi,cuts,core:{from,to}}=span;
  const overlap=(data,options)=>{
    // Only local Matroska parsing can make this timeline unsupported.
    // Propagate all request and authorization errors unchanged.
    try { return adjacentPackets(data,index,span,options); }
    catch { throw new Failure(422,'unsupported GOP overlap'); }
  };
  const before=from>lo ? overlap(await read([lo,from]),{before:true}) : null;
  let after;
  if (to<hi) {
    // Match the first merged range of the following GOP exactly.
    // A subtitle whose text starts before the cut can be interleaved
    // later than the first audio and video blocks in that Cluster.
    const text=index.subtitles.length && (!index.subtitleOffsets.length ||
      index.subtitleOffsets.some(c=>c.offset>=to && c.offset<hi && c.time<span.end));
    const edge=text ? hi : Math.min(hi,to+2*MiB-to%(128*1024));
    after=overlap(await read([to,edge]),{prefix:edge<hi});
    if (!after) after=overlap(await read([to,hi]));
  }
  const length=(before?.length??0)+(after?.length??0)+to-from;
  requireThat(length<=48*MiB,422,'GOP exceeds window budget');
  const current=await read(cuts.filter(x=>x>=from && x<=to));
  requireThat(current.length===to-from,502,'invalid provider range');
  return [before,current,after].filter(part=>part?.length);
}

function subtitleGroup(lines,subs,link) {
  const preferred=subs.find(s=>/^(zh|chi|zho)/i.test(s.lang)) || subs[0];
  for (const sub of subs) {
    const lang = new Map([['eng','en'],['zho','zh'],['chi','zh']]).get(sub.lang) || sub.lang;
    lines.push(`#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="text",NAME="${lang} ${sub.track}",LANGUAGE="${lang}",DEFAULT=${sub===preferred?'YES':'NO'},AUTOSELECT=YES,URI="${link('cc-'+sub.track+'.m3u8')}"`);
  }
  return subs.length?',SUBTITLES="text"':'';
}

function master(index, link, external) {
  const lines=['#EXTM3U','#EXT-X-VERSION:3'];
  // A viewer's original-quality preference can still require AVC encoding.
  // Report the selected video path without changing any signed child URI.
  const video=index.hevc?'hevc-copy':index.compat?'avc-encode':'avc-copy';
  lines.push('#EXT-X-SESSION-DATA:DATA-ID="wiki.violet.video",VALUE="'+video+'"');
  const text=external?'':subtitleGroup(lines,index.subtitles,link);
  const level=compatibilityLevel(index);
  const bandwidth=level?.bandwidth ?? index.bandwidth ?? Math.ceil(Math.max(...index.segments.map(s=>8*(s.hi-s.lo)/(s.end-s.start))));
  const resolution=index.hevc?',RESOLUTION='+index.width+'x'+index.height:
    level?',RESOLUTION='+renditionSize(index,level).join('x'):'';
  lines.push('#EXT-X-STREAM-INF:BANDWIDTH='+bandwidth+resolution+text,link('video.m3u8'));
  return lines.join('\n')+'\n';
}

function adaptive(index,link,fixed) {
  const lines=['#EXTM3U','#EXT-X-VERSION:3','#EXT-X-INDEPENDENT-SEGMENTS'];
  const text=subtitleGroup(lines,index.subtitles,link);
  for (const level of renditions) {
    if (fixed && fixed!==level.name) continue;
    const dimensions=renditionSize(index,level).join('x');
    lines.push('#EXT-X-STREAM-INF:BANDWIDTH='+level.bandwidth+',RESOLUTION='+dimensions+text,
      link(level.name+'.m3u8'));
  }
  return lines.join('\n')+'\n';
}

function list(index,link,track,video='v') {
  const target=Math.ceil(Math.max(...index.segments.map(s=>s.end-s.start)));
  const lines=['#EXTM3U','#EXT-X-VERSION:3','#EXT-X-PLAYLIST-TYPE:VOD',
    '#EXT-X-TARGETDURATION:'+target,'#EXT-X-MEDIA-SEQUENCE:0'];
  // Chromium can report an AAC boundary at 81.919999 instead of 81.920000.
  // Across levels hls.js can then select the segment it just appended.
  // Leave 3 us of headroom at startup. After a seek hls.js realigns the
  // playlist to the last HD PTS, so allow 0.2 us for each further segment.
  // At the 24-hour input limit the largest adjustment is under 4.3 ms.
  // Correct the last EXTINF so the total and the actual TS clocks stay exact.
  const adjust=video==='hd' && index.audio!=null;
  const margin=i=>adjust && i>0 && i<index.segments.length ? 0.000003+i*0.0000002 : 0;
  index.segments.forEach(({start,end},i)=>{
    const duration=end-start+margin(i)-margin(i+1);
    lines.push('#EXTINF:'+duration.toFixed(adjust?7:6)+',',link(track?`s-${track}-${i}.vtt`:`${video}-${i}.ts`));
  });
  return lines.join('\n')+'\n#EXT-X-ENDLIST\n';
}

function timestamp(seconds) {
  const ms=Math.max(0,Math.round(seconds*1000));
  const two=v=>String(v).padStart(2,'0');
  return two(Math.floor(ms/3600000))+':'+two(Math.floor(ms/60000)%60)+':'+
    two(Math.floor(ms/1000)%60)+'.'+String(ms%1000).padStart(3,'0');
}

function vtt(cues,index,span) {
  const lines=['WEBVTT','X-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:'+index.anchor,''];
  for (const c of cues) {
    if (c.end<=span.start || c.start>=span.end) continue;
    lines.push(timestamp(c.start-index.origin)+' --> '+timestamp(c.end-index.origin),c.text,'');
  }
  return Buffer.from(lines.join('\n')+'\n');
}

export function createHandler(origin, report=()=>{}, {
  jobMs=105000, probeMs=30000, rangeBytes=128*1024, preload=false, windows=false,
  legacyVideo=process.env.VIOLET_ALIST_LEGACY_VIDEO==='1',
}={}) {
  requireThat(Number.isSafeInteger(rangeBytes) && rangeBytes>=65536 && rangeBytes<=48*MiB,500,'invalid range limit');
  requireThat(!windows || rangeBytes===128*1024,500,'unexpected window block size');
  const base=new URL(origin);
  requireThat(['http:','https:'].includes(base.protocol) && base.origin+'/'===base.href,500,'expected provider origin');
  const indexes=new Cache(32*MiB,600000);
  const chunks=new Cache(64*MiB,300000);
  const results=new Cache(96*MiB,300000);
  const activeSpans=new Cache(0,0);
  const activeEncodes=new Cache(0,0);
  const io=workers(4);
  const cooldown=new Map();
  const metadata=workers(2,jobMs);
  const schedule=workers(2,jobMs);
  const encode=workers(1,jobMs);
  let warming;
  let requests=0;

  async function serve(req,res) {
    requireThat(req.method==='GET',405,'GET only');
    const {name,source,room,mode,fileIndex,variant,allowHevc,text}=parse(req.url);
    const url=base.origin+source;
    // A one-byte GET exercises the same access and Range path as all
    // subsequent reads. A stale or revoked URL cannot hit a warm cache.
    const client=new AbortController();
    res.once('close',()=>{ if(!res.writableFinished) client.abort(); });
    const auth=await range(url,0,1,AbortSignal.any([client.signal,AbortSignal.timeout(probeMs)]));
    const identity=[auth.size,auth.etag,auth.scope?auth.date:auth.modified,auth.scope,auth.data[0]];
    const key=createHash('sha256').update(JSON.stringify([source,...identity])).digest('hex');
    // Align requests with the provider's slice boundaries. Cache each
    // successful part independently, even if its neighbor times out.
    const readParts=async (cuts,signal,background=false,merge=false,parallel=4)=>{
      const ranges=[], parts=[];
      for(let i=1;i<cuts.length;i++){
        // FFmpeg reuses the verified 128 KiB MP4 header. The remaining
        // 896 KiB fits in one batch of four aligned reads instead of seven
        // small reads in two batches. Leave probes and fallback cuts alone.
        const opening=windows && merge && variant && mode==='direct' &&
          cuts[i-1]===rangeBytes && cuts[i]===MiB && (cooldown.get(key)??0)<=Date.now();
        const stride=opening?2*rangeBytes:rangeBytes;
        for(let a=cuts[i-1];a<cuts[i];){
          // Stay within the same cluster cut. Align the end to a proxy
          // slice so overlapping GOPs use identical keys after a seek.
          const large=merge && cuts[i]-a>=MiB;
          const b=Math.min(cuts[i],a+(large?2*MiB:stride)-a%stride);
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
          parts[i]=await chunks.get(key+':'+a+'-'+b,signal,async shared=>{
            const large=merge && b-a>=MiB;
            // A merged Rust request drives up to two upstream readers.
            // Keep the same four-reader budget across all viewers.
            if(!large || (cooldown.get(key)??0)<=Date.now()){
              try {
                return await io(shared,async ()=>(await range(url,a,b,shared,auth,large)).data,large?2:1);
              } catch(error) {
                if(!(error instanceof SplitWindow)) throw error;
                if(cooldown.size>=128) cooldown.delete(cooldown.keys().next().value);
                cooldown.set(key,Date.now()+30000);
              }
            }
            // The large request no longer owns any slots. Reuse completed
            // blocks on retry under the original authorization and deadline.
            return readParts([a,b],shared,false,false,2);
          },undefined,variant && !!(auth.etag || auth.modified));
        }
      }
      // A seek can span many blocks. Only submit the next few to the
      // shared I/O queue so other clients can make progress too.
      try {
        const width=merge && ranges.some(([a,b])=>b-a>=MiB) ? 2 : parallel;
        await Promise.all(Array.from({length:Math.min(background?1:width,ranges.length)},fill));
      } finally { next=ranges.length; }
      if(!background) return parts.length===1 ? parts[0] : Buffer.concat(parts);
    };
    const read=(a,b,signal)=>readParts([a,b],signal);
    const file={size:auth.size,block:read};
    const scaledFile={size:auth.size,rendition:true,headSize:Math.min(rangeBytes,128*1024,auth.size),
      block:(a,b,signal)=>readParts([a,b],signal,false,true)};
    const weight=ix=>(ix.header?.length??0)+256*((ix.cues?.length??0)+(ix.subtitleOffsets?.length??0)+ix.segments.length+1);
    // A Matroska fallback and explicit quality requests share the same
    // probe and timeline. Keep the AVC copy index independent. Probes can
    // decode full-size frames, so take the same single slot as an encode.
    const probeScaled=(signal,knownFormat)=>indexes.get(key+':quality',signal,async shared=>{
      let demuxer=knownFormat;
      if (!demuxer) {
        const head=await read(0,scaledFile.headSize,AbortSignal.any([shared,AbortSignal.timeout(probeMs)]));
        demuxer=mode==='direct'?(isMp4(head)?'mov':null):movieDemuxer(head,false);
        requireThat(demuxer,422,'unsupported rendition container');
      }
      return encode(shared,job=>probeMovie(scaledFile,job,demuxer));
    },weight);
    const indexKey=text?key+':text':allowHevc?key+':hevc':key;
    const index=variant?await probeScaled(client.signal):await indexes.get(indexKey,client.signal,shared=>metadata(shared,async signal=>{
      // Reuse the Matroska index prefix or the first compatibility block.
      // The signed alias alone never selects an FFmpeg input demuxer.
      const prefixBytes=legacyVideo && auth.data[0]!==0x1a ? Math.min(rangeBytes,512*1024) : 65536;
      const head=await read(0,Math.min(auth.size,prefixBytes),signal);
      const demuxer=movieDemuxer(head,legacyVideo);
      requireThat(demuxer,422,'unsupported movie container');
      if (demuxer!=='matroska') return text?probeScaled(signal,demuxer):encode(signal,job=>probeMovie(file,job,demuxer));
      let readError,ix;
      try {
        ix=await readIndex(async (a,b)=>{
          if (a===0 && b<=head.length) return head.subarray(0,b);
          try { return await read(a,b,signal); }
          catch (err) { readError=err; throw err; }
        },auth.size,{allowHevc:true});
        if (!text && (allowHevc || !ix.hevc)) return plan(ix);
      } catch (err) {
        // Never retry an authorization, transport or version check as a codec
        // problem. Only media parsing and unsupported timeline errors qualify.
        if (readError || signal.aborted) throw err;
      }
      const scaled=await probeScaled(signal,demuxer);
      if (!ix || (!text && !ix.hevc) || ix.cues[0].time>0.25 ||
          Math.abs(ix.duration-scaled.duration)>0.05) return scaled;
      // The zero-B-frame encoder starts video DTS at 1s on a 90 kHz clock.
      // Only expose tracks that can be read without a second video decode.
      const selected=new Map();
      for (const c of ix.subtitleOffsets) {
        selected.set(c.track,selected.get(c.track)!==false && c.relative>0 && c.duration>0);
      }
      const subtitles=ix.subtitles.filter(s=>selected.get(s.track)).slice(0,32);
      return subtitles.length ? {...scaled,subtitles,scale:ix.scale,end:ix.end,anchor:90000,
        subtitleOffsets:ix.subtitleOffsets} : scaled;
    }),weight);
    // Keep the optional keyframe timeline separate from the 4.096 s
    // compatibility timeline, including all subtitle and segment URLs.
    const timeline=index.hevc||text?indexKey:key;
    // Captioned masters use the existing media playlists. Never change a
    // legacy hd/smooth media playlist into another master or touch its URI.
    const link=child=>prefix+(index.hevc?'hevc-':text&&/^(cc-|s-)/.test(child)?'text-':'')+child+source;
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
    requireThat(!allowHevc || index.hevc,404,'unavailable HEVC timeline');
    if (name==='adaptive.m3u8') return send(playlist,adaptive(index,link));
    if (text && (name==='smooth.m3u8'||name==='hd.m3u8')) {
      return send(playlist,adaptive(index,link,name.split('.')[0]));
    }
    const rendition=variant?renditions.find(item=>name.startsWith(item.name)):compatibilityLevel(index);
    requireThat(!variant || rendition,404,'unknown rendition');
    const track=Number(/^(?:cc|s)-(\d+)/.exec(name)?.[1]||0);
    if (name.startsWith('cc-')||name.startsWith('s-')) {
      requireThat(index.subtitles.some(s=>s.track===track),404,'unknown subtitle');
    }
    if (name.endsWith('.m3u8')) return send(playlist,list(index,link,track,variant?rendition.name:'v'));
    const n=Number(/-(\d+)\./.exec(name)?.[1]);
    const span=index.segments[n];
    requireThat(span,404,'unknown segment');
    const indexedText=async signal=>{
      let readError;
      try {
        const cues=await indexedSubtitleCues(index,span,track,async(a,b)=>{
          try { return await read(a,b,signal); }
          catch (error) { readError=error; throw error; }
        });
        return vtt(cues,index,span);
      } catch (err) {
        if (readError || signal.aborted) throw err;
        if (index.compat) throw new Failure(422,'unsupported subtitle index');
        // The original video path can still scan nearby clusters.
      }
    };
    if (index.compat) {
      if (track) {
        const body=await results.get(timeline+':'+name,client.signal,shared=>schedule(shared,indexedText));
        return send('text/vtt; charset=utf-8',body);
      }
      const grantKey=key+':'+(rendition?.name??'compat')+':'+n;
      // A provider snapshot version changes per viewer. Only the trusted
      // scope binds the underlying locator, owner and playback generation.
      const outputKey=auth.scope ? 'render:'+createHash('sha256').update(JSON.stringify([
        room,mode,fileIndex,...identity,index.demuxer,index.video,index.audio,index.width,index.height,
        index.rate,rendition,n,span.start,span.end,
      ])).digest('hex') : grantKey;
      // Each grant independently passes the 1-byte check above. Do not join
      // another viewer's pending signed read. A second viewer waits for the
      // encoder slot, then reuses only a successfully completed segment.
      const body=results.peek(outputKey) ?? await activeEncodes.get(grantKey,client.signal,shared=>encode(shared,async signal=>{
        const hit=results.peek(outputKey);
        if (hit) return hit;
        const startedAt=Date.now();
        const ts=await convertSegment(rendition?scaledFile:file,index,span,signal,rendition);
        signal.throwIfAborted();
        results.store(outputKey,ts);
        report({n,start:span.start,end:span.end,bytes:ts.length,compat:true,rendition:rendition?.name,
          large:!!compatibilityLevel(index),elapsed:Date.now()-startedAt});
        return ts;
      }));
      return send('video/mp2t',body);
    }
    // Adjacent GOPs share pre-roll and look-ahead. Cache individual
    // ranges rather than fetching overlapping windows for every request.
    if (!track && warming?.key===key && n!==warming.next && n!==warming.next-1) {
      warming.controller.abort();
    }
    // Overlap one idle reader with FFmpeg. The next request can join that
    // read, but still has to authorize independently. Never enqueue a mux.
    let started;
    const warmNext=()=>{
      const following=index.segments[n+1];
      if(!preload || track || !following || span.core || following.core || started || warming ||
         io.available()!==4 || client.signal.aborted) return;
      if(following.hi<=span.hi || following.hi-span.hi>8*MiB) return;
      const cuts=[span.hi,...following.cuts.filter(pos=>pos>span.hi)];
      started=new AbortController();
      warming={key,next:n+1,controller:started};
      const signal=AbortSignal.any([started.signal,client.signal,AbortSignal.timeout(jobMs)]);
      readParts(cuts,signal,true,windows).catch(()=>{}).finally(()=>{warming=undefined;});
    };
    const readSpan=(segment,signal)=>segment.core
      ? activeSpans.get(timeline+':'+segment.start,signal,shared=>
        compactSpan(segment,index,cuts=>readParts(cuts,shared,false,windows)))
      : readParts(segment.cuts,signal,false,windows);
    const videoKey=i=>timeline+':video:'+i;
    const video=i=>results.get(videoKey(i),client.signal,shared=>schedule(shared,async signal=>{
      const segment=index.segments[i];
      const {start,end}=segment;
      const window=packetWindow(await readSpan(segment,signal),index,start,end,segment.preStart);
      warmNext();
      const ts=await mux(index.header,window.data,index.origin,start,end,signal,index.hevc?window.skip:undefined)
        .catch(error=>{started?.abort();throw error;});
      // Retain the first video time base across all subtitle tracks.
      if (index.subtitles.length) index.anchor??=subtitleAnchor(ts,window.earliest-index.origin);
      report({n:i,start,end,bytes:ts.length,hevc:index.hevc});
      return ts;
    }));
    // Join the video request at the seek target before reserving a subtitle
    // worker. Loading segment zero here would force a second, distant read.
    if (track && index.anchor==null) {
      // HLS.js may start the subtitle playlist one segment before the
      // video. Join only a pending neighbor with this exact signed key.
      const i=[n,n+1,n-1].find(j=>results.pending.has(videoKey(j))) ?? n;
      const ts=await video(i);
      // Cached bytes can outlive the metadata with the open GOP's earliest
      // PTS. In that case the first HEVC segment has an unambiguous anchor.
      if (!index.hevc) index.anchor??=subtitleAnchor(ts,index.segments[i].start-index.origin);
      if (index.anchor==null) index.anchor=subtitleAnchor(await video(0));
    }
    const body=track ? await results.get(timeline+':'+name,client.signal,shared=>schedule(shared,async signal=>{
      if (index.indexedTextTracks.includes(track)) {
        const text=await indexedText(signal);
        if (text) return text;
      }
      const early=await earlierText(index,span,track,(a,b)=>read(a,b,signal));
      const current=await readSpan(span,signal);
      return vtt(subtitleCues(early.length?[...early,current]:current,index,track),index,span);
    })) : await video(n);
    send(track?'text/vtt; charset=utf-8':'video/mp2t',body);
    // Cache hits and readers sharing another request's mux skipped the hook.
    warmNext();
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
    if (event.large) console.info('MKV scaled',event.rendition,event.elapsed,'ms',event.bytes,'bytes');
    if (event.hevc) console.info('MKV HEVC copy',event.bytes,'bytes');
  },{preload:true,windows:process.env.VIOLET_MKV_WINDOWS!=='0'});
  http.createServer(handler).listen(Number(process.env.PORT || 8097),process.env.BIND || '127.0.0.1');
}
