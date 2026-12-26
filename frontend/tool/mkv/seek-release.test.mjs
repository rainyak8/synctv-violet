import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {mkdtemp,readFile,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {convertSegment,renditions} from './fallback.mjs';

const enabled=process.env.MKV_COMPAT_TEST==='1' || !!process.env.MKV_FIXTURE;
test('a seek releases stalled FFmpeg prefix readers before the target body is ready',
  {skip:!enabled},async t=>{
    const dir=await mkdtemp(join(tmpdir(),'violet-seek-'));
    t.after(()=>rm(dir,{recursive:true,force:true}));
    const path=join(dir,'fast.mp4');
    execFileSync('ffmpeg',['-v','error','-nostdin','-f','lavfi','-i',
      'testsrc2=size=960x540:rate=24:duration=18','-c:v','libx264','-threads:v','2',
      '-preset','ultrafast','-pix_fmt','yuv420p','-g','48','-keyint_min','48',
      '-movflags','+faststart',path],{windowsHide:true});
    const data=await readFile(path);
    const MiB=1024*1024;
    assert(data.length>6*MiB);
    // Model two occupied gateway I/O slots. A stalled prefix cannot
    // complete, and the target needs one of its slots to start.
    let unblock;
    const available=new Promise(resolve=>{unblock=resolve;});
    let stalled=false, released=false, target=false;
    const file={size:data.length,rendition:true,headSize:128*1024,
      async block(a,b,signal){
        if(a>=MiB && a<3*MiB){
          stalled=true;
          return new Promise((_,reject)=>signal.addEventListener('abort',()=>{
            released=true;
            unblock();
            reject(signal.reason);
          },{once:true}));
        }
        if(a>=3*MiB){
          target=true;
          if(stalled)await available;
          signal.throwIfAborted();
        }
        return data.subarray(a,b);
      }};
    const bytes=await convertSegment(file,
      {demuxer:'mov',video:0,width:960,height:540,rate:'24/1'},
      {start:12.288,end:16.384},AbortSignal.timeout(4500),renditions[0]);
    assert(stalled && released && target);
    assert.equal(bytes[0],0x47);
  });
