import {strict as assert} from 'node:assert';
import {execFileSync} from 'node:child_process';
import {once} from 'node:events';
import {mkdtemp,readFile,rm} from 'node:fs/promises';
import {createServer} from 'node:http';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {test} from 'node:test';
import {Cache,createHandler} from './service.mjs';

test('only a touched block survives pressure from the next segment', async () => {
  for (const touch of [true,false]) {
    const cache=new Cache(4,60000);
    const signal=new AbortController().signal;
    const read=(key,touch)=>cache.get(key,signal,async()=>Buffer.alloc(2),undefined,touch);
    const head=await read('header');
    await read('first');
    assert.equal(await read('header',touch),head);
    await read('next');
    assert.equal((await read('header'))===head,touch);
    assert.equal(cache.bytes,4);
  }
});

test('a moved block expires on time even behind a newer, unexpired block', async t => {
  let now=100;
  t.mock.method(Date,'now',()=>now);
  const cache=new Cache(4,100);
  const signal=new AbortController().signal;
  const read=key=>cache.get(key,signal,async()=>Buffer.alloc(2),undefined,true);
  const head=await read('header');
  now=150;
  const media=await read('media');
  now=199;
  assert.equal(await read('header'),head);
  now=200;
  assert.notEqual(await read('header'),head);
  assert.equal(await read('media'),media);
  assert.equal(cache.bytes,4);
});

test('a disconnected waiter leaves immediately while a shared fill continues', async () => {
  const cache=new Cache(4,60000);
  const cancelled=new AbortController();
  const active=new AbortController();
  const gate=Promise.withResolvers();
  let shared;
  const first=cache.get('segment',cancelled.signal,signal=>{
    shared=signal;
    return gate.promise;
  });
  const second=cache.get('segment',active.signal,()=>assert.fail('duplicate encode'));
  const finished=assert.rejects(first,{name:'AbortError'}).then(()=>'aborted');
  cancelled.abort();
  try {
    assert.equal(await Promise.race([finished,new Promise(resolve=>setImmediate(resolve))]),'aborted');
    assert.equal(shared.aborted,false);
  } finally {
    gate.resolve(Buffer.of(1));
    await finished;
  }
  assert.deepEqual(await second,Buffer.of(1));
  assert.equal(cache.bytes,1);
  assert.equal(cache.pending.size,0);
});

test('a completed encode can be reused only after an independent, matching file grant',{
  skip:!process.env.MKV_FIXTURE && process.env.MKV_COMPAT_TEST!=='1',
},async t=>{
  const dir=await mkdtemp(join(tmpdir(),'violet-render-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const file=join(dir,'tiny.mkv');
  execFileSync('ffmpeg',['-v','error','-nostdin','-f','lavfi','-i','testsrc2=size=160x90:rate=12:duration=6',
    '-c:v','libx264','-threads:v','1','-g','12','-preset','ultrafast',file],{windowsHide:true});
  const data=await readFile(file);
  const listen=async handler=>{
    const server=createServer(handler);
    server.listen(0,'127.0.0.1');
    await once(server,'listening');
    t.after(()=>{server.closeAllConnections();server.close()});
    return 'http://127.0.0.1:'+server.address().port;
  };
  const group='0123456789abcdef'.repeat(4);
  const reference={scope:group,tag:group.slice(0,32),date:'Tue, 01 Jan 2019 00:00:00 GMT'};
  const overrides=new Map(), checks=[], jobs=[];
  const origin=await listen((req,res)=>{
    const viewer=new URL(req.url,'http://localhost').searchParams.get('uid');
    const {denied,scope,tag,date}={...reference,...overrides.get(viewer)};
    const fileScope=req.url.includes('/alist/other-file/')?'e'.repeat(64):scope;
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    const probe=a===0 && b===0;
    assert.equal(req.headers['x-violet-render-scope'],probe?'1':undefined);
    if(probe)checks.push(viewer);
    if(denied)return res.writeHead(403).end();
    res.writeHead(206,{
      'Content-Range':`bytes ${a}-${b}/${data.length}`,
      ...(probe && fileScope && {'X-Violet-Render-Scope':fileScope}),
      ...(tag && {'ETag':tag}),
      ...(date && {'Last-Modified':date}),
    }).end(data.subarray(a,b+1));
  });
  const host=await listen(createHandler(origin,event=>{if(event.compat)jobs.push(event)}));
  const get=(uid,name='hd-0.ts',room='room',version='snapshot-'+uid)=>fetch(
    host+'/api/violet-mkv/v1/'+name+'/api/playback-providers/'+room+'/alist/'+version+
    '/files/violet_mkv/0?sig=synthetic'+uid+'&uid='+uid+'&exp=2000000000',
    {headers:{'X-Violet-Render-Scope':group}},
  );
  const bytes=async(...args)=>{
    const response=await get(...args);
    assert.equal(response.status,200);
    assert.equal(response.headers.get('x-violet-render-scope'),null);
    return Buffer.from(await response.arrayBuffer());
  };
  // Two viewers get different snapshot versions for the same resource.
  // Warm the two independent metadata entries before racing the encoder.
  await Promise.all(['a','b'].map(id=>bytes(id,'adaptive.m3u8')));
  checks.length=0;
  const [a,b]=await Promise.all([bytes('a'),bytes('b')]);
  assert.deepEqual(checks.sort(),['a','b']);
  assert.deepEqual(a,b);
  assert.equal(jobs.length,1);
  const before=checks.length;
  await bytes('a');
  overrides.set('b',{denied:true});
  assert.equal((await get('b')).status,403);
  assert.deepEqual(checks.slice(before),['a','b']);
  assert.equal(jobs.length,1);
  overrides.delete('b');
  await bytes('b','hd-1.ts');
  await bytes('b','smooth-0.ts');
  await bytes('b','hd-0.ts','another');
  await bytes('b','hd-0.ts','room','other-file');
  assert.equal(jobs.length,5);
  // The incoming public header never supplies the group. On an old
  // provider or ambiguous validators, two grants need two encodes.
  for(const [i,change] of [
    {scope:null},{scope:'invalid'},{scope:group+','+group},
    {tag:'W/"'+reference.tag+'"'},{tag:'"opaque"'},{tag:null},
    {date:null},{date:'not a date'},
  ].entries()){
    const names=['x'+i,'y'+i];
    const start=jobs.length;
    for(const name of names){overrides.set(name,change);await bytes(name)}
    await bytes(names[1]);
    assert.equal(jobs.length,start+2,'private case '+i);
  }
  for(const change of [{scope:'f'.repeat(64)},{tag:'"'+group+'"'},{date:'Wed, 02 Jan 2019 00:00:00 GMT'}]){
    const start=jobs.length;
    for(const name of ['a','b']){overrides.set(name,change);await bytes(name)}
    assert.equal(jobs.length,start+1);
  }
});
