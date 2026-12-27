// Constrain FFmpeg to one in-memory Matroska window. No URL, path or
// credentials reach the subprocess. PTS use a one-second MPEG-TS lead so
// the first B-frame DTS stays positive, independent of the requested GOP.
import {spawn} from 'node:child_process';

const RATE = 48000;
const FRAME = 1024;
const TICKS = 90000;
const MAX_OUTPUT = 48 * 1024 * 1024;

function encode(args, header, data, signal) {
  return new Promise((resolve, reject) => {
    const child = spawn('ffmpeg', args, {
      stdio: ['pipe', 'pipe', 'ignore'], signal, killSignal: 'SIGKILL', windowsHide: true,
      env: {PATH: process.env.PATH, LC_ALL: 'C'},
    });
    const chunks = [];
    let bytes = 0;
    // An abort emits 'error' before the process and its pipes close.
    // Keep the worker occupied until the child has actually gone away.
    let subprocessError;
    child.once('error', error => { subprocessError = error; });
    child.stdin.on('error', () => child.kill('SIGKILL'));
    child.stdout.on('data', chunk => {
      bytes += chunk.length;
      if (bytes > MAX_OUTPUT) child.kill('SIGKILL');
      else chunks.push(chunk);
    });
    child.once('close', code => {
      if (subprocessError) reject(subprocessError);
      else if (code !== 0 || !bytes || bytes > MAX_OUTPUT) reject(Error('mux failed'));
      else resolve(Buffer.concat(chunks));
    });
    child.stdin.write(header);
    child.stdin.end(data);
  });
}

// -muxdelay 0 gives a PES per AAC access unit. Discard warm-up units by
// absolute presentation time, including the encoder's own delay. Do not
// round each EXTINF to whole AAC frames independently (cumulative drift).
export function trimPreroll(ts, first, limit) {
  if (ts.length % 188) throw Error('incomplete transport packet');
  let dest = 0, keep = false, frames = 0, hasVideo = false;
  for (let i = 0; i < ts.length; i += 188) {
    if (ts[i] !== 0x47) throw Error('lost transport sync');
    const pid = ts.readUInt16BE(i+1) & 8191;
    if (pid === 256) hasVideo = true;
    if (pid === 257) {
      if (ts[i+1] & 64) {
        const pes = i + 4 + ((ts[i+3] & 32) ? 1 + ts[i+4] : 0);
        if (pes+14 > i+188 || ts.readUIntBE(pes,3) !== 1 || !(ts[pes+7] & 128)) {
          throw Error('expected timestamped audio');
        }
        const p = pes + 9;
        const pts = ((ts[p] >> 1) & 7) * 2**30 +
          (ts.readUInt16BE(p+1) >> 1) * 32768 + (ts.readUInt16BE(p+3) >> 1);
        keep = pts >= first && pts < limit;
        if (keep) {
          if (Math.abs(pts - first - frames * 1920) > 1) throw Error('AAC PTS discontinuity');
          frames++;
        }
      }
      if (!keep) continue;
    }
    if (dest !== i) ts.copy(ts, dest, i, i+188);
    dest += 188;
  }
  if (!hasVideo || !frames || first + frames * 1920 !== limit) throw Error('short audio or video');
  return ts.subarray(0,dest);
}

export async function mux(header, data, origin, start, end, signal, hevcSkip) {
  const boundary = t => Math.ceil((t-origin) * RATE / FRAME - 1e-8);
  const first = boundary(start), limit = boundary(end);
  const warm = Math.max(0, first - 4);
  const sample = Math.round(origin * RATE) + warm * FRAME;
  // Encode beyond the cut: AAC analysis windows overlap the following
  // frames. Zero-padding at each boundary would make small audible dips.
  // trimPreroll removes these two extra access units as well as warm-up.
  const count = (limit - warm + 2) * FRAME;
  let filter='h264_mp4toannexb';
  if (hevcSkip!=null) {
    if (!Number.isSafeInteger(hevcSkip) || hevcSkip<0 || hevcSkip>65536) throw Error('invalid HEVC preroll');
    // Only drop complete preroll packets. amount=0 preserves every byte
    // of the retained pictures, including leading B frames of an open GOP.
    filter='hevc_mp4toannexb'+(hevcSkip?",noise=amount=0:drop='lt(n,"+hevcSkip+")'":'');
  }
  const ts = await encode([
    '-v','error','-nostdin','-xerror','-copyts','-protocol_whitelist','pipe',
    '-threads','1','-f','matroska','-i','pipe:0','-map','0:v:0','-map','0:a:0',
    '-map_metadata','-1','-map_chapters','-1','-c:v','copy','-bsf:v',filter,
    '-af',`aresample=48000:async=1:first_pts=${sample},apad=whole_len=${count},atrim=end_sample=${count},asetpts=N+${sample}`,
    // Keep AAC quantization consistent across FFmpeg versions and cuts.
    '-c:a','aac','-aac_coder','fast','-ac','2','-ar','48000','-b:a','192k','-threads','1',
    '-mpegts_start_pid','256','-muxdelay','0','-mpegts_copyts','1',
    '-output_ts_offset',(1-origin).toFixed(6),'-avoid_negative_ts','disabled',
    '-f','mpegts','pipe:1'
  ], header, data, signal);
  return trimPreroll(ts, TICKS + first*1920, TICKS + limit*1920);
}

// HLS.js anchors WebVTT to video DTS, including the B-frame reorder delay.
// The muxer preserves the timeline across independently requested segments.
// A cold seek can recover the same time base from the requested segment.
export function subtitleAnchor(ts, elapsed = 0) {
  for (let i=0; i<ts.length; i+=188) {
    if ((ts.readUInt16BE(i+1) & 8191)!==256 || !(ts[i+1]&64)) continue;
    const pes=i+4+((ts[i+3]&32)?1+ts[i+4]:0);
    if (pes+19>i+188 || ts.readUIntBE(pes,3)!==1 || !(ts[pes+7]&128)) break;
    const p=pes+(ts[pes+7]&64?14:9);
    const dts=((ts[p]>>1)&7)*2**30+(ts.readUInt16BE(p+1)>>1)*32768+(ts.readUInt16BE(p+3)>>1);
    const anchor=dts-Math.round(elapsed*TICKS);
    // Allow the same 2 ms keyframe tolerance as mediaWindow. A wrapped or
    // discontinuous timestamp cannot be used to reconstruct the one-second lead.
    return elapsed && (anchor<0 || anchor>TICKS*1.002) ? null : anchor;
  }
  throw Error('missing first video timestamp');
}
