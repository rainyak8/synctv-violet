// Compatibility path for video codecs the AVC copy path cannot serve, or
// Matroska files without a usable Cues table, opt-in AVI/ASF movies and
// explicitly requested lower-bitrate MP4 or Matroska renditions.
// FFmpeg gets a temporary loopback URL. All file reads still go through
// the caller's signed Range API.
import http from 'node:http';
import {setTimeout as delay} from 'node:timers/promises';
import {randomBytes} from 'node:crypto';
import {spawn} from 'node:child_process';
import {once} from 'node:events';
import {trimPreroll} from './mux.mjs';
import {matroskaSegmentOffset} from './index.mjs';

const MiB = 1024*1024;
const blockSize = 512*1024;
const maxRenditionPixels=4096*2304;
const frame = 1024/48000;
const step = 192*frame; // 4.096 seconds, aligned to the AAC sample grid
const asfHeader=Buffer.from('3026b2758e66cf11a6d900aa0062ce6c','hex');
const mediaTypes=new Map([
  ['matroska','video/x-matroska'],['avi','video/x-msvideo'],['asf','video/x-ms-wmv'],['mov','video/mp4']
]);

// The master lists the low rendition first. Include headroom for VBV
// excursions, AAC and MPEG-TS framing in each advertised peak rate.
export const renditions=[
  {name:'smooth',width:854,height:480,video:620,peak:800,audio:96,bandwidth:1100000},
  {name:'hd',width:1280,height:720,video:1350,peak:1700,audio:128,bandwidth:2200000},
];

// Only the Matroska fallback actually decodes and re-encodes every frame.
// A UHD AVC copy with a usable index never enters this path.
export function compatibilityLevel(info) {
  if (info.compat && info.demuxer==='matroska' && info.width*info.height>1920*1080) {
    return renditions.find(level=>level.name==='hd');
  }
}

// Use the same even pixel dimensions in the master and encoder on all
// FFmpeg versions. Preserve display aspect via the scale filter's SAR.
export function renditionSize(info,level) {
  const factor=Math.min(1,level.width/info.width,level.height/info.height);
  const even=n=>Math.max(2,Math.round(n*factor/2)*2);
  return [even(info.width),even(info.height)];
}

// With -fps_mode passthrough, FFmpeg 7 can feed the container clock (e.g.
// 12288 Hz) to x264 as its nominal frame rate. VBV then budgets almost no
// bits per frame. Set only x264's rate-control hint, leaving packet timing
// untouched. Accept a bounded rational, never an arbitrary encoder option.
export function renditionRate(video) {
  for (const rate of [video.avg_frame_rate,video.r_frame_rate]) {
    const parts=/^([1-9]\d{0,9})\/([1-9]\d{0,9})$/.exec(rate);
    if (!parts) continue;
    const num=Number(parts[1]), den=Number(parts[2]);
    if (num<=0x7fffffff && den<=0x7fffffff && num>=den && num<=240*den) {
      return num+'/'+den;
    }
  }
  return '25/1';
}

export function isMp4(head) {
  if (head.length<16 || head.readUInt32BE(4)!==0x66747970) return false; // ftyp
  const length=head.readUInt32BE(0);
  if (length<16 || length>head.length || length%4!==0) return false;
  return /^(?:isom|iso[2-9]|mp4[12]|M4V |M4VH|M4VP|avc1|MSNV|dash|cmfc)$/.test(head.toString('latin1',8,12));
}

// Never infer the input format from a URL, extension, MIME type, or playlist.
export function movieDemuxer(head,legacyVideo) {
  if (head.length>=4 && head.readUInt32BE(0)===0x1a45dfa3) {
    try { matroskaSegmentOffset(head); return 'matroska'; }
    catch { return; }
  }
  if (legacyVideo!==true) return;
  if (head.length>=12 && head.readUInt32BE(0)===0x52494646 &&
      head.readUInt32BE(8)===0x41564920) return 'avi'; // RIFF ... AVI<space>
  if (head.subarray(0,16).equals(asfHeader)) return 'asf';
}

// A top-level MP4 box is only a hint for speculative reads. Never use
// it to truncate a response, seek FFmpeg or select the input demuxer.
function openingBoundary(head,size) {
  for(let i=0; i+8<=head.length;) {
    const n=head.readUInt32BE(i);
    if (n<8 || n>size-i) break;
    const type=head.readUInt32BE(i+4);
    if (type===0x6d646174) return head.length; // mdat before moov
    if (type===0x6d6f6f76) return Math.ceil((i+n)/MiB)*MiB;
    i+=n;
  }
}

async function fromFile(file,demuxer,signal,probe,args,seek=false,largeVideo=false) {
  const mime=mediaTypes.get(demuxer);
  if (!mime) throw Error('unsupported movie container');
  const path = '/'+randomBytes(24).toString('hex');
  const cancel = new AbortController();
  const jobs = AbortSignal.any([signal,cancel.signal]);
  let failure, reads=0, budget=(probe?16:160)*MiB;
  const server=http.createServer(async (req,res)=>{
    res.on('error',()=>res.destroy());
    req.on('error',()=>res.destroy());
    if (req.url!==path || !['GET','HEAD'].includes(req.method)) {
      return res.writeHead(404).end();
    }
    const range=req.headers.range;
    const m=range && /^bytes=(\d+)-(\d*)$/.exec(range);
    const start=m?+m[1]:0;
    const end=m?.[2]?Math.min(+m[2]+1,file.size):file.size;
    if ((range&&!m) || !(start<end) || ++reads>96) return res.writeHead(416).end();
    res.writeHead(m?206:200,{
      'Content-Type':mime,
      'Accept-Ranges':'bytes','Content-Length':end-start,'Connection':'close',
      ...(m?{'Content-Range':`bytes ${start}-${end-1}/${file.size}`}:{})
    });
    if (req.method==='HEAD') return res.end();
    const closed=new AbortController();
    res.once('close',()=>closed.abort());
    // FFmpeg can hold the previous response until a seek receives headers.
    // Send them on loopback so stale reads release their I/O slots before
    // the requested body needs one of those slots.
    if (file.rendition && m && start>0) res.flushHeaders();
    const connection=AbortSignal.any([jobs,closed.signal]);
    const request=pos=>{
      // MP4 often opens at byte zero, then immediately seeks to the
      // trailing moov. Keep both boundary reads small. Aligned body
      // windows are shared across renditions.
      const stride=file.rendition?MiB:blockSize;
      let a=Math.floor(pos/stride)*stride;
      let b=Math.min(a+stride,file.size);
      if (file.rendition && a===0) {
        if (pos<file.headSize) b=file.headSize;
        else a=file.headSize;
      } else if (file.rendition && demuxer==='mov' && pos===start &&
          pos>=MiB && file.size-pos<=3*file.headSize) {
        // A tiny trailing index can straddle the last MiB boundary.
        // Use the same short end-of-file blocks on both sides of it.
        a=Math.floor(pos/file.headSize)*file.headSize;
        b=file.size;
      } else if (file.rendition && b===file.size) {
        a=Math.floor(pos/file.headSize)*file.headSize;
      }
      budget-=b-a;
      if (budget<0) throw Error('compatibility range budget exceeded');
      const result=Promise.resolve(file.block(a,b,connection));
      // FFmpeg can close before a speculative read is consumed. Mark the
      // promise handled immediately; the ordered await still checks errors.
      result.catch(()=>{});
      return {a,b,result};
    };
    try {
      let next, boundary;
      for (let pos=start;pos<end && !res.destroyed;) {
        connection.throwIfAborted();
        const {a,b,result}=next??request(pos);
        // Keep at most two consecutive body windows in flight. A seek
        // cancels this connection's readers; other consumers keep theirs.
        next=file.rendition && b!==boundary && a>=MiB && b<end && budget>=MiB?request(b):undefined;
        const data=await result;
        if (res.destroyed) break;
        if (file.rendition && a===0 && start<file.headSize && (probe || seek)) {
          boundary=demuxer==='mov'?openingBoundary(data,file.size):file.headSize;
        }
        if (!res.write(data.subarray(pos-a,Math.min(b,end)-a))) {
          await once(res,'drain',{signal:connection});
        }
        // During probing or a seek, FFmpeg often closes the opening
        // connection as soon as the index arrives. Let that cancellation
        // reach us before reserving another batch of signed reads.
        if (b===boundary && b<end) await delay(48,undefined,{signal:connection});
        pos=b;
      }
      res.end();
    } catch (err) {
      if (!res.destroyed) { failure=err; res.destroy(); }
    }
  });
  server.maxConnections=6;
  server.listen(0,'127.0.0.1');
  try {
    await once(server,'listening');
    signal.throwIfAborted();
    const url='http://127.0.0.1:'+server.address().port+path;
    const input=['-protocol_whitelist','http,tcp,pipe','-f',demuxer,
      ...(demuxer==='matroska'?[]:['-format_whitelist',demuxer]),
      ...(file.rendition?['-max_pixels',String(maxRenditionPixels)]:[]),
      ...(demuxer==='mov'?['-enable_drefs','0','-use_absolute_path','0','-ignore_chapters','1']:[]),
      '-probesize',demuxer==='mov'?'262144':'2097152',
      '-analyzeduration',demuxer==='mov'?'500000':'2000000',
      '-threads',largeVideo?'2':'1',...(largeVideo?['-sn','-dn']:[]),'-i',url];
    const child=spawn(probe?'ffprobe':'ffmpeg',args(input),{
      windowsHide:true,stdio:['ignore','pipe','ignore'],signal,killSignal:'SIGKILL',
      env:{PATH:process.env.PATH, LC_ALL:'C'}
    });
    const buffers=[];
    let size=0;
    const max=(probe?1:48)*MiB;
    child.stdout.on('data',chunk=>{
      size+=chunk.length;
      if (size>max) child.kill('SIGKILL');
      else buffers.push(chunk);
    });
    // The error event from an aborted spawn precedes process exit. Hold the
    // encode slot until the child and its pipes are actually closed.
    let subprocessError;
    child.once('error',error=>{subprocessError=error;});
    const code=await new Promise(resolve=>child.once('close',resolve));
    if (subprocessError) throw subprocessError;
    if (failure) throw failure;
    if (code!==0 || !size || size>max) throw Error(probe?'cannot probe movie':'compatibility encode failed');
    return Buffer.concat(buffers);
  } finally {
    cancel.abort();
    server.close();
    server.closeAllConnections();
  }
}

export async function probeMovie(file,signal,demuxer) {
  const bytes=await fromFile(file,demuxer,signal,true,input=>[
    '-v','error',...input,'-show_entries',
    'format=duration:stream=index,codec_type,codec_name,width,height,duration,channels,avg_frame_rate,r_frame_rate:stream_disposition=default,attached_pic:stream_side_data=rotation',
    '-of','json'
  ]);
  const meta=JSON.parse(bytes.toString());
  const choose=tracks=>tracks.find(t=>t.disposition?.default)??tracks[0];
  const video=choose(meta.streams.filter(t=>t.codec_type==='video' && !t.disposition?.attached_pic));
  const audio=choose(meta.streams.filter(t=>t.codec_type==='audio' && t.codec_name && t.channels>0));
  if (!video || !Number.isInteger(video.index) || !video.width || !video.height ||
      (audio && !Number.isInteger(audio.index))) throw Error('no usable movie tracks');
  if (file.rendition && video.width*video.height>maxRenditionPixels) {
    throw Error('movie exceeds rendition pixel budget');
  }
  const duration=Number(meta.format?.duration??video.duration);
  if (!(duration>0 && duration<=86400)) throw Error('missing finite movie duration');
  const segments=[];
  for(let i=0;i*step<duration;i++) {
    const start=i*step, end=Math.min(duration,(i+1)*step);
    if (duration-end<0.12) { segments.push({start,end:duration}); break; }
    segments.push({start,end});
  }
  const rotated=video.side_data_list?.some(d=>Math.abs(d.rotation)%180===90);
  const [width,height]=rotated?[video.height,video.width]:[video.width,video.height];
  return {compat:true,demuxer,video:video.index,audio:audio?.index,width,height,rate:renditionRate(video),
    duration,origin:0,segments,subtitles:[],bandwidth:Math.ceil(8*file.size/duration)};
}

// Separate FFmpeg processes restart the TS continuity counter. Signal
// that on the first retained video and audio PES without changing PTS
// or the HLS timeline. AAC priming has already been trimmed here.
function markCounterReset(data,audio) {
  let pending=audio?3:1;
  for (let i=0;pending && i+188<=data.length;i+=188) {
    const pid=data.readUInt16BE(i+1)&8191;
    const mask=pid===256?1:pid===257?2:0;
    if (!(pending&mask)) continue;
    pending&=~mask;
    // Never overwrite payload if a muxer omitted the adaptation field.
    if ((data[i+1]&64) && (data[i+3]&32) && data[i+4]>0) data[i+5]|=128;
  }
  return data;
}

export async function convertSegment(file,info,span,signal,rendition) {
  const largeVideo=!!rendition && !!compatibilityLevel(info);
  const start=span.start, duration=span.end-start;
  const first=Math.ceil(start/frame-1e-8), limit=Math.ceil(span.end/frame-1e-8);
  const count=(limit-first+2)*1024;
  const audio=info.audio!=null;
  const scale=rendition?
    'scale='+renditionSize(info,rendition).join(':')+':flags=fast_bilinear':
    'pad=ceil(iw/2)*2:ceil(ih/2)*2';
  const videoOptions=rendition?
    ['-preset',largeVideo?'ultrafast':'veryfast','-x264-params','fps='+info.rate,
      '-b:v',rendition.video+'k','-maxrate',rendition.peak+'k','-bufsize',rendition.peak+'k']:
    ['-preset','veryfast','-crf','18'];
  const data=await fromFile(file,info.demuxer,signal,false,input=>[
    '-v','error','-nostdin','-filter_threads','1',
    '-ss',start.toFixed(6),'-t',(duration+0.12).toFixed(6),...input,
    '-map','0:'+info.video,...(audio?['-map','0:'+info.audio]:[]),
    '-map_metadata','-1','-map_chapters','-1','-sn','-dn',
    '-vf',`trim=duration=${duration.toFixed(6)},setpts=PTS-STARTPTS,${scale}`,
    '-c:v','libx264',...videoOptions,'-pix_fmt','yuv420p',
    '-tune','zerolatency','-threads:v','2','-bf','0','-fps_mode','passthrough',
    ...(audio?['-af',`aresample=48000:async=1:first_pts=0,apad=whole_len=${count},atrim=end_sample=${count},asetpts=N`,
      '-c:a','aac','-aac_coder','fast','-ac','2','-ar','48000','-b:a',(rendition?.audio??192)+'k','-threads:a','1']:[]),
    '-mpegts_start_pid','256','-muxdelay','0','-mpegts_copyts','1',
    '-output_ts_offset',(1+start).toFixed(6),'-avoid_negative_ts','disabled',
    '-f','mpegts','pipe:1'
  ],start>0,largeVideo);
  const ts=audio?trimPreroll(data,90000+first*1920,90000+limit*1920):data;
  return start>0?markCounterReset(ts,audio):ts;
}
