// End-to-end offline media checks for make_fixture.sh. Only the original
// synthetic file is read. No derivative movie is written to disk.
import assert from 'node:assert/strict';
import {execFileSync,spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {once} from 'node:events';
import {open,writeFile} from 'node:fs/promises';
import {createReadStream} from 'node:fs';
import {createServer} from 'node:http';
import {resolve} from 'node:path';
import {createHandler} from './service.mjs';

assert.equal(process.argv.length,4,'usage: node verify.mjs FIXTURE/source.mkv EVIDENCE_DIRECTORY');
const input = resolve(process.argv[2]), output = resolve(process.argv[3],'av.json');
const path = '/api/playback-providers/test/alist/v1/files/violet_mkv/0?sig=alpha&uid=one&exp=2000000000';
const prefix = '/api/violet-mkv/v1/';
const local = ['-v','error','-protocol_whitelist','file','-f','matroska','-i',input];
const pipe = ['-v','error','-protocol_whitelist','pipe'];
const transport = [...pipe,'-f','mpegts','-i','pipe:0'];
const clock = 90000, lead = clock, rate = 48000, seconds = 612;
const round = n => +n.toFixed(4);

async function digest() {
  const h = createHash('sha256');
  for await (const chunk of createReadStream(input)) h.update(chunk);
  return h.digest('hex');
}

async function listen(handler) {
  const http = createServer(handler);
  // Synchronous FFmpeg probes can stall the event loop between range reads.
  http.keepAliveTimeout = 120000;
  http.listen(0,'127.0.0.1');
  await once(http,'listening');
  return {origin:'http://127.0.0.1:'+http.address().port,close:()=>http.close()};
}

function sourceFrames() {
  const {frames} = JSON.parse(execFileSync('ffprobe',[
    ...local,'-select_streams','v:0','-show_entries','frame=key_frame,best_effort_timestamp_time','-of','json',
  ],{maxBuffer:8<<20}));
  assert.equal(frames.length,Math.ceil(seconds*24000/1001));
  return frames;
}

// Each fragment must be independently decodable. Compare all three decoded
// planes in presentation order. Also demux ADTS for continuous AAC playback.
function decode(ts) {
  const {streams,frames} = JSON.parse(execFileSync('ffprobe',[
    ...transport,'-show_entries','stream=codec_name,channels,sample_rate,time_base:frame=media_type,best_effort_timestamp,key_frame,nb_samples','-of','json',
  ],{input:ts}));
  assert.deepEqual(streams.map(s=>[s.codec_name,s.time_base]),[['h264','1/90000'],['aac','1/90000']]);
  assert.equal(streams[1].channels,2);
  assert.equal(+streams[1].sample_rate,rate);
  const r = spawnSync('ffmpeg',[
    '-xerror',...transport,'-map','0:v','-fps_mode','passthrough','-pix_fmt','yuv420p','-f','rawvideo','pipe:1',
    '-map','0:a','-c:a','copy','-f','adts','pipe:3',
  ],{input:ts,stdio:['pipe','pipe','pipe','pipe'],maxBuffer:8<<20});
  assert.equal(r.status,0,String(r.stderr));
  const pictures = frames.filter(f=>f.media_type==='video');
  const audio = frames.filter(f=>f.media_type==='audio');
  assert.equal(r.stdout.length,pictures.length*160*90*3/2);
  return {pictures,audio,yuv:r.stdout,aac:r.output[3]};
}

function checkChannel(pcm,edges,ch) {
  let minRms=1,minTone4ms=1,maxQuietRms=0,maxAvMs=0,maxPulseMs=0,minHz=Infinity,maxHz=0;
  const near600=[]; let minToneAt, maxPulseAt, startupOnsetMs;
  for (let s=0; s<seconds; s++) {
    let a=-1,b=-1,tone=0,short=0,quiet=0,prev=0,cycles=0,first=0,last=0;
    for (let i=0; i<rate; i++) {
      const v=pcm.readInt16LE((s*rate+i)*4+ch*2)/32768;
      if (i<rate*0.9 && Math.abs(v)>0.032) {
        if (a<0) a=i;
        b=i+1;
      }
      if (i>=rate*0.05 && i<rate*0.25) {
        tone+=v*v;
        if (v>=0 && prev<0) {
          if (!first) first=i;
          else cycles++;
          last=i;
        }
      }
      // PTS can be continuous while independently encoded AAC windows
      // have audible dropouts. Test 4 ms windows throughout each pulse.
      if (i<rate*0.296) {
        short+=v*v;
        if ((i+1)%192===0) {
          if ((s>0 || i+1-192>=1024) && Math.sqrt(short/192)<minTone4ms) {
            minTone4ms=Math.sqrt(short/192);
            minToneAt=s*1000+(i+1)/48-4;
          }
          short=0;
        }
      }
      if (i>=rate*0.35 && i<rate*0.95) quiet+=v*v;
      prev=v;
    }
    assert(a>=0,'missing pulse at second '+s);
    const hz=cycles*rate/(last-first);
    minHz=Math.min(minHz,hz);
    maxHz=Math.max(maxHz,hz);
    minRms=Math.min(minRms,Math.sqrt(tone/(0.2*rate)));
    maxQuietRms=Math.max(maxQuietRms,Math.sqrt(quiet/(0.6*rate)));
    // A cold AAC decoder has no previous MDCT overlap. Bound that one
    // onset separately, but always include it in measured A/V error.
    if (s===0) startupOnsetMs=a/48;
    const delta=1000*Math.max(s ? a : 0,Math.abs(b-14400))/rate;
    if (delta > maxPulseMs) { maxPulseMs=delta; maxPulseAt={second:s,a,b}; }
    const audio=[s*1000+a/48,s*1000+b/48], video=edges.slice(2*s,2*s+2);
    maxAvMs=Math.max(maxAvMs,...audio.map((ms,i)=>Math.abs(ms-video[i])));
    if (s>=599 && s<=601) near600.push({second:s,audioMs:audio.map(round),videoMs:video});
  }
  return {minRms:round(minRms),minTone4ms:round(minTone4ms),maxQuietRms:round(maxQuietRms),minHz:round(minHz),maxHz:round(maxHz),
    startupOnsetMs:round(startupOnsetMs),minToneAt,maxPulseAt,maxPulseMs:round(maxPulseMs),maxAvMs:round(maxAvMs),near600};
}

async function verify(origin) {
  const reference=sourceFrames();
  const yuvHash=createHash('sha256'), adts=[], edges=[], starts=[];
  let time=0,count=0,samples=0,prev=false,lastAudio=null,maxGapTicks=0,maxVideoDelta=0;
  async function get(uri) {
    const r=await fetch(origin+uri,{redirect:'error'});
    assert.equal(r.status,200,uri.split('/')[4]);
    return r;
  }
  const playlist=await (await get(prefix+'video.m3u8'+path)).text();
  const lines=playlist.split('\n');
  assert(lines.includes('#EXT-X-ENDLIST'));
  for (let i=0; i<lines.length; i++) {
    if (!lines[i].startsWith('#EXTINF:')) continue;
    const n=starts.length;
    assert.equal(lines[i+1],prefix+'v-'+n+'.ts'+path);
    const ts=Buffer.from(await (await get(lines[i+1])).arrayBuffer());
    const {pictures,audio,yuv,aac}=decode(ts);
    const first=pictures[0].best_effort_timestamp-lead;
    assert.equal(pictures[0].key_frame,1);
    assert.equal(first,time,'first frame != EXTINF sum at segment '+n);
    assert(audio.length>0);
    starts.push({n,video:first/clock,audio:(audio[0].best_effort_timestamp-lead)/clock});
    time+=Math.round(parseFloat(lines[i].slice(8))*clock);
    for (const [j,f] of pictures.entries()) {
      const frame=reference[count++];
      const pts=f.best_effort_timestamp-lead;
      assert.equal(f.key_frame,frame.key_frame);
      maxVideoDelta=Math.max(maxVideoDelta,Math.abs(pts-Math.round(+frame.best_effort_timestamp_time*clock)));
      const flash=yuv[j*21600+45*160+80]>128;
      if (prev!==flash && pts<seconds*clock) edges.push(pts/90);
      prev=flash;
    }
    for (const f of audio) {
      const pts=f.best_effort_timestamp-lead;
      if (lastAudio!==null) maxGapTicks=Math.max(maxGapTicks,Math.abs(pts-lastAudio-1920));
      assert.equal(pts,samples*clock/rate,'AAC discontinuity at '+n);
      assert.equal(f.nb_samples,1024);
      samples+=1024;
      lastAudio=pts;
    }
    yuvHash.update(yuv);
    adts.push(aac);
  }
  assert.equal(starts.length,153);
  assert.equal(starts[149].video,596.596);
  assert.equal(starts[150].video,600.6);
  assert.equal(count,reference.length);
  assert.equal(edges.length,2*seconds);
  const original=execFileSync('ffmpeg',['-xerror',...local,'-map','0:v','-fps_mode','passthrough','-pix_fmt','yuv420p','-f','hash','-hash','sha256','pipe:1'],{encoding:'utf8'}).trim().split('=')[1];
  const yuv420pSha256=yuvHash.digest('hex');
  assert.equal(yuv420pSha256,original);
  const pcm=execFileSync('ffmpeg',['-xerror',...pipe,'-f','aac','-i','pipe:0','-f','s16le','pipe:1'],
    {input:Buffer.concat(adts),maxBuffer:128<<20});
  assert.equal(pcm.length,4*samples);
  assert(samples/rate>=time/clock && samples/rate-time/clock<1024/rate);
  return {
    segments:starts.length,frames:count,videoSeconds:time/clock,yuv420pSha256,
    maxVideoPtsErrorTicks:maxVideoDelta,maxAacGapOrOverlapTicks:maxGapTicks,clock,
    audioSamples:samples,audioSeconds:samples/rate,audioRate:rate,segmentStarts:starts.slice(148,152),
    pulsesPerChannel:seconds,left:checkChannel(pcm,edges,0),right:checkChannel(pcm,edges,1),
  };
}

const before=await digest();
const file=await open(input,'r');
const {size}=await file.stat();
const backend=await listen(async (req,res)=>{
  const match=/^bytes=(\d+)-(\d+)$/.exec(req.headers.range);
  if (req.url!==path || req.method!=='GET' || !match) return res.writeHead(403).end();
  const start=+match[1], end=+match[2];
  if (end<start || end>=size) return res.writeHead(416).end();
  const data=Buffer.alloc(end-start+1);
  const {bytesRead}=await file.read(data,0,data.length,start);
  assert.equal(bytesRead,data.length);
  res.writeHead(206,{'Content-Range':'bytes '+start+'-'+end+'/'+size,'ETag':'"synthetic"'});
  res.end(data);
});
const hls=await listen(createHandler(backend.origin,e=>{if(e.status)console.error(e.status,e.reason)}));
try {
  const result=await verify(hls.origin);
  result.sourceSha256=await digest();
  assert.equal(result.sourceSha256,before,'input changed');
  console.log(JSON.stringify(result,null,2));
  assert.equal(result.maxVideoPtsErrorTicks,0);
  for (const ch of [result.left,result.right]) {
    assert(ch.minRms>0.2 && ch.minTone4ms>0.18 && ch.maxQuietRms<0.005 && ch.minHz>879 && ch.maxHz<881);
    assert(ch.startupOnsetMs<1024/48 && ch.maxPulseMs<2 && ch.maxAvMs<=43);
  }
  await writeFile(output,JSON.stringify(result,null,2)+'\n');
} finally {
  hls.close();
  backend.close();
  await file.close();
}
