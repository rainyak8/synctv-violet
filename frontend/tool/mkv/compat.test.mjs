// Local synthetic Matroska fixtures only. No network access outside loopback.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {once} from 'node:events';
import {mkdtemp,readFile,rm} from 'node:fs/promises';
import {createServer} from 'node:http';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {readIndex} from './index.mjs';
import {createHandler} from './service.mjs';

const enabled=process.env.MKV_COMPAT_TEST==='1' || !!process.env.MKV_FIXTURE;
const path='/api/playback-providers/test/alist/v1/files/violet_mkv/0?sig=synthetic&uid=one&exp=2000000000';
const prefix='/api/violet-mkv/v1/';
const cases=[
  {name:'HEVC',encoder:'libx265'},
  {name:'HEVC Main 10',encoder:'libx265',tenBit:true},
  {name:'VP9',encoder:'libvpx-vp9'},
  {name:'AV1',encoder:'libaom-av1'},
  {name:'AVC without Cues',encoder:'libx264',noCues:true},
  {name:'HEVC with a default second audio track',encoder:'libx265',multi:true},
  {name:'AVC without audio',encoder:'libx264',silent:true},
];

function ff(args,input) {
  return execFileSync('ffmpeg',['-v','error','-nostdin',...args],{input,windowsHide:true});
}

async function fixture(file,{encoder,tenBit,multi,silent,noCues}) {
  const options={
    'libx264':['-preset','ultrafast'],
    'libx265':['-preset','ultrafast','-x265-params','log-level=error:pools=1:frame-threads=1'],
    'libvpx-vp9':['-deadline','realtime','-cpu-used','8'],
    'libaom-av1':['-usage','realtime','-cpu-used','8'],
  };
  ff(['-f','lavfi','-i','testsrc2=size=192x108:rate=25:duration=7',
    ...(silent?[]:['-f','lavfi','-i','sine=frequency=880:sample_rate=48000:duration=7']),
    ...(multi?['-f','lavfi','-i','sine=frequency=330:sample_rate=48000:duration=7']:[]),
    '-map','0:v',...(multi?['-map','2:a']:[]),...(silent?[]:['-map','1:a']),
    '-c:v',encoder,...options[encoder],'-pix_fmt',tenBit?'yuv420p10le':'yuv420p',
    '-threads:v','2','-g','50','-c:a','aac',
    ...(multi?['-disposition:a:0','0','-disposition:a:1','default']:[]),file]);
  const data=await readFile(file);
  if (noCues) {
    // Preserve the known duration and segment length, replacing only the
    // trailing cue table with an equal-size EBML Void.
    const {end}=await readIndex((a,b)=>data.subarray(a,b),data.length);
    assert.equal(data.readUInt32BE(end),0x1c53bb6b);
    data.fill(0,end);
    data[end]=0xec;
    data.writeUInt32BE(0x10000000+data.length-end-5,end+1);
  }
  return data;
}

async function listen(t,handler) {
  const server=createServer(handler);
  server.listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(()=>{server.closeAllConnections();server.close()});
  return 'http://127.0.0.1:'+server.address().port;
}

function checkSegment(data,n,silent) {
  const input=['-f','mpegts','-i','pipe:0'];
  const {streams,packets}=JSON.parse(execFileSync('ffprobe',['-v','error',...input,
    '-show_entries','stream=codec_name,width,height,pix_fmt,channels,sample_rate:packet=stream_index,pts_time,flags',
    '-of','json'],{input:data,windowsHide:true}));
  assert.deepEqual(streams.map(s=>s.codec_name),silent?['h264']:['h264','aac']);
  assert.deepEqual([streams[0].width,streams[0].height,streams[0].pix_fmt],[192,108,'yuv420p']);
  const first=packets.find(p=>p.stream_index===0);
  assert(first.flags.includes('K'));
  const start=1+4.096*n;
  assert(Math.abs(+first.pts_time-start)<0.041,`video starts at ${first.pts_time}, expected ${start}`);
  if (silent) return;
  assert.equal(streams[1].channels,2);
  assert.equal(+streams[1].sample_rate,48000);
  const audio=packets.find(p=>p.stream_index===1);
  assert(Math.abs(+audio.pts_time-start)<0.0001);
  const pcm=ff([...input,'-map','0:a','-t','2','-f','s16le','pipe:1'],data);
  let cycles=0;
  for(let i=24000;i<72000;i++) {
    if (pcm.readInt16LE(i*4)>=0 && pcm.readInt16LE(i*4-4)<0) cycles++;
  }
  assert(Math.abs(cycles-880)<=2,`expected default 880 Hz track, got ${cycles} Hz`);
}

test('MKV compatibility playback through the signed alias',{skip:!enabled},async t=>{
  const dir=await mkdtemp(join(tmpdir(),'violet-compat-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const encoders=ff(['-encoders']).toString();
  for (const item of cases) {
    await t.test(item.name,{skip:!encoders.includes(' '+item.encoder+' ')},async t=>{
      const data=await fixture(join(dir,item.name+'.mkv'),item);
      let access=true;
      const origin=await listen(t,(req,res)=>{
        if (!access || req.url!==path) return res.writeHead(403).end();
        const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
        assert(a<=b && b<data.length);
        res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${data.length}`}).end(data.subarray(a,b+1));
      });
      const front=await listen(t,createHandler(origin,event=>{
        if (event.status>=500) t.diagnostic(event.reason);
      }));
      const get=part=>fetch(front+prefix+part+path);
      const master=await get('master.m3u8');
      assert.equal(master.status,200);
      assert((await master.text()).includes(prefix+'video.m3u8'+path));
      const response=await get('video.m3u8');
      assert.equal(response.status,200);
      const list=await response.text();
      assert.match(list,/#EXT-X-ENDLIST/);
      // Start cold in the middle, then seek back to the beginning.
      for (const n of [1,0]) {
        const name='v-'+n+'.ts';
        assert(list.includes(prefix+name+path));
        const part=await get(name);
        assert.equal(part.status,200);
        assert.equal(part.headers.get('content-type'),'video/mp2t');
        checkSegment(Buffer.from(await part.arrayBuffer()),n,item.silent);
      }
      access=false;
      assert.equal((await get('v-0.ts')).status,403);
    });
  }
});
