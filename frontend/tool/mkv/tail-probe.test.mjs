import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {mkdtemp,readFile,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {probeMovie} from './fallback.mjs';

const enabled=process.env.MKV_COMPAT_TEST==='1' || !!process.env.MKV_FIXTURE;
test('a small trailing MP4 index crossing a MiB boundary uses aligned tail reads',
  {skip:!enabled},async t=>{
    const dir=await mkdtemp(join(tmpdir(),'violet-tail-'));
    t.after(()=>rm(dir,{recursive:true,force:true}));
    const path=join(dir,'tail.mp4');
    execFileSync('ffmpeg',['-v','error','-nostdin','-f','lavfi','-i',
      'testsrc2=size=960x540:rate=24:duration=18','-c:v','libx264','-threads:v','2',
      '-preset','ultrafast','-pix_fmt','yuv420p','-g','48','-keyint_min','48',
      path],{windowsHide:true});
    const source=await readFile(path);
    const MiB=1024*1024, headSize=128*1024;
    let media=0;
    while(source.toString('ascii',media+4,media+8)!=='mdat'){
      const n=source.readUInt32BE(media);
      assert(n>=8 && n<=source.length-media);
      media+=n;
    }
    // Add unreferenced padding to mdat. All sample offsets stay valid.
    const tail=media+source.readUInt32BE(media);
    assert.equal(source.toString('ascii',tail+4,tail+8),'moov');
    assert(tail>4*MiB && source.length-tail<headSize);
    const boundary=Math.ceil((tail+16)/MiB)*MiB;
    const padding=boundary-16-tail;
    const data=Buffer.concat([source.subarray(0,tail),Buffer.alloc(padding),source.subarray(tail)]);
    data.writeUInt32BE(tail+padding-media,media);
    const reads=[];
    const file={size:data.length,rendition:true,headSize,
      async block(a,b,signal){
        signal.throwIfAborted();
        reads.push([a,b]);
        return data.subarray(a,b);
      }};
    const info=await probeMovie(file,AbortSignal.timeout(5000),'mov');
    assert.equal(info.width,960);
    assert.equal(info.height,540);
    assert.equal(info.duration,18);
    const tailReads=reads.filter(([a])=>a>=boundary-MiB);
    t.diagnostic(JSON.stringify({tailReads,boundary}));
    assert(tailReads.length>0);
    assert(tailReads.every(([a,b])=>a>=boundary-headSize && b<=data.length));
  });
