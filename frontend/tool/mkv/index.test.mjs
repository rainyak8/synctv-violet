import assert from 'node:assert/strict';
import {open} from 'node:fs/promises';
import test from 'node:test';
import {mediaWindow, readIndex, subtitleCues} from './index.mjs';

// Tiny in-memory elements also cover cases a regular FFmpeg mux does not
// emit, such as two video cues at different timestamps in one cluster.
function el(hex, ...children) {
  const data = Buffer.concat(children.map(x => typeof x === 'string' ? Buffer.from(x) : x));
  const size = Buffer.alloc(4);
  size.writeUInt32BE(0x10000000 + data.length);
  return Buffer.concat([Buffer.from(hex, 'hex'), size, data]);
}
function n(x) {
  const u = Buffer.alloc(4);
  u.writeUInt32BE(x);
  return u;
}
function block(track, delta, text, key = false) {
  const header = Buffer.from([128 + track, 0, 0, key ? 128 : 0]);
  header.writeInt16BE(delta, 1);
  return Buffer.concat([header, Buffer.from(text)]);
}
const cluster = el('1f43b675', el('e7',n(2000)),
  el('a3',block(2,-201,'too-early')),
  el('a3',block(2,-180,'pre-roll')),
  el('a3',block(1,0,'first-key',true)),
  el('a3',block(1,501,'outside')),
  el('a3',block(1,340,'inside-B')),
  el('a0',el('a1',block(3,-1,'0,1,Default,Name,0,0,0,,{\\i1}中文, test\\N<B>\n\n-->')),
    el('9b',n(1400))),
  el('a3',block(1,1000,'next-key',true)),
  el('a3',block(2,590,'post-roll')),
  el('a3',block(2,600,'too-late')));

function mkv({codec='A_EAC3',offset=0,profile=100,other=[],flags=[],prefix=Buffer.alloc(0),tailBytes=0}={}) {
  const header = el('1a45dfa3',el('4282','matroska'));
  const duration = Buffer.alloc(8);
  duration.writeDoubleBE(4500);
  const info = el('1549a966',el('4489',duration));
  const track = (id,type,name,...extra) =>
    el('ae',el('d7',n(id)),el('83',n(type)),el('86',name),...extra);
  const tracks = el('1654ae6b',
    track(1,1,'V_MPEG4/ISO/AVC',el('63a2',Buffer.from([1,profile,0,31]))),
    track(2,2,codec,el('e1',el('9f',n(6))),...flags),
    ...other.map(([id,name,...attrs])=>track(id,2,name,el('e1',el('9f',n(2))),...attrs)),
    track(3,17,'S_TEXT/ASS',el('22b59c','zho')));
  const cues = (pos,...extra) => {
    const cue = (id,time) => el('bb',el('b3',n(time)),
      el('b7',el('f7',n(id)),el('f1',n(pos+offset))));
    return el('1c53bb6b',cue(1,3000),cue(3,2100),cue(1,2000),...extra);
  };
  if (tailBytes) {
    const seek = pos => el('114d9b74',el('4dbb',el('53ab',n(0x1c53bb6b)),el('53ac',n(pos))));
    const pad = bytes => el('ec',Buffer.alloc(bytes-5));
    const media = seek(0).length + info.length + tracks.length;
    const gap = pad(65536);
    const index = cues(media,pad(403445-cues(0).length));
    return Buffer.concat([header,el('18538067',seek(media+cluster.length+gap.length),
      info,tracks,cluster,gap,index,pad(tailBytes-index.length))]);
  }
  const index = cues(prefix.length + info.length + tracks.length + cues(0).length);
  return Buffer.concat([header,el('18538067',prefix,info,tracks,index,cluster)]);
}
const parse = b => readIndex((a,z) => b.subarray(a,z),b.length);

test('sorts video-only CuePoints and retains a shared Cluster offset', async () => {
  const b = mkv(), i = await parse(b);
  const offset = b.length - cluster.length;
  assert.deepEqual(i.cues,[{time:2,offset},{time:3,offset}]);
  assert.equal(i.end,b.length);
  assert.equal(i.subtitleOffsets[0].track,3);
});

test('time windows preserve decode order, audio padding and keyframe validation', async () => {
  const i = await parse(mkv());
  const output = mediaWindow(cluster,i,2,2.5);
  for (const s of ['pre-roll','first-key','inside-B','post-roll']) assert(output.includes(s),s);
  for (const s of ['too-early','outside','next-key','too-late','中文']) assert(!output.includes(s),s);
  assert.throws(()=>mediaWindow(cluster,i,2.34,2.6),/keyframe/);
  assert.throws(()=>mediaWindow(cluster.subarray(0,-1),i,2,2.5));
});

test('ASS signed timestamp, literal comma, override removal, WebVTT-safe output', async () => {
  const i = await parse(mkv());
  const [cue] = subtitleCues(cluster,i,3);
  assert.equal(cue.start,1.999);
  assert.equal(Math.round(cue.end * 1000),3399);
  assert.equal(cue.text,'中文, test\n&lt;B&gt;\n--&gt;');
  assert.throws(()=>subtitleCues(cluster,i,7),/unknown subtitle/);
});

test('rejects unsafe ranges, malformed elements and unsupported tracks', async () => {
  await assert.rejects(parse(mkv({offset:1_000_000})),/out-of-bounds/);
  await assert.rejects(parse(mkv({offset:1})),/Cluster/);
  await assert.rejects(parse(mkv({codec:'A_UNSUPPORTED'})),/audio track/);
  await assert.rejects(parse(mkv({profile:110})),/AVC profile/);
  await assert.rejects(parse(Buffer.alloc(32)));
  await assert.rejects(parse(mkv().subarray(0,-1)));
  await assert.rejects(readIndex(()=>Buffer.alloc(0),100_000),/short/);
});

test('chooses the first usable default audio track and keeps its Matroska number',async ()=>{
  const off=el('88',n(0)), on=el('88',n(1));
  const encrypted=el('6d80',el('6240',el('5033',n(1)),el('5035',el('47e1',n(5)))));
  const index=await parse(mkv({flags:[off],other:[
    [4,'A_UNSUPPORTED',on], [5,'A_AAC',on,el('b9',n(0))],
    [6,'A_FLAC',on,encrypted], [8,'A_DTS',on], [9,'A_OPUS',on],
  ]}));
  assert.equal(index.audio,8);
  assert.equal(index.audioCodec,'A_DTS');
  assert(index.header.includes('A_DTS'));
  for (const codec of ['A_EAC3','A_UNSUPPORTED','A_AAC','A_FLAC','A_OPUS','S_TEXT/ASS']) {
    assert(!index.header.includes(codec));
  }
  const media=el('1f43b675',el('e7',n(2000)),el('a3',block(1,0,'key',true)),
    el('a3',block(2,0,'wrong')),el('a3',block(8,0,'selected')));
  const window=mediaWindow(media,index,2,2.5);
  assert(window.includes('selected'));
  assert(!window.includes('wrong'));
  assert.equal((await parse(mkv({flags:[off],other:[[7,'A_AAC',off]]}))).audio,2);
});

test('sparse metadata reads skip large attachments and preserve audio codec settings',async ()=>{
  const stripped=el('6d80',el('6240',el('5034',el('4254',n(3)),el('4255','prefix'))));
  const prefix=el('1941a469',el('61a7',el('465c',Buffer.alloc(512<<10))));
  const b=mkv({prefix,flags:[stripped,el('56aa',n(6500000)),el('56bb',n(150000000))]});
  let bytes=0;
  const i=await readIndex((a,z)=>{
    assert(z<=b.length-cluster.length);
    bytes+=z-a;
    return b.subarray(a,z);
  },b.length);
  assert(bytes<70000);
  assert.equal(i.cues[0].offset,b.length-cluster.length);
  assert(i.header.includes('prefix'));
  assert.equal(i.audioDelay,0.0065);
  assert.equal(i.audioPreRoll,0.25);
  assert(mediaWindow(cluster,i,2,2.5).includes('too-early'));
});

test('reads a bounded trailing Cues table with one request and validates its declared size',async ()=>{
  for (const tailBytes of [412781,512<<10,(512<<10)+1]) {
    const b=mkv({tailBytes}), start=b.length-tailBytes, reads=[];
    const i=await readIndex((a,z)=>{ reads.push([a,z]); return b.subarray(a,z); },b.length);
    assert.equal(i.end,start);
    const expected = tailBytes <= (512<<10)
      ? [[start,b.length]] : [[start,start+12],[start,start+403445]];
    assert.deepEqual(reads,[[0,65536],...expected]);
    b.writeUInt32BE(0x10000000+tailBytes,start+4);
    await assert.rejects(parse(b),/oversized index element/);
  }
});

test('synthetic S01 sparse SeekHead and trailing Cues', {skip: !process.env.MKV_FIXTURE}, async t => {
  const file = await open(process.env.MKV_FIXTURE,'r');
  t.after(()=>file.close());
  let bytes = 0, requests = 0;
  async function read(start,end) {
    requests++;
    const buffer = Buffer.alloc(end-start);
    const {bytesRead} = await file.read(buffer,0,buffer.length,start);
    bytes += bytesRead;
    return buffer.subarray(0,bytesRead);
  }
  const {size} = await file.stat();
  const i = await readIndex(read,size);
  assert.equal(requests,2);
  assert(bytes < 100000 && bytes < size*0.01);
  assert.equal(i.cues.length,153);
  assert.equal(i.cues[149].time,596.596);
  assert.equal(i.cues[150].time,600.6);
  const part = await read(i.cues[148].offset,i.cues[151].offset);
  assert(mediaWindow(part,i,596.596,600.6).length > 0);
  for (const [track,text] of [[3,'中文 600'],[4,'English 600']]) {
    assert.deepEqual(subtitleCues(part,i,track).find(c=>c.start===600),{start:600,end:601,text});
  }
  assert(bytes < size * 0.03);
});
