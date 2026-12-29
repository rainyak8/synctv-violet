// Range-only Matroska index for seekable AVC and opt-in HEVC movies.
// Never infer timestamps from file length or scan media bytes for magic IDs.
const SEGMENT = 0x18538067, SEEK = 0x114d9b74, INFO = 0x1549a966;
const TRACKS = 0x1654ae6b, CUES = 0x1c53bb6b, CLUSTER = 0x1f43b675;
const TAGS = 0x1254c367;
const limits = new Map([[SEEK, 65536], [INFO, 65536], [TRACKS, 2<<20], [CUES, 8<<20]]);

function need(ok, message = 'malformed Matroska') {
  if (!ok) throw new Error(message);
}

// Variable-width integer. Preserve the marker for element IDs, strip it
// for sizes and track numbers. Unknown length is legal only for Segment.
function vint(b, pos, id = false) {
  const n = Math.clz32(b[pos]) - 23;
  need(n <= (id ? 4 : 8) && pos + n <= b.length);
  const mask = 0xff >> n;
  let value = id ? b[pos] : b[pos] & mask;
  let unknown = !id && value === mask;
  for (let i = 1; i < n; i++) {
    value = value * 256 + b[pos+i];
    unknown = unknown && b[pos+i] === 255;
  }
  need(unknown || Number.isSafeInteger(value));
  return [unknown ? null : value, pos+n];
}

function tag(b, pos = 0) {
  const [id, afterId] = vint(b, pos, true);
  const [size, start] = vint(b, afterId);
  return {id, size, start};
}

function* children(b, max = 200000, prefix = false) {
  for (let pos = 0; pos < b.length;) {
    // A look-ahead may stop inside an element header or its payload.
    // Only open the final partial Cluster. Never yield a partial Block.
    if (prefix && b.length-pos < 12) {
      const idBytes=Math.clz32(b[pos])-23;
      if (pos+idBytes>=b.length || pos+idBytes+Math.clz32(b[pos+idBytes])-23>b.length) return;
    }
    const {id, size, start} = tag(b, pos);
    if (prefix && size !== null && size > b.length-start) {
      if (id === CLUSTER && --max >= 0) yield [id, b.subarray(start)];
      return;
    }
    need(--max >= 0 && size !== null && size <= b.length-start);
    const raw = b.subarray(pos,start+size);
    pos = start + size;
    yield [id, b.subarray(start,pos), raw];
  }
}

function fields(b) {
  return new Map(children(b, 256));
}

function uint(b) {
  need(b && b.length > 0 && b.length <= 8);
  let x = 0;
  for (const byte of b) x = x * 256 + byte;
  need(Number.isSafeInteger(x));
  return x;
}

function float(b) {
  need(b && (b.length === 4 || b.length === 8));
  return b.length === 4 ? b.readFloatBE() : b.readDoubleBE();
}

function string(b) {
  need(b && b.length <= 128);
  return b.toString('utf8').replace(/\0+$/, '');
}

// Codec IDs from Matroska, not the names used by FFmpeg's CLI. A codec
// unavailable in the installed FFmpeg build can still fail at decode time.
const audioCodecs = new Set([
  'A_AAC','A_AC3','A_EAC3','A_DTS','A_TRUEHD','A_MLP',
  'A_MPEG/L1','A_MPEG/L2','A_MPEG/L3','A_OPUS','A_FLAC','A_VORBIS',
  'A_ALAC','A_PCM/INT/BIG','A_PCM/INT/LIT','A_PCM/FLOAT/IEEE','A_WAVPACK4',
  'A_TTA1','A_MS/ACM',
]);

// Older mkvmerge versions strip a constant prefix from every frame. The
// demuxer can restore that prefix from an unchanged TrackEntry. Do not
// forward encryption, nested transforms or unbounded decompression.
function headerStripping(encodings) {
  const list = Array.from(children(encodings,8)).filter(([id])=>id===0x6240);
  if (list.length !== 1) return false;
  const f = fields(list[0][1]);
  if (f.has(0x5035) || !f.has(0x5034) || (f.has(0x5033) && uint(f.get(0x5033)) !== 0) ||
      (f.has(0x5032) && uint(f.get(0x5032)) !== 1)) return false;
  const compression = fields(f.get(0x5034));
  return compression.has(0x4254) && uint(compression.get(0x4254)) === 3 &&
    compression.get(0x4255)?.length <= 4096;
}

// Accept only single-layer Main / Main 10 with a usable configuration
// record. Every random access point needs VPS, SPS and PPS for Annex B.
function hevcConfig(data) {
  if (!data || data.length<23 || data[0]!==1 || ![1,2].includes(data[1]&31) ||
      (data[16]&3)!==1 || ![0,2].includes(data[17]&7) ||
      (data[17]&7)!==(data[18]&7) || (data[21]&3)===2) return false;
  const required=new Set([32,33,34]);
  let p=23;
  for (let i=0;i<data[22];i++) {
    if (p+3>data.length) return false;
    const type=data[p]&63, count=data.readUInt16BE(p+1);
    p+=3;
    for(let j=0;j<count;j++) {
      if (p+2>data.length) return false;
      const size=data.readUInt16BE(p);
      p+=2;
      if (size<3 || p+size>data.length || (data[p]>>1)!==type) return false;
      required.delete(type);
      p+=size;
    }
  }
  return p===data.length && !required.size;
}

function tracks(b,allowHevc) {
  const used = new Set(), subtitles = [];
  let video, audio;
  for (const [id, data, raw] of children(b, 128)) {
    if (id !== 0xae) continue;
    const f = fields(data), track = uint(f.get(0xd7)), type = uint(f.get(0x83));
    need(track && !used.has(track));
    used.add(track);
    if (f.has(0xb9) && !uint(f.get(0xb9))) continue; // FlagEnabled
    const codec = string(f.get(0x86));
    const mapped = (!f.has(0x6d80) || (type !== 17 && headerStripping(f.get(0x6d80)))) &&
      (!f.has(0x537f) || f.get(0x537f).every(byte=>byte===0)) &&
      (!f.has(0x23314f) || float(f.get(0x23314f)) === 1);
    if (type === 1) {
      if (allowHevc && codec==='V_MPEGH/ISO/HEVC') {
        need(!video && mapped && hevcConfig(f.get(0x63a2)), 'unsupported HEVC track');
        const dimensions=fields(f.get(0xe0));
        const width=uint(dimensions.get(0xb0)),height=uint(dimensions.get(0xba));
        need(width>0 && height>0 && width*height<=4096*2304,'unsupported HEVC dimensions');
        video={track,raw,hevc:true,width,height};
        continue;
      }
      const avc = f.get(0x63a2);
      need(!video && mapped && codec === 'V_MPEG4/ISO/AVC' && avc?.[0] === 1,
        'expected one unencrypted H.264 video track');
      // Leave High 10, High 4:2:2 and High 4:4:4 to the transcoding path.
      need([66,77,88,100].includes(avc[1]), 'unsupported AVC profile');
      video = {track,raw};
    } else if (type === 2) {
      if (!mapped || !f.has(0xe1) || !(audioCodecs.has(codec) ||
          /^A_(?:AAC|AC3|DTS)\//.test(codec))) continue;
      const settings = fields(f.get(0xe1));
      const channels = settings.has(0x9f) ? uint(settings.get(0x9f)) : 1;
      const delay = f.has(0x56aa) ? uint(f.get(0x56aa))/1e9 : 0;
      const preRoll = f.has(0x56bb) ? uint(f.get(0x56bb))/1e9 : 0;
      if (channels<1 || channels>32 || delay>1 || preRoll>1) continue;
      // FlagDefault is true if omitted. Respect file order for ties.
      const preferred = !f.has(0x88) || uint(f.get(0x88)) === 1;
      if (!audio || (preferred && !audio.preferred)) {
        audio = {track,raw,codec,preferred,delay,preRoll};
      }
    } else if (type === 17 && mapped && ['S_TEXT/UTF8','S_TEXT/ASS','S_TEXT/SSA'].includes(codec)) {
      const language = f.get(0x22b59d) ?? f.get(0x22b59c);
      const name = language ? string(language) : 'und';
      const lang = /^[a-zA-Z0-9-]{1,32}$/.test(name) ? name : 'und';
      subtitles.push({track, lang, codec});
    }
  }
  need(video && audio, 'missing AVC or supported audio track');
  // Send only the selected entries, with their original TrackNumber, codec
  // private data and delay. The filtered blocks and FFmpeg's 0:a:0 now
  // refer to the same track even if an earlier audio codec is unknown.
  const header = Buffer.alloc(8);
  header.writeUInt32BE(TRACKS);
  header.writeUInt32BE(0x10000000 + video.raw.length + audio.raw.length,4);
  return {
    video:video.track, audio:audio.track, audioCodec:audio.codec, subtitles,
    ...(video.hevc?{hevc:true,width:video.width,height:video.height}:{}),
    audioDelay:audio.delay, audioPreRoll:Math.max(0.20,audio.preRoll+0.1),
    entries:Buffer.concat([header,video.raw,audio.raw]),
  };
}

function parseCues(bytes, base, limit, index) {
  const {scale, duration, video, subtitles} = index;
  const cues = [], subtitleOffsets = [];
  const text = new Set(subtitles.map(s => s.track));
  for (const [id, point] of children(bytes)) {
    if (id !== 0xbb) continue;
    const data = Array.from(children(point, 128));
    const time = uint(data.find(([key]) => key === 0xb3)?.[1]) * scale;
    for (const [key, value] of data) {
      if (key !== 0xb7) continue;
      const pos = fields(value), track = uint(pos.get(0xf7));
      if (track !== video && !text.has(track)) continue;
      const offset = base + uint(pos.get(0xf1));
      need(offset >= base && offset < limit && time < duration, 'out-of-bounds cue');
      if (track === video) {
        need(cues.length < 50000, 'too many video cues');
        cues.push({time, offset});
      } else {
        need(subtitleOffsets.length < 100000, 'too many subtitle cues');
        const length = pos.has(0xb2) ? uint(pos.get(0xb2)) * scale : null;
        const position = pos.get(0xf0);
        const relative = position?.length && position.length <= 6 ? uint(position) : null;
        subtitleOffsets.push({track, time, offset, duration: length, relative});
      }
    }
  }
  need(cues.length, 'no video keyframes');
  cues.sort((a,b) => a.time-b.time);
  for (let i = 1; i < cues.length; i++) {
    need(cues[i].time > cues[i-1].time && cues[i].offset >= cues[i-1].offset, 'inconsistent video cues');
  }
  return {cues, subtitleOffsets};
}

// EBML is also used by WebM. Validate the document type before allowing
// even the compatibility demuxer to process a Matroska file.
export function matroskaSegmentOffset(head) {
  const ebml = tag(head);
  need(ebml.id === 0x1a45dfa3 && ebml.size !== null && ebml.size <= 4096);
  const segment = ebml.start + ebml.size;
  need(segment <= head.length);
  need(string(fields(head.subarray(ebml.start,segment)).get(0x4282)) === 'matroska');
  return segment;
}

// Only a matching per-track frame count can distinguish a full subtitle
// index from a sparse one. TrackUID is an unsigned 64-bit value.
function verifyTextIndex(trackList, buffer, offsets) {
  if (!buffer || !offsets.length) return [];
  const uid = b => {
    need(b && b.length <= 8);
    const value=b.toString('hex').replace(/^0+/,'');
    need(value.length);
    return value;
  };
  try {
    const {id,start,size}=tag(buffer);
    need(id===TAGS && size!==null && size<=65536 && start+size<=buffer.length);
    const stats=new Map();
    for (const [id,b] of children(buffer.subarray(start,start+size),256)) {
      if (id!==0x7373) continue;
      const targets=fields(b).get(0x63c0);
      if (!targets) continue;
      const ids=Array.from(children(targets,32)).filter(([id])=>id===0x63c5);
      if (ids.length!==1) continue;
      for (const [id,v] of children(b,128)) {
        if (id!==0x67c8) continue;
        const sub=fields(v);
        if (string(sub.get(0x45a3))!=='NUMBER_OF_FRAMES') continue;
        const key=uid(ids[0][1]), value=string(sub.get(0x4487));
        need(!stats.has(key) && /^[1-9]\d{0,6}$/.test(value));
        stats.set(key,+value);
      }
    }
    const seen=new Set(), counts=new Map();
    for (const [id,b] of children(trackList,128)) {
      if (id!==0xae) continue;
      const f=fields(b), key=uid(f.get(0x73c5));
      need(!seen.has(key));
      seen.add(key);
      if (uint(f.get(0x83))===17 && stats.has(key)) {
        counts.set(uint(f.get(0xd7)),stats.get(key));
      }
    }
    const blocks=new Set();
    for (const c of offsets) {
      if (!counts.has(c.track)) continue;
      const key=c.offset+'-'+c.relative;
      need(c.relative>0 && c.duration>0 && !blocks.has(key));
      blocks.add(key);
      counts.set(c.track,counts.get(c.track)-1);
    }
    return [...counts.keys()].filter(track=>counts.get(track)===0);
  } catch {
    // Damaged or ambiguous statistics never disable the cluster reader.
    return [];
  }
}

export async function readIndex(read, size, {allowHevc=false}={}) {
  need(Number.isSafeInteger(size) && size > 0);
  async function range(start, end) {
    need(start >= 0 && start < end && end <= size);
    const b = await read(start,end);
    need(Buffer.isBuffer(b) && b.length === end-start, 'short metadata range');
    return b;
  }
  const head = await range(0, Math.min(size, 65536));
  const segment = matroskaSegmentOffset(head);
  const {id, size: length, start: base} = tag(head,segment);
  need(id === SEGMENT && (length === null || length === size-base), 'invalid segment');
  const locations = new Map(), boundaries = new Set(), metadata = [];
  let firstCluster = base;
  // Only inspect top-level headers in the bounded prefix. Attachments,
  // padding and clusters need not be fetched to locate a trailing index.
  let p = base;
  while (p+12 <= head.length) {
    const {id, start, size: n} = tag(head,p);
    if (id === CLUSTER) { firstCluster = p; break; }
    need(n !== null && n <= size-start);
    if (id===TAGS || limits.has(id)) locations.set(id,p);
    p = start+n;
  }
  let tags;
  async function element(type, offset = locations.get(type)) {
    need(offset >= base && offset+5 <= size, 'missing seek index entry');
    // A SeekHead can point straight to a short tail. Avoid a separate
    // 12-byte probe there, but keep front metadata scans sparse.
    const shortTail = type === CUES && boundaries.has(offset) &&
      offset >= head.length && size-offset <= (512<<10);
    const prefix = offset+12 <= head.length ? head.subarray(offset) :
      await range(offset, shortTail ? size : Math.min(size,offset+12));
    // Never issue an extra read for optional statistics.
    if (type===CUES) {
      const at=locations.get(TAGS);
      if (at<head.length) tags=head.subarray(at);
      else if (shortTail && at>=offset) tags=prefix.subarray(at-offset);
    }
    const {id, size: n, start} = tag(prefix);
    need(id === type && n !== null && n <= limits.get(type) && start+n <= size-offset,
      'invalid or oversized index element');
    const raw = start+n <= prefix.length ? prefix.subarray(0,start+n) :
      await range(offset,offset+start+n);
    metadata.push([offset,offset+raw.length]);
    return {raw, data: raw.subarray(start)};
  }
  let seek = locations.get(SEEK);
  for (let count = 0; seek != null && count < 2; count++) {
    const {data} = await element(SEEK,seek);
    seek = null;
    for (const [id, value] of children(data,256)) {
      if (id !== 0x4dbb) continue;
      const f = fields(value), type = uint(f.get(0x53ab));
      const offset = base + uint(f.get(0x53ac));
      need(offset >= base && offset < size);
      if (type === CLUSTER) continue;
      boundaries.add(offset);
      if (type === SEEK) seek = offset;
      else if (type===TAGS || limits.has(type)) locations.set(type,offset);
    }
    if (locations.has(INFO) && locations.has(TRACKS) && locations.has(CUES)) break;
  }
  // Without a complete SeekHead, a large attachment or Void can push
  // front-loaded metadata past the prefix. Follow only element sizes and
  // stop at the first media cluster. Never scan the movie for a cue table.
  for (let count=0; count<12 && firstCluster===base && p+5<=size; count++) {
    if (locations.has(INFO) && locations.has(TRACKS) && locations.has(CUES)) break;
    const {id,start,size:n} = tag(await range(p,Math.min(size,p+12)));
    if (id===CLUSTER) { firstCluster=p; break; }
    need(n!==null && n<=size-p-start);
    if (limits.has(id)) locations.set(id,p);
    p+=start+n;
  }
  const info = await element(INFO), trackList = await element(TRACKS);
  const f = fields(info.data);
  const scale = f.has(0x2ad7b1) ? uint(f.get(0x2ad7b1)) / 1e9 : 0.001;
  const duration = float(f.get(0x4489)) * scale;
  need(scale > 0 && scale <= 1 && duration > 0 && duration <= 86400, 'invalid movie duration');
  const {entries,...selected} = tracks(trackList.data,allowHevc);
  const index = {scale, duration, ...selected};
  const cueTable = await element(CUES);
  const {cues, subtitleOffsets} = parseCues(cueTable.data, base, size, index);
  const cuePos = locations.get(CUES);
  need(cuePos+cueTable.raw.length <= cues[0].offset || cuePos > cues.at(-1).offset, 'overlapping Cues');
  boundaries.add(cuePos);
  const end = Math.min(size,...[...boundaries].filter(p => p > cues.at(-1).offset));
  for (const list of [cues, subtitleOffsets]) {
    for (const {offset} of list) {
      need(offset >= firstCluster && offset+5 <= end &&
        metadata.every(([lo,hi]) => offset < lo || offset >= hi), 'invalid Cluster offset');
      if (offset+4 <= head.length) need(head.readUInt32BE(offset) === CLUSTER, 'invalid Cluster prefix');
    }
  }
  // Retain original codec private data. Do not pass stale SeekHead, tags
  // or absolute file-length information on the reconstructed FFmpeg pipe.
  const header = Buffer.concat([head.subarray(0,segment),
    Buffer.from('1853806701ffffffffffffff','hex'), info.raw, entries]);
  const indexedTextTracks=verifyTextIndex(trackList.data,tags,subtitleOffsets);
  return {...index, cues, subtitleOffsets, indexedTextTracks, header, end};
}

// A BlockGroup is independently decodable when it has no ReferenceBlock.
// SimpleBlock carries a separate keyframe bit. PTS can move backwards in
// decode order. Do not stop parsing when an earlier packet crosses end.
function* blocks(cluster, scale, prefix = false) {
  let timestamp;
  for (const [id, payload, raw] of children(cluster, 32768, prefix)) {
    if (id === 0xe7) {
      need(!timestamp);
      timestamp = {value: uint(payload), raw};
      continue;
    }
    if (id !== 0xa3 && id !== 0xa0) continue;
    const group = id === 0xa0 ? fields(payload) : null;
    const data = group ? group.get(0xa1) : payload;
    need(timestamp && data);
    const [track, p] = vint(data,0);
    need(track && p+3 < data.length);
    const tick = timestamp.value + data.readInt16BE(p);
    const flags = data[p+2];
    yield {
      track, time: tick * scale, timestamp: timestamp.raw, raw,
      key: group ? !group.has(0xfb) : !!(flags & 0x80),
      laced: !!(flags & 6),
      duration: group?.has(0x9b) ? uint(group.get(0x9b))*scale : 0,
      data: data.subarray(p+3),
    };
  }
}

// A subtitle may start several GOPs before a random seek. Read only the
// indexed Cluster containing the start. Bound both count and total bytes.
export async function earlierText(index, span, track, read) {
  const offsets = new Set();
  for (const cue of index.subtitleOffsets) {
    if (cue.track === track && cue.offset < span.lo && cue.duration &&
        cue.time < span.end && cue.time + cue.duration > span.start) {
      offsets.add(cue.offset);
      need(offsets.size <= 4, 'too many overlapping subtitle clusters');
    }
  }
  const parts = [];
  let budget = 16 << 20;
  for (const offset of offsets) {
    const prefix = await read(offset, Math.min(offset+12, span.lo));
    const {id, start, size} = tag(prefix);
    need(id === CLUSTER && size !== null && start+size <= budget &&
      offset+start+size <= span.lo, 'invalid subtitle cluster');
    parts.push(await read(offset, offset+start+size));
    budget -= start+size;
  }
  return parts;
}

function* clusters(buffer, prefix = false) {
  if (Array.isArray(buffer)) {
    for (const part of buffer) yield* clusters(part);
    return;
  }
  need(Buffer.isBuffer(buffer) && buffer.length <= (128<<20), 'oversized Matroska window');
  need(buffer.length >= 5 && buffer.readUInt32BE(0) === CLUSTER, 'expected Cluster at range start');
  for (const [id, data] of children(buffer, 512, prefix)) {
    if (id === CLUSTER) yield data;
  }
}

// A long 4K GOP can fit comfortably while three consecutive GOPs do
// not. Rebuild only the adjacent Clusters, leaving the target untouched.
// The first keyframe lets the demuxer accept the tail of the preceding
// GOP. Its last pictures restore DTS for the next CRA and leading frames.
export function adjacentPackets(buffer, index, span, {before=false, prefix=false}={}) {
  const text = new Set(index.subtitles.map(s => s.track));
  const out = [];
  let bytes = 0, videoDone = false, audioDone = false;
  for (const cluster of clusters(buffer,prefix)) {
    const parts = [];
    let length = 0;
    for (const b of blocks(cluster,index.scale,prefix)) {
      if (b.track === index.video) {
        if (before) {
          if (!b.key && b.time < span.start-2) continue;
        } else {
          // The next indexed Cluster can begin with the end of this GOP.
          if (b.key && b.time >= span.end-0.0005) videoDone = true;
          if (videoDone) continue;
        }
      } else if (b.track === index.audio) {
        const time = b.time-index.audioDelay;
        if (time < span.start-Math.max(1,index.audioPreRoll)) continue;
        if (time >= span.end+0.10) { audioDone = true; continue; }
      } else if (!text.has(b.track) || b.time+b.duration <= span.start || b.time >= span.end) continue;
      if (!parts.length) { parts.push(b.timestamp); length += b.timestamp.length; }
      parts.push(b.raw);
      length += b.raw.length;
      need(bytes+length+8 <= (16<<20) && parts.length<=32769, 'oversized GOP overlap');
    }
    if (parts.length) {
      const header = Buffer.alloc(8);
      header.writeUInt32BE(CLUSTER);
      header.writeUInt32BE(0x10000000+length,4);
      out.push(header,...parts);
      bytes += length+8;
    }
  }
  // Complete the aligned read if interleaving or a large IDR delayed
  // either boundary. Do not substitute silence for missing look-ahead.
  if (prefix && !(videoDone && audioDone)) return null;
  return Buffer.concat(out,bytes);
}

// Return just the selected Clusters. The caller prepends index.header.
// Preserve each block in decode order with its original relative timecode.
export function mediaWindow(buffer, index, start, end) {
  return packetWindow(buffer,index,start,end).data;
}

export function packetWindow(buffer, index, start, end, preStart=start) {
  need(start >= 0 && end > start && end <= index.duration+0.001);
  let first = true, audio = false, count = 0, finished = false;
  let preRoll=false, skip=0, earliest=start;
  const out = [];
  for (const cluster of clusters(buffer)) {
    const parts = [];
    let length = 0;
    for (const b of blocks(cluster,index.scale)) {
      if (b.track === index.video) {
        if (index.hevc) {
          // Open GOPs can decode a CRA before several pictures with earlier
          // PTS. Keep those leading pictures with their CRA, in decode order.
          // Matroska only supplies PTS. Let the demuxer see one preceding
          // GOP to reconstruct DTS across the cut, then drop that GOP before
          // muxing. Leading pictures of the preroll itself are unnecessary.
          if (b.key && b.time>=end-0.0005) finished=true;
          if (finished) continue;
          if (first && b.key && Math.abs(b.time-start)<=0.002) first=false;
          if (first) {
            if (b.key && Math.abs(b.time-preStart)<=0.002) preRoll=true;
            if (!preRoll || b.time<preStart-0.0005) continue;
            skip++;
          } else {
            need(b.time>=start-1 && b.time<end+0.002,'invalid HEVC presentation time');
            earliest=Math.min(earliest,b.time);
          }
        } else if (b.time < start-0.0005 || b.time >= end-0.0005) continue;
        need(!b.laced, 'unsupported laced video');
        if (first && !index.hevc) {
          need(b.key && Math.abs(b.time-start) <= 0.002, 'segment must begin on the indexed keyframe');
          first = false;
        }
      } else if (b.track === index.audio) {
        // Matroska stores presentation times before subtracting CodecDelay.
        // Preserve laced packets as a unit, including their leading frames.
        const time = b.time - index.audioDelay;
        const preRoll = b.laced ? Math.max(1,index.audioPreRoll) : index.audioPreRoll;
        if (time < start-preRoll || time >= end+0.10) continue;
        audio = true;
      } else continue;
      need(++count <= 65536, 'too many media blocks');
      if (!parts.length) {
        parts.push(b.timestamp);
        length += b.timestamp.length;
      }
      parts.push(b.raw);
      length += b.raw.length;
    }
    if (parts.length) {
      const head = Buffer.alloc(8);
      head.writeUInt32BE(CLUSTER);
      head.writeUInt32BE(0x10000000 + length, 4);
      out.push(head, ...parts);
    }
  }
  need(!first && audio, 'missing audio or video in indexed range');
  return {data:Buffer.concat(out),skip,earliest};
}

function cueText(bytes, codec) {
  need(bytes.length <= 65536, 'oversized subtitle');
  let s = bytes.toString('utf8');
  if (codec !== 'S_TEXT/UTF8') {
    // Matroska ASS/SSA payloads omit Dialogue's start/end fields. Skip the
    // eight metadata fields and retain any further commas inside the text.
    let pos = 0;
    for (let i = 0; i < 8; i++) {
      pos = s.indexOf(',', pos) + 1;
      if (!pos) return '';
    }
    s = s.slice(pos).replace(/\{[^{}]*\}/g, '').replace(/\\[Nn]/g, '\n').replace(/\\h/g,' ');
  }
  // A blank line ends a WebVTT cue. Do not allow payloads to introduce
  // a second cue, timestamp tags or arbitrary markup.
  return s.replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/g,'')
    .split(/[\r\n]/).map(line => line.trim()).filter(Boolean).join('\n')
    .replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;');
}

// A compatibility segment follows an AVC clock, not the source GOPs.
// Seek directly to each indexed BlockGroup. Reading whole GOPs here can
// double the video traffic and evict the decoder's range cache.
export async function indexedSubtitleCues(index, span, track, read) {
  const sub = index.subtitles.find(s => s.track === track);
  need(sub, 'unknown subtitle track');
  const offsets = index.subtitleOffsets.filter(c => c.track === track &&
    c.time < span.end && c.time+c.duration > span.start);
  need(offsets.length <= 64, 'too many subtitle blocks');
  const headers = new Map(), cues = [];
  let budget = 4 << 20;
  async function part(a,b) {
    need(b > a && b <= index.end && (budget -= b-a) >= 0, 'invalid subtitle window');
    const bytes = await read(a,b);
    need(bytes.length === b-a, 'truncated subtitle window');
    return bytes;
  }
  for (const cue of offsets) {
    const {offset, relative} = cue;
    if (!headers.has(offset)) {
      need(headers.size < 8, 'too many subtitle clusters');
      const bytes = await part(offset,Math.min(index.end,offset+256));
      const {id,start,size} = tag(bytes);
      need(id === CLUSTER && size !== null && offset+start+size <= index.end, 'invalid subtitle cluster');
      let stamp;
      for (const [id,,raw] of children(bytes.subarray(start,start+size),32,true)) {
        if (id === 0xe7) {stamp = raw; break;}
      }
      need(stamp, 'missing subtitle clock');
      headers.set(offset,{base:offset+start, size, stamp});
    }
    const {base,size,stamp} = headers.get(offset);
    need(relative > 0 && relative+3 <= size, 'invalid subtitle position');
    const at = base+relative;
    let bytes = await part(at,Math.min(at+512,base+size));
    const group = tag(bytes), length = group.start+group.size;
    need(group.id === 0xa0 && group.size !== null && length <= 65536+1024 &&
      relative+length <= size, 'invalid subtitle block');
    if (bytes.length < length) bytes = Buffer.concat([bytes,await part(at+bytes.length,at+length)]);
    const [b] = blocks(Buffer.concat([stamp,bytes.subarray(0,length)]),index.scale);
    need(b?.track === track && !b.laced && b.time === cue.time && b.duration === cue.duration,
      'subtitle position mismatch');
    const text = cueText(b.data,sub.codec);
    if (text) cues.push({start:b.time,end:Math.min(index.duration,b.time+b.duration),text});
  }
  return cues.sort((a,b) => a.start-b.start);
}

export function subtitleCues(buffer, index, track) {
  const sub = index.subtitles.find(s => s.track === track);
  need(sub, 'unknown subtitle track');
  const cues = [];
  let bytes = 0;
  for (const cluster of clusters(buffer)) {
    for (const b of blocks(cluster,index.scale)) {
      if (b.track !== track || !b.duration || b.laced) continue;
      const start = Math.max(0,b.time), end = Math.min(index.duration,b.time+b.duration);
      if (end <= start) continue;
      const text = cueText(b.data,sub.codec);
      if (!text) continue;
      bytes += Buffer.byteLength(text);
      need(bytes <= (4<<20) && cues.length < 8192, 'too many subtitle bytes');
      cues.push({start,end,text});
    }
  }
  return cues.sort((a,b) => a.start-b.start);
}
