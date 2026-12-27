import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {mkdtemp,readFile,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {convertSegment,isMp4,renditions} from './fallback.mjs';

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
    const seek=async data=>{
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
      assert(target);
      assert.equal(bytes[0],0x47);
      return {stalled,released,bytes};
    };
    // Leave the moov box and all media offsets unchanged. A 64-bit
    // free box after ftyp is valid but is not an opening-boundary hint.
    const extended=Buffer.from(data);
    const length=data.readUInt32BE(0);
    assert(length>=32);
    extended.writeUInt32BE(length-16,0);
    extended.writeUInt32BE(1,length-16);
    extended.write('free',length-12);
    extended.writeBigUInt64BE(16n,length-8);
    assert(isMp4(extended));
    const original=await seek(extended);
    assert(original.stalled && original.released);
    // Scheduling under load may exhaust a 48 ms grace period. Even
    // then any stale read must be released before the target can run.
    let avoided=0;
    for(let i=0;i<3;i++){
      const attempt=await seek(data);
      if(!attempt.stalled) avoided++;
      else assert(attempt.released);
      assert.deepEqual(attempt.bytes,original.bytes);
    }
    assert(avoided>0,'opening reads were not reduced');
    t.diagnostic(JSON.stringify({avoided,release:original.released}));
  });
