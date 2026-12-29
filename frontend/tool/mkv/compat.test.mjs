// Local synthetic movie fixtures only. No network access outside loopback.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {once} from 'node:events';
import {setTimeout as delay} from 'node:timers/promises';
import {mkdtemp,readFile,rm} from 'node:fs/promises';
import {createServer} from 'node:http';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {readIndex, packetWindow} from './index.mjs';
import {createHandler, compactSpan, plan} from './service.mjs';
import {mux} from './mux.mjs';
import {movieDemuxer,compatibilityLevel} from './fallback.mjs';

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
  {name:'AVI with MPEG-4 and PCM',encoder:'mpeg4',legacy:'avi',sound:'pcm_s16le'},
  {name:'WMV with WMV2 and WMA',encoder:'wmv2',legacy:'wmv',sound:'wmav2'},
];

function ff(args,input) {
  return execFileSync('ffmpeg',['-v','error','-nostdin',...args],{input,windowsHide:true});
}

async function fixture(file,{encoder,tenBit,multi,silent,noCues,sound='aac',legacy}) {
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
    ...(legacy?['-vf',"drawbox=0:0:32:32:black:fill,drawbox=0:0:32:32:white:fill:enable='gte(t,4)'"]:[]),
    '-c:v',encoder,...(options[encoder]??[]),'-pix_fmt',tenBit?'yuv420p10le':'yuv420p',
    '-threads:v','2','-g','50','-c:a',sound,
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

test('large AVC clusters use bounded windows with a signed small-block fallback',{skip:!enabled},async t=>{
  const dir=await mkdtemp(join(tmpdir(),'violet-windows-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const file=join(dir,'window.mkv');
  ff(['-f','lavfi','-i','testsrc2=size=960x540:rate=25:duration=20',
    '-f','lavfi','-i','sine=frequency=880:sample_rate=48000:duration=20',
    '-c:v','libx264','-threads:v','3','-crf','21','-preset','ultrafast',
    '-g','100','-keyint_min','100','-sc_threshold','0','-bf','2',
    '-pix_fmt','yuv420p','-c:a','aac','-ac','2','-b:a','160k',
    '-avoid_negative_ts','disabled',file]);
  const data=await readFile(file);
  const MiB=1<<20;
  const {cues}=await readIndex((a,b)=>data.subarray(a,b),data.length);
  const first=cues[0].offset;
  const lengths=[];
  let mode='ok', busy=0, peak=0, denied=false;
  const origin=await listen(t,async (req,res)=>{
    assert.equal(req.url,path);
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    if(denied) return res.writeHead(403).end();
    const len=b-a+1;
    if(a>=first && a<cues.at(-1).offset){
      lengths.push(len);
      assert(len<=2*MiB);
      busy+=len>=MiB?2:1;
      peak=Math.max(peak,busy);
      await delay(10);
      busy-=len>=MiB?2:1;
      if(a===first && len>=MiB){
        if(mode==='transient') return res.writeHead(504).end();
        if(mode==='overload') return res.writeHead(503,{'Retry-After':'15'}).end();
        if(mode==='denial') return res.writeHead(403).end();
      }
    }
    const etag=mode==='changed' && len>=MiB?'"new"':'"original"';
    res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${data.length}`,ETag:etag}).end(data.subarray(a,b+1));
  });
  const fetchFrom=async windows=>{
    const base=await listen(t,createHandler(origin,undefined,{windows}));
    return n=>fetch(base+prefix+'v-'+n+'.ts'+path);
  };
  const read=async (get,n)=>{
    const response=await get(n);
    assert.equal(response.status,200);
    return Buffer.from(await response.arrayBuffer());
  };
  const legacy=await fetchFrom(false);
  const start=await read(legacy,0);
  const baseline=lengths.length;
  const seek=await read(legacy,2);
  lengths.length=0;
  const current=await fetchFrom(true);
  const pair=await Promise.all([read(current,0),read(current,0)]);
  assert(pair.every(buf=>buf.equals(start)));
  assert(lengths.some(n=>n>=MiB) && lengths.length<baseline/2);
  t.diagnostic(JSON.stringify({firstSegmentDataReads:{baseline,windows:lengths.length}}));
  assert((await read(current,2)).equals(seek));
  assert(peak<=4);
  lengths.length=0;
  denied=true;
  assert.equal((await current(0)).status,403);
  assert.equal(lengths.length,0);
  denied=false;
  mode='transient';
  const retry=await fetchFrom(true);
  assert((await read(retry,0)).equals(start));
  assert(lengths.some(n=>n<=128*1024));
  lengths.length=0;
  assert((await read(retry,2)).equals(seek));
  assert(lengths.length>0 && lengths.every(n=>n<=128*1024));
  for(const [kind,status] of [['overload',503],['denial',403],['changed',409]]){
    mode=kind;
    lengths.length=0;
    assert.equal((await (await fetchFrom(true))(0)).status,status);
    assert(lengths.every(n=>n>=MiB));
  }
});

test('legacy containers require explicit opt-in and exact binary headers',async t=>{
  const avi=Buffer.from('RIFF....AVI ');
  const asf=Buffer.from('3026b2758e66cf11a6d900aa0062ce6c','hex');
  assert.equal(movieDemuxer(avi,true),'avi');
  assert.equal(movieDemuxer(asf,true),'asf');
  assert.equal(movieDemuxer(avi),undefined);
  assert.equal(movieDemuxer(asf),undefined);
  let data;
  let version=0;
  const origin=await listen(t,(req,res)=>{
    assert.equal(req.url,path);
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${data.length}`,
      'ETag':`"test-${version}"`}).end(data.subarray(a,b+1));
  });
  for(const legacyVideo of [false,true]) {
    const front=await listen(t,createHandler(origin,undefined,{legacyVideo}));
    for(const head of [
      ...(legacyVideo?[]:[avi,asf]),avi.subarray(0,11),asf.subarray(0,15),
      Buffer.from('RIFF....WAVE'),Buffer.from('RIFF....AVIX'),Buffer.from('RIFX....AVI '),
      Buffer.from('3026b2758e66cf11a6d900aa0062ce6d','hex'),
      Buffer.from('1a45dfa3874282847765626d','hex'), // EBML with WebM document type
      Buffer.from('<ASX version="3.0">'),Buffer.from('#EXTM3U'),Buffer.from('....ftypisom')
    ]) {
      data=head;
      version++;
      const response=await fetch(front+prefix+'master.m3u8'+path);
      assert.equal(response.status,422);
      await response.body.cancel();
    }
  }
});

test('only oversized Matroska transcodes select the bounded HD level',()=>{
  const movie={compat:true,demuxer:'matroska',width:3840,height:2160};
  assert.equal(compatibilityLevel(movie).name,'hd');
  for(const fields of [{compat:false},{demuxer:'mov'},{demuxer:'avi'},{width:1920,height:1080}]) {
    assert.equal(compatibilityLevel({...movie,...fields}),undefined);
  }
});

test('HEVC opt-in copies open GOPs, including leading frames, on an independent signed timeline',{skip:!enabled},async t=>{
  if (!ff(['-encoders']).toString().includes(' libx265 ')) return t.skip('x265 unavailable');
  const dir=await mkdtemp(join(tmpdir(),'violet-hevc-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const file=join(dir,'open.mkv');
  ff(['-f','lavfi','-i','testsrc2=size=320x180:rate=24:duration=9',
    '-f','lavfi','-i','sine=sample_rate=48000:duration=9',
    '-f','srt','-i','pipe:0','-map','0:v','-map','1:a','-map','2:s','-c:s','srt',
    '-c:v','libx265','-pix_fmt','yuv420p10le','-preset','ultrafast',
    '-threads:v','1','-x265-params','log-level=error:pools=1:frame-threads=1:open-gop=1:keyint=96:min-keyint=96:scenecut=0:bframes=3:b-adapt=0',
    '-c:a','aac','-ac','2','-metadata:s:s:0','NUMBER_OF_FRAMES=1',file],Buffer.from(
      '1\n00:00:03,990 --> 00:00:08,450\nacross two boundaries\n\n'));
  const data=await readFile(file);
  let access=true,requests=0;
  const origin=await listen(t,(req,res)=>{
    requests++;
    assert.equal(req.url,path);
    if (!access) return res.writeHead(403).end();
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${data.length}`,ETag:'"hevc"'}).end(data.subarray(a,b+1));
  });
  const reports=[];
  const front=await listen(t,createHandler(origin,r=>reports.push(r)));
  const get=(name,grant=path)=>fetch(front+prefix+name+grant);
  for(const name of ['hevc-master.m3u8','hevc-v-0.ts','hevc-hd.m3u8',
    'text-adaptive.m3u8','text-hd.m3u8','text-smooth.m3u8','text-cc-3.m3u8','text-s-3-1.vtt']) {
    assert.equal((await get(name,path.replace('/violet_mkv/','/direct/'))).status,404);
  }
  for(const name of ['text-hd-1.ts','text-master.m3u8','text-video.m3u8','hevc-text-hd.m3u8']) {
    assert.equal((await get(name)).status,404);
  }
  assert.equal(requests,0);
  for (const name of ['hevc-master.m3u8','hevc-external.m3u8']) {
    const text=await (await get(name)).text();
    assert(text.includes('RESOLUTION=320x180'));
    assert(text.includes('#EXT-X-SESSION-DATA:DATA-ID="wiki.violet.video",VALUE="hevc-copy"'));
    assert(text.includes(prefix+'hevc-video.m3u8'+path));
  }
  const list=await (await get('hevc-video.m3u8')).text();
  const parts=[];
  for (const n of [1,0,2]) {
    const name='hevc-v-'+n+'.ts';
    assert(list.includes(prefix+name+path));
    const r=await get(name);
    assert.equal(r.status,200);
    parts[n]=Buffer.from(await r.arrayBuffer());
  }
  const digest=(bytes,format)=>ff(['-xerror','-f',format,'-i','pipe:0','-map','0:v:0',
    '-pix_fmt','yuv420p10le','-fps_mode','passthrough','-f','hash','-hash','sha256','pipe:1'],bytes).toString();
  // Each HLS segment has independent TS continuity counters. Demux each
  // separately, then decode the elementary stream continuously across CRAs.
  const pictures=parts.map(ts=>ff(['-xerror','-f','mpegts','-i','pipe:0',
    '-map','0:v:0','-c:v','copy','-f','hevc','pipe:1'],ts));
  assert.equal(digest(Buffer.concat(pictures),'hevc'),digest(data,'matroska'));
  // Exercise compact pre-roll with a real open GOP without generating
  // a 50 MiB file in every test run. The first two intervals each span
  // four seconds and the tail of an open GOP includes leading pictures.
  const ix=plan(await readIndex((a,b)=>data.subarray(a,b),data.length,{allowHevc:true}));
  assert.equal(ix.segments.length,3);
  assert.deepEqual(ix.indexedTextTracks,[3]);
  // An unrelated leading video segment establishes the common time base.
  // A long cue in the next cluster must also be found on the last segment.
  for (const scenario of ['complete','damaged','denied']) {
    let inspect=false;
    const reads=[];
    const subOrigin=await listen(t,(req,res)=>{
      assert.equal(req.url,path);
      const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
      const length=b-a+1;
      const inspectCue=inspect && length>1;
      if (inspectCue) {
        reads.push(length);
        if (scenario==='denied') return res.writeHead(403).end();
      }
      const invalid=inspectCue && scenario==='damaged' && length<=512;
      res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${data.length}`,ETag:'"hevc"'})
        .end(invalid?Buffer.alloc(length):data.subarray(a,b+1));
    });
    const subFront=await listen(t,createHandler(subOrigin));
    const requested=await fetch(subFront+prefix+'hevc-v-0.ts'+path);
    assert.equal(requested.status,200);
    await requested.arrayBuffer();
    inspect=true;
    const response=await fetch(subFront+prefix+'hevc-s-3-2.vtt'+path);
    if (scenario==='denied') {
      assert.equal(response.status,403);
      assert.equal(reads.length,1);
      continue;
    }
    assert.equal(response.status,200);
    assert.match(await response.text(),/across two boundaries/);
    assert(reads.length>0);
    if (scenario==='complete') assert(reads.reduce((a,b)=>a+b,0)<=768);
    else assert(reads.some(n=>n>512));
  }
  const compact=[];
  for (const [n,span] of ix.segments.entries()) {
    const from=ix.cues[n].offset, to=ix.cues[n+1]?.offset??ix.end;
    assert(to>from);
    const bytes=await compactSpan({...span,core:{from,to}},ix,cuts=>data.subarray(cuts[0],cuts.at(-1)));
    const w=packetWindow(bytes,ix,span.start,span.end,span.preStart);
    const ts=await mux(ix.header,w.data,ix.origin,span.start,span.end,AbortSignal.timeout(15000),w.skip);
    const picture=ff(['-xerror','-f','mpegts','-i','pipe:0',
      '-map','0:v:0','-c:v','copy','-f','hevc','pipe:1'],ts);
    assert.deepEqual(picture,pictures[n]);
    compact.push(picture);
  }
  assert.equal(digest(Buffer.concat(compact),'hevc'),digest(data,'matroska'));
  const codec=bytes=>execFileSync('ffprobe',['-v','error','-f','mpegts','-i','pipe:0',
    '-select_streams','v:0','-show_entries','stream=codec_name','-of','csv=p=0'],
    {input:bytes,windowsHide:true}).toString().trim().split(/\s+/)[0];
  assert.equal(codec(parts[1]),'hevc');
  const master=await (await get('master.m3u8')).text();
  assert(master.includes('TYPE=SUBTITLES'));
  assert(master.includes(prefix+'cc-3.m3u8'+path));
  assert(!master.includes('hevc-'));
  assert(!(await (await get('external.m3u8')).text()).includes('TYPE=SUBTITLES'));
  const subtitles=await (await get('cc-3.m3u8')).text();
  assert(subtitles.includes('#EXTINF:4.096000,'));
  const before=reports.length;
  for(const i of [2,0,1]) {
    const name='s-3-'+i+'.vtt';
    assert(subtitles.includes(prefix+name+path));
    const response=await get(name);
    assert.equal(response.status,200);
    assert.match(response.headers.get('content-type'),/^text\/vtt/);
    const text=await response.text();
    assert(text.includes('MPEGTS:90000'));
    assert(text.includes('00:00:03.990 --> 00:00:08.450\nacross two boundaries'),text);
  }
  assert.equal(reports.length,before,'subtitle requests must not invoke video encoding');
  for(const level of ['smooth','hd','adaptive']){
    const captioned=await (await get('text-'+level+'.m3u8')).text();
    assert(captioned.includes(prefix+'text-cc-3.m3u8'+path));
    const levels=level==='adaptive'?['smooth','hd']:[level];
    assert.equal(captioned.split('SUBTITLES="text"').length-1,levels.length);
    for(const variant of levels)assert(captioned.includes(prefix+variant+'.m3u8'+path));
    const ordinary=await (await get(level+'.m3u8')).text();
    assert(!ordinary.includes('TYPE=SUBTITLES'));
    assert(ordinary.includes(level==='adaptive'?'#EXT-X-STREAM-INF':'#EXTINF:'));
  }
  const track=await (await get('text-cc-3.m3u8')).text();
  assert(track.includes(prefix+'text-s-3-1.vtt'+path));
  assert.equal(await (await get('text-s-3-1.vtt')).text(),await (await get('s-3-1.vtt')).text());
  assert.equal(reports.length,before);
  assert.equal((await get('s-1-0.vtt')).status,404);
  assert.equal(codec(Buffer.from(await (await get('v-1.ts')).arrayBuffer())),'h264');
  access=false;
  for(const name of ['hevc-master.m3u8','hevc-v-1.ts','v-1.ts','cc-3.m3u8','s-3-1.vtt',
    'text-hd.m3u8','text-cc-3.m3u8','text-s-3-1.vtt']) {
    assert.equal((await get(name)).status,403);
  }
});

test('large HEVC fallback scales seek and opening segments and reauthorizes HD reuse',{skip:!enabled},async t=>{
  if (!ff(['-encoders']).toString().includes(' libx265 ')) return t.skip('x265 unavailable');
  const dir=await mkdtemp(join(tmpdir(),'violet-large-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const file=join(dir,'large.mkv');
  ff(['-f','lavfi','-i','color=size=2048x1152:rate=8:duration=6',
    '-f','lavfi','-i','sine=sample_rate=48000:duration=6','-c:v','libx265',
    '-pix_fmt','yuv420p10le','-preset','ultrafast','-g','8','-threads:v','1',
    '-x265-params','log-level=error:pools=1:frame-threads=1','-c:a','aac',file]);
  const data=await readFile(file);
  let access=true;
  const origin=await listen(t,(req,res)=>{
    assert.equal(req.url,path);
    if (!access) return res.writeHead(403).end();
    const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
    res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${data.length}`}).end(data.subarray(a,b+1));
  });
  const jobs=[];
  const front=await listen(t,createHandler(origin,e=>{if(e.compat)jobs.push(e.rendition);}));
  const get=name=>fetch(front+prefix+name+path);
  for(const name of ['master.m3u8','external.m3u8']) {
    const text=await (await get(name)).text();
    assert(text.includes('BANDWIDTH=2200000,RESOLUTION=1280x720'));
    assert(text.includes('#EXT-X-SESSION-DATA:DATA-ID="wiki.violet.video",VALUE="avc-encode"'));
    assert(text.includes(prefix+'video.m3u8'+path));
  }
  const list=await (await get('video.m3u8')).text();
  const parts=[];
  for(const [name,width,height] of [['v-1.ts',1280,720],['v-0.ts',1280,720],['hd-0.ts',1280,720],['smooth-0.ts',854,480]]) {
    if (name.startsWith('v-')) assert(list.includes(prefix+name+path));
    const response=await get(name);
    assert.equal(response.status,200);
    const input=Buffer.from(await response.arrayBuffer());
    const {streams}=JSON.parse(execFileSync('ffprobe',['-v','error','-f','mpegts','-i','pipe:0',
      '-show_entries','stream=codec_name,width,height','-of','json'],{input,windowsHide:true}));
    assert.deepEqual(streams.map(s=>s.codec_name),['h264','aac']);
    assert.deepEqual([streams[0].width,streams[0].height],[width,height]);
    if(name.startsWith('v-')) parts.unshift(input);
  }
  // Independently encoded segments reset their PES counters. Strict
  // demuxers must still accept the transition, including trimmed AAC.
  const wanted=new Set([256,257]), next=parts[1];
  for(let i=0;i<next.length&&wanted.size;i+=188){
    const pid=next.readUInt16BE(i+1)&8191;
    if(!wanted.delete(pid)) continue;
    assert((next[i+3]&32)&&next[i+4]>0&&(next[i+5]&128),'counter reset on PID '+pid);
  }
  assert.equal(wanted.size,0);
  ff(['-xerror','-f','mpegts','-i','pipe:0','-map','0:v','-map','0:a',
    '-threads','1','-f','null','-'],Buffer.concat(parts));
  assert.deepEqual(jobs,['hd','hd','smooth']);
  access=false;
  for(const name of ['v-0.ts','hd-0.ts','smooth-0.ts']) assert.equal((await get(name)).status,403);
});

test('movie compatibility playback through the signed alias',{skip:!enabled},async t=>{
  const dir=await mkdtemp(join(tmpdir(),'violet-compat-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const encoders=ff(['-encoders']).toString();
  for (const item of cases) {
    await t.test(item.name,{skip:!encoders.includes(' '+item.encoder+' ')},async t=>{
      const data=await fixture(join(dir,item.name+'.'+(item.legacy??'mkv')),item);
      let access=true;
      const origin=await listen(t,(req,res)=>{
        if (!access || req.url!==path) return res.writeHead(403).end();
        const [,a,b]=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range).map(Number);
        assert(a<=b && b<data.length);
        res.writeHead(206,{'Content-Range':`bytes ${a}-${b}/${data.length}`}).end(data.subarray(a,b+1));
      });
      if (item.legacy) {
        const disabled=await listen(t,createHandler(origin,undefined,{legacyVideo:false}));
        const refused=await fetch(disabled+prefix+'master.m3u8'+path);
        assert.equal(refused.status,422);
        await refused.body.cancel();
      }
      const front=await listen(t,createHandler(origin,event=>{
        if (event.status>=500) t.diagnostic(event.reason);
      },{legacyVideo:!!item.legacy}));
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
        const bytes=Buffer.from(await part.arrayBuffer());
        checkSegment(bytes,n,item.silent);
        if (item.legacy) {
          // Verify the decoded picture changed too, not just the output PTS.
          const patch=ff(['-f','mpegts','-i','pipe:0','-map','0:v','-frames:v','1',
            '-vf','crop=16:16:8:8','-pix_fmt','gray','-f','rawvideo','pipe:1'],bytes);
          assert.equal(patch.length,16*16);
          assert(patch.every(pixel=>n===0?pixel<20:pixel>235));
        }
      }
      access=false;
      assert.equal((await get('v-0.ts')).status,403);
    });
  }
});
