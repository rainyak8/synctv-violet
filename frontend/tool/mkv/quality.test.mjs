// These tests never contact an external server. Both origin and gateway use
// temporary loopback ports and short, generated fixtures.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {once} from 'node:events';
import {mkdtemp,readFile,rm} from 'node:fs/promises';
import {createServer} from 'node:http';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {createHandler} from './service.mjs';
import {isMp4,renditionRate} from './fallback.mjs';

const enabled=process.env.MKV_COMPAT_TEST==='1' || !!process.env.MKV_FIXTURE;
const prefix='/api/violet-mkv/v1/';
const direct='/api/playback-providers/room/alist/version/files/direct/0?sig=synthetic%2B&uid=actor&exp=2000000000';
const mkv=direct.replace('/direct/','/violet_mkv/');

async function listen(t,handler) {
  const server=createServer(handler);
  server.listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(()=>{server.closeAllConnections();server.close()});
  return 'http://127.0.0.1:'+server.address().port;
}

test('quality playlists and segments only accept exact signed files',async t=>{
  let requests=0;
  const origin=await listen(t,(req,res)=>{
    requests++;
    assert.equal(req.headers.authorization,undefined);
    assert.equal(req.headers.cookie,undefined);
    assert.equal(req.headers['x-violet-direct'],undefined);
    assert.equal(req.headers.range,'bytes=0-0');
    res.writeHead(403).end();
  });
  const host=await listen(t,createHandler(origin));
  for (const url of [
    'adaptive.m3u8'+direct.replace('/direct/','/proxy/'),
    'hd.m3u8'+direct.replace('/0?','/1?'),
    'smooth-0.ts'+direct.replace('/alist/','/http/'),
    'hd-0.ts'+direct.replace('uid=','uid=guest&uid='),
    'smooth.m3u8'+direct+'&url=other',
    'hd.m3u8'+direct.replace('?sig=synthetic%2B&','?'),
    'smooth-0.ts'+direct.replace('exp=2000000000','exp=none'),
    'master.m3u8'+direct,'external.m3u8'+direct,'v-1.ts'+direct,
    'adaptive-0.ts'+mkv,'hd--1.ts'+mkv,'other.m3u8'+mkv,
  ]) assert.equal((await fetch(host+prefix+url)).status,404);
  assert.equal(requests,0);
  for(const path of [direct,mkv]) {
    for(const part of ['adaptive.m3u8','hd.m3u8','smooth-0.ts']){
      const r=await fetch(host+prefix+part+path,{
        headers:{Authorization:'Bearer test',Cookie:'test=1','X-Violet-Direct':'1'}
      });
      assert.equal(r.status,403);
      assert.equal(r.headers.get('cache-control'),'private, no-store');
    }
  }
  assert.equal(requests,6);
});

test('MP4 input requires the ISO file type box and a movie brand',async t=>{
  assert.equal(renditionRate({avg_frame_rate:'24000/1001',r_frame_rate:'1000/1'}),'24000/1001');
  assert.equal(renditionRate({avg_frame_rate:'0/0',r_frame_rate:'24/1'}),'24/1');
  assert.equal(renditionRate({avg_frame_rate:'12288/1',r_frame_rate:'1/0'}),'25/1');
  assert.equal(renditionRate({avg_frame_rate:'24/1:other=1'}),'25/1');
  assert(isMp4(Buffer.from('\x00\x00\x00\x10ftypM4V \x00\x00\x00\x00')));
  const wrong=[
    '....ftypisom','\x00\x00\x00\x10ftypavif....','\x00\x00\x00\x10ftypqt  ....',
    '\x00\x00\x00\x20ftypmp42....','\x00\x00\x00\x0bftypmp41....',
    'RIFF....AVI ', '#EXTM3U\n', '<html>bad</html>'
  ];
  let data;
  const origin=await listen(t,(req,res)=>{
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    res.writeHead(206,{'Content-Range':'bytes '+a+'-'+b+'/'+data.length}).end(data.subarray(a,b+1));
  });
  const host=await listen(t,createHandler(origin,undefined,{legacyVideo:true}));
  for(const [i,item] of wrong.entries()){
    data=Buffer.from(item);
    assert.equal(isMp4(data),false);
    const url=host+prefix+'adaptive.m3u8'+direct.replace('actor','actor'+i);
    assert.equal((await fetch(url)).status,422);
  }
});

function run(command,args,input) {
  return execFileSync(command,['-v','error',...args],{input,windowsHide:true,maxBuffer:4<<20});
}

function check(bytes,level,n) {
  const options=['-f','mpegts','-i','pipe:0'];
  const {streams,packets}=JSON.parse(run('ffprobe',[...options,'-show_entries',
    'stream=codec_name,width,height:packet=stream_index,pts,flags','-of','json'],bytes));
  assert.deepEqual(streams.map(s=>s.codec_name),['h264','aac']);
  assert.equal(streams[0].height,level==='smooth'?480:720);
  assert.equal(streams[0].width,level==='smooth'?854:1280);
  const video=packets.filter(p=>p.stream_index===0);
  const audio=packets.filter(p=>p.stream_index===1);
  assert(video[0].flags.includes('K'));
  const first=90000+192*1920*n;
  assert(Math.abs(video[0].pts-first)<=3750);
  // Container timestamps use different units (1/12288 s vs 1/1000 s).
  // Keep every 24 fps presentation interval within MKV's 1 ms precision.
  assert(video.length>=97 && video.length<=99);
  for (const [i,p] of video.entries()) {
    assert(Math.abs(p.pts-video[0].pts-i*3750)<=90);
  }
  assert.equal(audio.length,192);
  for (const [i,p] of audio.entries()) assert.equal(p.pts,first+i*1920);
  assert(bytes.length*8/4.096<(level==='smooth'?1100000:2200000));
  // Decode a marker too. A faulty seek could relabel the wrong frames
  // with perfect PTS values.
  const image=run('ffmpeg',[...options,'-map','0:v','-frames:v','1',
    '-vf','crop=16:16:8:8','-pix_fmt','gray','-f','rawvideo','pipe:1'],bytes);
  assert.equal(image.length,256);
  assert(image.every(p=>n===1?p>220:p<30));
  return audio.at(-1).pts+1920;
}

for(const [kind,path] of [['mp4',direct],['mkv',mkv]]) {
  test(kind+' quality switching preserves presentation timestamps, picture and authorization',
    {skip:!enabled},async t=>{
      const dir=await mkdtemp(join(tmpdir(),'violet-quality-'));
      t.after(()=>rm(dir,{recursive:true,force:true}));
      const target=join(dir,'generated.'+kind);
      run('ffmpeg',['-nostdin','-f','lavfi','-i','testsrc2=size=1280x720:rate=24:duration=13',
        '-f','lavfi','-i','sine=frequency=700:sample_rate=48000:duration=13',
        '-vf',"drawbox=0:0:80:80:black:fill,drawbox=0:0:80:80:white:fill:enable='between(t,4,8)'",
        '-c:v','libx264','-threads:v','2','-preset','ultrafast','-pix_fmt','yuv420p',
        '-g','48','-keyint_min','48','-bf','2','-c:a','aac',target]);
      const data=await readFile(target);
      let allow=true,probes=0,reads=0;
      const opening=new Set();
      const origin=await listen(t,(req,res)=>{
        if (!allow) return res.writeHead(403).end();
        const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
        assert(a<=b && b<data.length);
        if(!b) probes++;
        else reads++;
        if(a>=128*1024 && b<1024*1024) opening.add([a/1024,(b+1)/1024].join('-'));
        res.writeHead(206,{'Content-Range':'bytes '+a+'-'+b+'/'+data.length,ETag:'"generated"'}).end(data.subarray(a,b+1));
      });
      const jobs=[];
      const host=await listen(t,createHandler(origin,event=>{
        if (event.status>=500) t.diagnostic(event.reason);
        if (event.rendition) jobs.push([event.rendition,event.n]);
      }));
      assert.equal((await fetch(host+prefix+'smooth.m3u8'+(kind==='mp4'?mkv:direct))).status,422);
      const get=async name=>{
        const res=await fetch(host+prefix+name+path);
        assert.equal(res.status,200);
        return name.endsWith('.ts')?Buffer.from(await res.arrayBuffer()):res.text();
      };
      const master=await get('adaptive.m3u8');
      const children=master.split('\n').filter(s=>s.startsWith('/'));
      assert.deepEqual(children,['smooth','hd'].map(v=>prefix+v+'.m3u8'+path));
      assert.match(master,/RESOLUTION=854x480/);
      assert.match(master,/RESOLUTION=1280x720/);
      const low=await get('smooth.m3u8');
      const high=await get('hd.m3u8');
      assert(low.includes(prefix+'smooth-0.ts'+path));
      assert.match(low,/#EXT-X-ENDLIST/);
      const withoutDurations=s=>s.replaceAll(/#EXTINF:[\d.]+,/g,'#EXTINF:,');
      assert.equal(withoutDurations(high.replaceAll('hd-','smooth-')),withoutDurations(low));
      const ends=s=>{
        let end=0;
        return [...s.matchAll(/#EXTINF:([\d.]+),/g)].map(([,d])=>end+=Number(d));
      };
      const lo=ends(low),hi=ends(high);
      assert.equal(lo.length,hi.length);
      assert(Math.abs(lo.at(-1)-hi.at(-1))<1e-9);
      for(let i=0;i<lo.length-1;i++){
        // Chrome's MSE end time may be a microsecond below the AAC
        // boundary. On a cold switch hls.js must select segment i+1.
        assert(hi[i]<=lo[i]-1e-6);
        assert(lo[i]-hi[i]<1/90000);
      }
      const cold=await Promise.all([get('smooth-2.ts'),get('smooth-2.ts')]);
      assert(cold[0].equals(cold[1]));
      assert.deepEqual(jobs,[['smooth',2]]);
      check(cold[0],'smooth',2);
      const one=await get('hd-1.ts');
      const zero=await get('smooth-0.ts');
      assert.equal(check(zero,'smooth',0),90000+192*1920);
      assert.equal(check(one,'hd',1),90000+384*1920);
      const same=await get('smooth-1.ts');
      check(same,'smooth',1);
      assert(!same.equals(one));
      if(kind==='mp4'){
        await t.test('a validated MP4 opening fits the four existing read slots',async t=>{
          opening.clear();
          const merged=await listen(t,createHandler(origin,undefined,{windows:true}));
          const reply=await fetch(merged+prefix+'smooth-0.ts'+path);
          assert.equal(reply.status,200);
          assert(Buffer.from(await reply.arrayBuffer()).equals(zero));
          assert.deepEqual([...opening].sort(),['128-256','256-512','512-768','768-1024']);
        });
      }
      const before={reads,probes};
      assert((await get('hd-1.ts')).equals(one));
      assert.equal(reads,before.reads);
      assert.equal(probes,before.probes+1);
      allow=false;
      for (const name of ['adaptive.m3u8','smooth.m3u8','hd-1.ts']) {
        assert.equal((await fetch(host+prefix+name+path)).status,403);
      }
      assert.equal(reads,before.reads);
    });
}
