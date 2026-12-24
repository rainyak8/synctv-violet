// Compatibility path for video codecs the AVC copy path cannot serve, or
// Matroska files without a usable Cues table, and opt-in AVI/ASF movies.
// FFmpeg gets a temporary loopback URL. All file reads still go through
// the caller's signed Range API.
import http from 'node:http';
import {randomBytes} from 'node:crypto';
import {spawn} from 'node:child_process';
import {once} from 'node:events';
import {trimPreroll} from './mux.mjs';
import {matroskaSegmentOffset} from './index.mjs';

const MiB = 1024*1024;
const blockSize = 512*1024;
const frame = 1024/48000;
const step = 192*frame; // 4.096 seconds, aligned to the AAC sample grid
const asfHeader=Buffer.from('3026b2758e66cf11a6d900aa0062ce6c','hex');
const mediaTypes=new Map([
  ['matroska','video/x-matroska'],['avi','video/x-msvideo'],['asf','video/x-ms-wmv']
]);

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

async function fromFile(file,demuxer,signal,probe,args) {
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
    try {
      for (let pos=start;pos<end && !res.destroyed;) {
        jobs.throwIfAborted();
        const a=Math.floor(pos/blockSize)*blockSize;
        const b=Math.min(a+blockSize,file.size);
        budget-=b-a;
        if (budget<0) throw Error('compatibility range budget exceeded');
        const data=await file.block(a,b,jobs);
        if (res.destroyed) break;
        if (!res.write(data.subarray(pos-a,Math.min(b,end)-a))) {
          await once(res,'drain',{signal:AbortSignal.any([jobs,closed.signal])});
        }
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
      '-probesize','2097152','-analyzeduration','2000000','-threads','1','-i',url];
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
    const [code]=await once(child,'close');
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
    'format=duration:stream=index,codec_type,codec_name,width,height,duration,channels:stream_disposition=default,attached_pic',
    '-of','json'
  ]);
  const meta=JSON.parse(bytes.toString());
  const choose=tracks=>tracks.find(t=>t.disposition?.default)??tracks[0];
  const video=choose(meta.streams.filter(t=>t.codec_type==='video' && !t.disposition?.attached_pic));
  const audio=choose(meta.streams.filter(t=>t.codec_type==='audio' && t.codec_name && t.channels>0));
  if (!video || !Number.isInteger(video.index) || !video.width || !video.height ||
      (audio && !Number.isInteger(audio.index))) throw Error('no usable movie tracks');
  const duration=Number(meta.format?.duration??video.duration);
  if (!(duration>0 && duration<=86400)) throw Error('missing finite movie duration');
  const segments=[];
  for(let i=0;i*step<duration;i++) {
    const start=i*step, end=Math.min(duration,(i+1)*step);
    if (duration-end<0.12) { segments.push({start,end:duration}); break; }
    segments.push({start,end});
  }
  return {compat:true,demuxer,video:video.index,audio:audio?.index,width:video.width,height:video.height,
    duration,origin:0,segments,subtitles:[],bandwidth:Math.ceil(8*file.size/duration)};
}

export async function convertSegment(file,info,span,signal) {
  const start=span.start, duration=span.end-start;
  const first=Math.ceil(start/frame-1e-8), limit=Math.ceil(span.end/frame-1e-8);
  const count=(limit-first+2)*1024;
  const audio=info.audio!=null;
  const data=await fromFile(file,info.demuxer,signal,false,input=>[
    '-v','error','-nostdin','-filter_threads','1',
    '-ss',start.toFixed(6),'-t',(duration+0.12).toFixed(6),...input,
    '-map','0:'+info.video,...(audio?['-map','0:'+info.audio]:[]),
    '-map_metadata','-1','-map_chapters','-1','-sn','-dn',
    '-vf',`trim=duration=${duration.toFixed(6)},setpts=PTS-STARTPTS,pad=ceil(iw/2)*2:ceil(ih/2)*2`,
    '-c:v','libx264','-preset','veryfast','-crf','18','-pix_fmt','yuv420p',
    '-tune','zerolatency','-threads:v','2','-bf','0','-fps_mode','passthrough',
    ...(audio?['-af',`aresample=48000:async=1:first_pts=0,apad=whole_len=${count},atrim=end_sample=${count},asetpts=N`,
      '-c:a','aac','-aac_coder','fast','-ac','2','-ar','48000','-b:a','192k','-threads:a','1']:[]),
    '-mpegts_start_pid','256','-muxdelay','0','-mpegts_copyts','1',
    '-output_ts_offset',(1+start).toFixed(6),'-avoid_negative_ts','disabled',
    '-f','mpegts','pipe:1'
  ]);
  return audio?trimPreroll(data,90000+first*1920,90000+limit*1920):data;
}
