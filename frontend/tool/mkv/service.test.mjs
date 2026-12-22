import {strict as assert} from 'node:assert';
import test from 'node:test';
import {createServer} from 'node:http';
import {once} from 'node:events';
import {open} from 'node:fs/promises';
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

test('cold 600 s seek, one worker per segment, permissions on cache hits', {skip:!input}, async t=>{
  const f=await open(input);
  t.after(()=>f.close());
  const {size}=await f.stat();
  let access=true, total=0, probes=0;
  const events=[];
  const origin=await listen(t,async (req,res)=>{
    if (!access || req.url!==path) return res.writeHead(403).end();
    assert.equal(req.headers.authorization,undefined);
    assert.equal(req.headers.cookie,undefined);
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    if (!a && !b) probes++;
    const data=Buffer.alloc(b-a+1);
    assert.equal((await f.read(data,0,data.length,a)).bytesRead,data.length);
    total+=data.length;
    res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${size}`});
    res.end(data);
  });
  const front=await listen(t,createHandler(origin,e=>events.push(e)));
  const get=part=>fetch(front+prefix+part+path,{headers:{Cookie:'synthetic=only',Authorization:'synthetic'}});
  const master=await (await get('master.m3u8')).text();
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
  assert.deepEqual(await pair[0].arrayBuffer(),await pair[1].arrayBuffer());
  assert.equal(events.length,1);
  assert.equal(events[0].start,596.596);
  assert.equal(events[0].end,600.6);
  assert(total<size*0.03);
  assert.equal(probes,5);
  t.diagnostic(JSON.stringify({size,metadata,coldSeekBytes:total,probes,job:events[0]}));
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
