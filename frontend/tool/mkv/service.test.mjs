import {strict as assert} from 'node:assert';
import test from 'node:test';
import {createServer} from 'node:http';
import {once} from 'node:events';
import {open} from 'node:fs/promises';
import {setTimeout as delay} from 'node:timers/promises';
import {readIndex} from './index.mjs';
import {subtitleAnchor} from './mux.mjs';
import {createHandler} from './service.mjs';

const input=process.env.MKV_FIXTURE;
const prefix='/api/violet-mkv/v1/';
const path='/api/playback-providers/room/alist/version/files/violet_mkv/0?sig=synthetic%2B&uid=actor&exp=2000000000';
async function listen(t,handler){
  const srv=createServer(handler);
  srv.listen(0,'127.0.0.1');
  await once(srv,'listening');
  t.after(()=>{srv.closeAllConnections();srv.close()});
  return 'http://127.0.0.1:'+srv.address().port;
}

test('only the signed alias goes to the provider; no direct file, URL or redirect',async t=>{
  const requests=[];
  const origin=await listen(t,(req,res)=>{
    requests.push(req.url);
    res.writeHead(302,{Location:'/unexpected'}).end();
  });
  const front=await listen(t,createHandler(origin));
  for (const url of [path.replace('/violet_mkv/','/direct/'),path+'&url=invalid',path.replace('sig=','sig=bad&sig=')]){
    assert.equal((await fetch(front+prefix+'master.m3u8'+url)).status,404);
  }
  assert.equal(requests.length,0);
  assert.equal((await fetch(front+prefix+'master.m3u8'+path)).status,502);
  assert.deepEqual(requests,[path]);
});

test('an origin without exact Range support fails closed',async t=>{
  const origin=await listen(t,(_,res)=>res.end('not a range'));
  const front=await listen(t,createHandler(origin));
  assert.equal((await fetch(front+prefix+'master.m3u8'+path)).status,502);
});

test('a transient 503 retries only the same range once and honors denial',async t=>{
  const responses=[503,403,503,503,429];
  const calls=[];
  const origin=await listen(t,(req,res)=>{
    calls.push([req.url,req.headers.range]);
    res.writeHead(responses.shift() ?? 500).end();
  });
  const front=await listen(t,createHandler(origin));
  for(const status of [403,503,429]) {
    assert.equal((await fetch(front+prefix+'master.m3u8'+path)).status,status);
  }
  assert.deepEqual(calls,Array(5).fill([path,'bytes=0-0']));
});

// Playlists need the Matroska index only. Put Chinese last so truncating
// the advertised tracks would also drop the preferred language.
function subtitleIndex(count) {
  function el(hex,...parts) {
    const data=Buffer.concat(parts.map(p=>Buffer.isBuffer(p)?p:Buffer.from(p)));
    const size=Buffer.alloc(2);
    size.writeUInt16BE(0x4000+data.length);
    return Buffer.concat([Buffer.from(hex,'hex'),size,data]);
  }
  const duration=Buffer.alloc(8);
  duration.writeDoubleBE(4000);
  const info=el('1549a966',el('4489',duration));
  const track=(id,type,codec,extra)=>el('ae',el('d7',[id]),el('83',[type]),el('86',codec),extra);
  const tracks=el('1654ae6b',
    track(1,1,'V_MPEG4/ISO/AVC',el('63a2',[1,100,0,31])),
    track(2,2,'A_EAC3',el('e1',el('9f',[6]))),
    ...Array.from({length:count},(_,i)=>
      track(i+3,17,'S_TEXT/UTF8',el('22b59c',i===count-1?'zho':'eng'))));
  const offset=Buffer.alloc(2);
  const cues=()=>el('1c53bb6b',el('bb',el('b3',[0]),el('b7',el('f7',[1]),el('f1',offset))));
  offset.writeUInt16BE(info.length+tracks.length+cues().length);
  return Buffer.concat([el('1a45dfa3',el('4282','matroska')),
    el('18538067',info,tracks,cues(),el('1f43b675',el('e7',[0])))]);
}

const bareTag='0123456789abcdef0123456789abcdef';
const modified='Sun, 27 Dec 2026 02:00:00 GMT';

test('a non-strong ETag cannot hide a changed Last-Modified',async t=>{
  const zh=subtitleIndex(1), en=Buffer.from(zh);
  en.write('eng',en.indexOf('zho'));
  const newer='Sun, 27 Dec 2026 02:01:00 GMT';
  let probe,body,deny=false,reads=0,checks=0;
  const origin=await listen(t,(req,res)=>{
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    if(!b) checks++;
    else reads++;
    if(deny) return res.writeHead(403).end();
    const [etag,date,data]=b?body:probe;
    const headers={'Content-Range':`bytes ${a}-${b}/${data.length}`};
    if(etag) headers.ETag=etag;
    if(date) headers['Last-Modified']=date;
    res.writeHead(206,headers).end(data.subarray(a,b+1));
  });
  const host=await listen(t,createHandler(origin));
  const get=async (version,extra,{status=200,actual=version,source=path}={})=>{
    probe=version;
    body=actual;
    deny=status===403;
    const before=[checks,reads];
    const reply=await fetch(host+prefix+'master.m3u8'+source);
    const text=await reply.text();
    assert.equal(reply.status,status);
    assert.deepEqual([checks,reads],[before[0]+1,before[1]+extra]);
    if(status===200) assert(text.includes(version[2]===zh?'LANGUAGE="zh"':'LANGUAGE="en"'));
  };
  const first=[bareTag,modified,zh], next=[bareTag,newer,en];
  await get(first,1);
  await get(first,0);
  await get(first,0,{status:403});
  await get(next,1);
  await get(next,0);
  await get(first,0);

  // A changed header between authorization and the read must not fill either cache.
  const source=path.replace('synthetic','another');
  await get(first,1,{source,status:409,actual:next});
  await get(next,1,{source});
  await get(next,0,{source});
  await get(first,1,{source});

  // Match the slice proxy's literal comparison, even for equivalent HTTP dates.
  await get([bareTag,'Sunday, 27-Dec-26 02:00:00 GMT',zh],1);
  await get([bareTag,null,zh],1);
  await get(['W/"v1"',modified,zh],1);
  await get(['W/"v1"',newer,en],1);
  await get([null,newer,en],1);
  await get([null,null,zh],1);
  await get([null,null,zh],0);
  await get(['"v1"',modified,en],1);
  await get(['"v1"',newer,en],0);
});

test('an interrupted validated range resumes only its missing tail, at most once',async t=>{
  const data=subtitleIndex(27);
  const cut=Math.floor(data.length/3);
  const end=data.length-1;
  for (const [mode,status,resume] of [
    ['recover',200,true],['changed',409,true],['denied',403,true],
    ['wrong offset',502,true],['interrupted again',502,true],['busy',503,true],
    ['weak tag',502,false],['modified only',502,false],['no length',502,false],
    ['bare tag with date',502,false],['retry after',502,false],
  ]) {
    await t.test(mode,async t=>{
      const reads=[];
      const origin=await listen(t,async (req,res)=>{
        assert.equal(req.url,path);
        const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
        reads.push([a,b]);
        if(a===cut && mode==='denied') return res.writeHead(403).end();
        if(a===cut && mode==='busy') return res.writeHead(503).end();
        const start=a===cut && mode==='wrong offset'?a-1:a;
        const headers={'Content-Range':`bytes ${start}-${b}/${data.length}`};
        if(mode==='bare tag with date') Object.assign(headers,{ETag:bareTag,'Last-Modified':modified});
        else if(mode==='modified only') headers['Last-Modified']=modified;
        else headers.ETag=mode==='weak tag'?'W/"v1"':a===cut && mode==='changed'?'"v2"':'"v1"';
        if(mode!=='no length') headers['Content-Length']=b-a+1;
        if(mode==='retry after') headers['Retry-After']='20';
        res.writeHead(206,headers);
        if(b && (!a || mode==='interrupted again')){
          res.write(data.subarray(a,a+cut));
          await delay(20);
          return res.destroy();
        }
        res.end(data.subarray(a,b+1));
      });
      const host=await listen(t,createHandler(origin));
      const reply=await fetch(host+prefix+'master.m3u8'+path);
      assert.equal(reply.status,status);
      const text=await reply.text();
      if(status===200) assert.match(text,/LANGUAGE="zh",DEFAULT=YES/);
      assert.deepEqual(reads,[[0,0],[0,end],...(resume?[[cut,end]]:[])]);
    });
  }
});

for (const count of [27,32,33]) {
  test(`HLS subtitle track limit: ${count} text tracks`,async t=>{
    const data=subtitleIndex(count);
    const origin=await listen(t,(req,res)=>{
      const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
      res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${data.length}`}).end(data.subarray(a,b+1));
    });
    const front=await listen(t,createHandler(origin));
    const get=name=>fetch(front+prefix+name+path);
    const response=await get('master.m3u8');
    assert.equal(response.status,200);
    const master=await response.text();
    const subs=master.split('\n').filter(line=>line.startsWith('#EXT-X-MEDIA:TYPE=SUBTITLES'));
    assert.equal(subs.length,Math.min(count,32));
    const last=count+2;
    const preferred=subs.filter(line=>line.includes('DEFAULT=YES'));
    assert.equal(preferred.length,1);
    assert.match(preferred[0],/LANGUAGE="zh"/);
    assert(preferred[0].includes(`URI="${prefix}cc-${last}.m3u8${path}"`));
    const playlist=await get(`cc-${last}.m3u8`);
    assert.equal(playlist.status,200);
    assert((await playlist.text()).includes(`${prefix}s-${last}-0.vtt${path}`));
  });
}

test('cold 600 s seek, one worker per segment, permissions on cache hits', {skip:!input}, async t=>{
  const f=await open(input);
  t.after(()=>f.close());
  const {size}=await f.stat();
  let access=true, total=0, probes=0;
  let stall=-1, active=0, peak=0;
  const events=[], reads=[];
  async function slice(a,z){
    const data=Buffer.alloc(z-a);
    assert.equal((await f.read(data,0,data.length,a)).bytesRead,data.length);
    return data;
  }
  const {cues,end}=await readIndex(slice,size);
  const at=i=>cues[i]?.offset ?? end;
  // Segment 149 needs clusters 148..150. Compare the exact intervals,
  // including both cluster cuts and provider boundaries, in any arrival order.
  function checkReads(limit,until=151){
    const expected=[];
    function span(a,z){
      for(let p=(Math.floor(a/limit)+1)*limit;p<z;p+=limit){
        expected.push([a,p]);
        a=p;
      }
      expected.push([a,z]);
    }
    span(0,65536);
    for(let i=148;i<until;i++) span(at(i),at(i+1));
    span(end,size);
    assert.deepEqual(reads.slice().sort(([a],[b])=>a-b),expected);
  }
  const origin=await listen(t,async (req,res)=>{
    if (!access || req.url!==path) {
      assert.equal(req.headers.range,'bytes=0-0');
      return res.writeHead(403).end();
    }
    assert.equal(req.headers.authorization,undefined);
    assert.equal(req.headers.cookie,undefined);
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    if (!a && !b) probes++;
    else reads.push([a,b+1]);
    if(stall>=0 && a>=at(148) && a<end){
      peak=Math.max(peak,++active);
      res.once('close',()=>active--);
      if(a===stall) return; // Let the actual job timeout abort this request.
      await delay(20);
    }
    const data=await slice(a,b+1);
    total+=data.length;
    res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${size}`});
    res.end(data);
  });
  const front=await listen(t,createHandler(origin,e=>events.push(e)));
  const get=part=>fetch(front+prefix+part+path,{headers:{Cookie:'synthetic=only',Authorization:'synthetic'}});
  const master=await (await get('master.m3u8')).text();
  assert(master.includes('#EXT-X-SESSION-DATA:DATA-ID="wiki.violet.video",VALUE="avc-copy"'));
  assert.match(master,/LANGUAGE="zh",DEFAULT=YES/);
  assert.match(master,/LANGUAGE="en"/);
  const external=await (await get('external.m3u8')).text();
  assert.doesNotMatch(external,/SUBTITLES/);
  const list=await (await get('video.m3u8')).text();
  assert(list.includes(prefix+'v-149.ts'+path));
  assert.equal(events.length,0);
  const metadata=total;
  assert(metadata<100000);
  const pair=await Promise.all([get('v-149.ts'),get('v-149.ts')]);
  for (const r of pair){
    assert.equal(r.status,200);
    assert.equal(r.headers.get('content-type'),'video/mp2t');
    assert.match(r.headers.get('cache-control'),/no-store/);
  }
  const segment=await pair[0].arrayBuffer();
  assert.deepEqual(segment,await pair[1].arrayBuffer());
  assert.equal(events.length,1);
  assert.equal(events[0].start,596.596);
  assert.equal(events[0].end,600.6);
  assert(total<size*0.03);
  assert.equal(probes,5);
  checkReads(128<<10);
  t.diagnostic(JSON.stringify({size,metadata,coldSeekBytes:total,probes,job:events[0]}));
  await t.test('a cold subtitle seek shares the target video instead of reading the head GOPs',async t=>{
    const reference=await listen(t,createHandler(origin));
    const head=Buffer.from(await (await fetch(reference+prefix+'v-0.ts'+path)).arrayBuffer());
    const expected=await (await fetch(reference+prefix+'s-3-149.vtt'+path)).text();
    assert(expected.includes('MPEGTS:'+subtitleAnchor(head)+'\n'));
    assert.match(expected,/中文 596\.596/);
    // A timeline mismatch must still use the original head mapping.
    assert.equal(subtitleAnchor(Buffer.from(segment),1),null);
    for(const concurrent of [false,true]) {
      reads.length=0;
      const jobs=[];
      const cold=await listen(t,createHandler(origin,e=>jobs.push(e.n)));
      const request=part=>fetch(cold+prefix+part+path);
      const subtitle=request('s-3-149.vtt').then(r=>r.text());
      if(!concurrent) await subtitle;
      const video=await request('v-149.ts');
      assert.equal(await subtitle,expected);
      assert.deepEqual(await video.arrayBuffer(),segment);
      assert.deepEqual(jobs,[149]);
      checkReads(128<<10);
    }
    const jobs=[];
    const joined=await listen(t,createHandler(origin,e=>jobs.push(e.n)));
    await (await fetch(joined+prefix+'v-150.ts'+path)).arrayBuffer();
    assert.equal(await (await fetch(joined+prefix+'s-3-149.vtt'+path)).text(),expected);
    assert.deepEqual(jobs,[150]);
  });
  await t.test('small provider ranges reassemble the same cold segment',async t=>{
    const rangeBytes=65536;
    assert(reads.some(([a,z])=>z-a>rangeBytes));
    reads.length=0;
    // A separate handler starts with empty index, byte and segment caches.
    const limited=await listen(t,createHandler(origin,undefined,{rangeBytes}));
    const response=await fetch(limited+prefix+'v-149.ts'+path);
    assert.equal(response.status,200);
    assert.deepEqual(await response.arrayBuffer(),segment);
    checkReads(rangeBytes);
  });
  await t.test('a timed-out part is the only read on an authorized retry',async t=>{
    reads.length=0;
    const retry=await listen(t,createHandler(origin,undefined,{jobMs:1000}));
    const request=()=>fetch(retry+prefix+'v-149.ts'+path);
    stall=at(149);
    assert.equal((await request()).status,504);
    assert.equal(peak,4);
    checkReads(128<<10);
    const failed=reads.find(([a])=>a===stall);
    reads.length=0;
    stall=-1;
    access=false;
    assert.equal((await request()).status,403);
    assert.deepEqual(reads,[]);
    access=true;
    const response=await request();
    assert.equal(response.status,200);
    assert.deepEqual(await response.arrayBuffer(),segment);
    assert.deepEqual(reads,[failed]);
  });
  await t.test('a failed segment releases stalled sibling ranges before the job deadline',async t=>{
    const held=new Set();
    let denied=false;
    const upstream=await listen(t,async (req,res)=>{
      const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
      if(a>=at(148) && a<at(151)){
        held.add(res);
        res.once('close',()=>held.delete(res));
        // Fail only when the other three I/O slots are already occupied.
        if(held.size===4 && !denied){
          denied=true;
          res.writeHead(403).end();
        }
        return;
      }
      const data=await slice(a,b+1);
      res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${size}`}).end(data);
    });
    const gateway=await listen(t,createHandler(upstream,undefined,{jobMs:10000}));
    const get=n=>fetch(gateway+prefix+'v-'+n+'.ts'+path);
    assert.equal((await get(149)).status,403);
    await t.waitFor(()=>assert.equal(held.size,0),{timeout:1000});
    assert.equal((await get(12)).status,200);
  });
  await t.test('idle preload reads just the next cluster and reuses it after authorization',async t=>{
    reads.length=0;
    const jobs=[];
    const warm=await listen(t,createHandler(origin,e=>jobs.push(e.n ?? e.status),{preload:true}));
    const request=n=>fetch(warm+prefix+'v-'+n+'.ts'+path);
    assert.deepEqual(await (await request(149)).arrayBuffer(),segment);
    await t.waitFor(()=>assert(reads.some(([,z])=>z===at(152))));
    checkReads(128<<10,152);
    assert.deepEqual(jobs,[149]);
    access=false;
    assert.equal((await request(150)).status,403);
    access=true;
    const next=await request(150);
    assert.equal(next.status,200);
    assert((await next.arrayBuffer()).byteLength>0);
    await t.waitFor(()=>assert(reads.some(([,z])=>z===end)));
    checkReads(128<<10,153);
    assert.deepEqual(jobs,[149,403,150]);
  });
  await t.test('seek and disconnect cancel only unneeded provider reads',async t=>{
    let hold=at(151), closed=0, authorizations=0;
    const held=[];
    const upstream=await listen(t,async (req,res)=>{
      const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
      if (!a && !b) authorizations++;
      const send=async ()=>{
        const data=await slice(a,b+1);
        res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${size}`}).end(data);
      };
      if(a!==hold) return send();
      res.once('close',()=>{if(!res.writableFinished) closed++;});
      held.push(send);
    });
    const warm=await listen(t,createHandler(upstream,undefined,{preload:true}));
    const getVideo=(base,n,signal)=>fetch(base+prefix+'v-'+n+'.ts'+path,{signal});
    assert.deepEqual(await (await getVideo(warm,149)).arrayBuffer(),segment);
    await t.waitFor(()=>assert.equal(held.length,1));
    const seek=await getVideo(warm,12);
    assert.equal(seek.status,200);
    await seek.arrayBuffer();
    await t.waitFor(()=>assert.equal(closed,1));

    hold=at(149);
    const fresh=await listen(t,createHandler(upstream));
    const one=new AbortController();
    const obsolete=getVideo(fresh,149,one.signal);
    await t.waitFor(()=>assert.equal(held.length,2));
    one.abort();
    await assert.rejects(obsolete,{name:'AbortError'});
    await t.waitFor(()=>assert.equal(closed,2));

    const two=new AbortController();
    const first=getVideo(fresh,149,two.signal);
    await t.waitFor(()=>assert.equal(held.length,3));
    const previous=authorizations;
    const second=getVideo(fresh,149);
    await t.waitFor(()=>assert.equal(authorizations,previous+1));
    await delay(40);
    two.abort();
    await assert.rejects(first,{name:'AbortError'});
    await delay(40);
    assert.equal(closed,2);
    hold=-1;
    await held[2]();
    assert.deepEqual(await (await second).arrayBuffer(),segment);
    assert.deepEqual(await (await getVideo(fresh,149)).arrayBuffer(),segment);
    assert.equal(held.length,3);
    assert.equal(closed,2);

    // HLS.js can start subtitles one segment behind a still-pending video.
    // It should borrow that video's clock without muxing a second segment.
    hold=at(151);
    const jobs=[];
    const joined=await listen(t,createHandler(upstream,e=>jobs.push(e.n)));
    const pending=getVideo(joined,150);
    await t.waitFor(()=>assert.equal(held.length,4));
    const before=authorizations;
    const caption=fetch(joined+prefix+'s-3-149.vtt'+path).then(r=>r.text());
    await t.waitFor(()=>assert.equal(authorizations,before+1));
    hold=-1;
    await held[3]();
    assert.equal((await pending).status,200);
    assert.match(await caption,/中文 596\.596/);
    assert.deepEqual(jobs,[150]);
  });
  assert.equal((await get('v-153.ts')).status,404);
  assert.equal((await get('s-999-149.vtt')).status,404);
  assert.equal((await fetch(front+prefix+'v-149.ts'+path.replace('actor','other'))).status,403);
  access=false;
  for(const part of ['master.m3u8','video.m3u8','v-149.ts','s-3-149.vtt']) {
    assert.equal((await get(part)).status,403);
  }
  assert.equal(events.filter(e=>e.n!==undefined).length,1);
});

test('cold seek inside a caption that started several GOPs earlier', {skip:!input}, async t=>{
  const f=await open(input);
  t.after(()=>f.close());
  const {size}=await f.stat();
  let bytes=0;
  const origin=await listen(t,async (req,res)=>{
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    const data=Buffer.alloc(b-a+1);
    assert.equal((await f.read(data,0,data.length,a)).bytesRead,data.length);
    bytes+=data.length;
    res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${size}`}).end(data);
  });
  const front=await listen(t,createHandler(origin));
  const get=n=>fetch(front+prefix+`s-3-${n}.vtt`+path).then(r=>r.text());
  const inside=await get(78);
  assert.match(inside,/00:05:00.000 --> 00:05:16.800\n中文 300/);
  assert.doesNotMatch(await get(80),/中文 300/);
  assert(bytes<size*0.07);
  t.diagnostic(JSON.stringify({inside,bytes}));
});
