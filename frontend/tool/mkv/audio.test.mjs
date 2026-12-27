// Synthetic media only. Enable alongside the S01 suite or with MKV_AUDIO_TEST=1.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {channel} from 'node:diagnostics_channel';
import {mkdtemp,readFile,rm,writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {readIndex,mediaWindow} from './index.mjs';
import {mux} from './mux.mjs';

const enabled=process.env.MKV_AUDIO_TEST==='1' || !!process.env.MKV_FIXTURE;
function ff(args,input) {
  return execFileSync('ffmpeg',['-v','error','-nostdin',...args],{input,maxBuffer:8<<20,windowsHide:true});
}

test('a cancelled mux holds its worker until FFmpeg closes',{skip:!enabled},async ()=>{
  const children=channel('child_process');
  const controller=new AbortController();
  const events=[];
  const observe=({process})=>process.once('close',()=>events.push('close'));
  children.subscribe(observe);
  try {
    const job=mux(Buffer.alloc(0),Buffer.alloc(1024),0,0,4,controller.signal);
    controller.abort();
    await assert.rejects(job,{name:'AbortError'});
    events.push('released');
    assert.deepEqual(events,['close','released']);
  } finally { children.unsubscribe(observe); }
});

test('H.264 passthrough and stereo AAC from common Matroska tracks',{skip:!enabled},async t=>{
  const dir=await mkdtemp(join(tmpdir(),'violet-mkv-'));
  t.after(()=>rm(dir,{recursive:true,force:true}));
  const attachment=join(dir,'attachment.bin');
  await writeFile(attachment,Buffer.alloc(128<<10));
  const encoders=ff(['-encoders']).toString();
  const cases=[
    ['aac',1,44100], ['ac3',2], ['eac3',6], ['dca',6], ['truehd',2],
    ['libmp3lame',2,44100], ['libopus',2], ['flac',2], ['libvorbis',2],
    ['pcm_s16le',1], ['alac',2], ['libopus',2,48000,true],
  ];
  for (const [codec,channels,rate=48000,multi=false] of cases) {
    const name=multi?'default second track with attachment':codec;
    await t.test(name,{skip:!encoders.includes(' '+codec+' ')},async ()=>{
      const file=join(dir,name+'.mkv');
      // The optional first stream has a different pitch. Checking the
      // actual output waveform detects a mismatched demuxer stream map.
      ff(['-f','lavfi','-i','testsrc2=size=128x72:rate=24:duration=8',
        '-f','lavfi','-i',`sine=frequency=880:sample_rate=${rate}:duration=8`,
        ...(multi?['-f','lavfi','-i','sine=frequency=330:sample_rate=48000:duration=8']:[]),
        '-map','0:v',...(multi?['-map','2:a']:[]),'-map','1:a',
        '-c:v','libx264','-preset','veryfast','-g','96','-sc_threshold','0','-bf','3',
        '-strict','-2','-c:a',codec,'-ac',String(channels),
        ...(multi?['-c:a:0','aac','-disposition:a:0','0','-disposition:a:1','default',
          '-attach',attachment,'-metadata:s:t','mimetype=application/octet-stream']:[]),file]);
      const bytes=await readFile(file);
      const ix=await readIndex((a,b)=>bytes.subarray(a,b),bytes.length);
      assert.equal(ix.audio,multi?3:2);
      assert.equal(ix.cues.length,2);
      const origin=ix.cues[0].time;
      const media=bytes.subarray(ix.cues[0].offset,ix.end);
      const hash=createHash('sha256');
      let nextAudio=90000;
      for (const [n,{time:start}] of ix.cues.entries()) {
        const end=ix.cues[n+1]?.time ?? ix.duration;
        const window=mediaWindow(media,ix,start,end);
        const ts=await mux(ix.header,window,origin,start,end,AbortSignal.timeout(15000));
        const transport=['-f','mpegts','-i','pipe:0'];
        const {streams,packets}=JSON.parse(execFileSync('ffprobe',['-v','error',...transport,
          '-show_entries','stream=codec_name,channels,sample_rate:packet=stream_index,pts,flags',
          '-of','json'],{input:ts,windowsHide:true}));
        assert.deepEqual(streams.map(s=>s.codec_name),['h264','aac']);
        assert.equal(streams[1].channels,2);
        assert.equal(+streams[1].sample_rate,48000);
        const first=packets.find(p=>p.stream_index===0);
        assert(first.flags.includes('K'));
        assert.equal(first.pts,90000+Math.round((start-origin)*90000));
        for (const packet of packets.filter(p=>p.stream_index===1)) {
          assert.equal(packet.pts,nextAudio);
          nextAudio+=1920;
        }
        hash.update(ff([...transport,'-map','0:v','-fps_mode','passthrough','-f','rawvideo','pipe:1'],ts));
        const pcm=ff([...transport,'-map','0:a','-f','s16le','pipe:1'],ts);
        let cycles=0;
        for(let i=48000;i<96000;i++) {
          if (pcm.readInt16LE(4*i)>=0 && pcm.readInt16LE(4*i-4)<0) cycles++;
        }
        assert(Math.abs(cycles-880)<=2,`unexpected tone: ${cycles} Hz`);
      }
      const source=ff(['-i',file,'-map','0:v:0','-fps_mode','passthrough','-f','rawvideo','pipe:1']);
      assert.equal(hash.digest('hex'),createHash('sha256').update(source).digest('hex'));
    });
  }
});
