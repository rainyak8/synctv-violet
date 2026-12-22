import assert from 'node:assert/strict';
import {open} from 'node:fs/promises';
import test from 'node:test';
import {mediaWindow, readIndex, subtitleCues} from './index.mjs';

// Tiny in-memory elements also cover cases a regular FFmpeg mux does not
// emit, such as two video cues at different timestamps in one cluster.
function el(hex, ...children) {
  const data = Buffer.concat(children.map(x => typeof x === 'string' ? Buffer.from(x) : x));
  const size = Buffer.alloc(2);
  size.writeUInt16BE(0x4000 + data.length);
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

function mkv({codec='A_EAC3',offset=0}={}) {
  const header = el('1a45dfa3',el('4282','matroska'));
  const duration = Buffer.alloc(8);
  duration.writeDoubleBE(4500);
  const info = el('1549a966',el('4489',duration));
  const track = (id,type,name,extra) =>
    el('ae',el('d7',n(id)),el('83',n(type)),el('86',name),extra);
  const tracks = el('1654ae6b',
    track(1,1,'V_MPEG4/ISO/AVC',el('63a2',Buffer.from([1]))),
    track(2,2,codec,el('e1',el('9f',n(6)))),
    track(3,17,'S_TEXT/ASS',el('22b59c','zho')));
  const cues = pos => {
    const cue = (id,time) => el('bb',el('b3',n(time)),
      el('b7',el('f7',n(id)),el('f1',n(pos+offset))));
    return el('1c53bb6b',cue(1,3000),cue(3,2100),cue(1,2000));
  };
  const index = cues(info.length + tracks.length + cues(0).length);
  return Buffer.concat([header,el('18538067',info,tracks,index,cluster)]);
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
  await assert.rejects(parse(mkv({codec:'A_DTS'})),/E-AC-3/);
  await assert.rejects(parse(Buffer.alloc(32)));
  await assert.rejects(parse(mkv().subarray(0,-1)));
  await assert.rejects(readIndex(()=>Buffer.alloc(0),100_000),/short/);
});

test('synthetic S01 sparse SeekHead and trailing Cues', {skip: !process.env.MKV_FIXTURE}, async t => {
  const file = await open(process.env.MKV_FIXTURE,'r');
  t.after(()=>file.close());
  let bytes = 0;
  async function read(start,end) {
    const buffer = Buffer.alloc(end-start);
    const {bytesRead} = await file.read(buffer,0,buffer.length,start);
    bytes += bytesRead;
    return buffer.subarray(0,bytesRead);
  }
  const {size} = await file.stat();
  const i = await readIndex(read,size);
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
