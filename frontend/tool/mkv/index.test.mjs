import assert from 'node:assert/strict';
import {open} from 'node:fs/promises';
import test from 'node:test';
import {mediaWindow, readIndex, subtitleCues, indexedSubtitleCues, adjacentPackets, packetWindow} from './index.mjs';
import {plan, compactSpan} from './service.mjs';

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

// A per-track 64-bit UID is independent of the small Matroska track number.
function counted({tail=false, count='1', relative=22, duration=1000, repeat=false,
  target='ffffffffffffffff',duplicate=false,include=true}={}) {
  const header=el('1a45dfa3',el('4282','matroska'));
  const clock=Buffer.alloc(8);
  clock.writeDoubleBE(4500);
  const info=el('1549a966',el('4489',clock));
  const id=Buffer.from('ffffffffffffffff','hex');
  const track=(number,type,codec,uid,...more)=>el('ae',el('d7',n(number)),
    el('83',n(type)),el('86',codec),el('73c5',uid),...more);
  const tracks=el('1654ae6b',
    track(1,1,'V_MPEG4/ISO/AVC',n(17),el('63a2',Buffer.from([1,100,0,31]))),
    track(2,2,'A_AAC',n(18),el('e1',el('9f',n(2)))),
    track(3,17,'S_TEXT/UTF8',id));
  const statistic=el('7373',el('63c0',el('63c5',Buffer.from(target,'hex'))),
    el('67c8',el('45a3','NUMBER_OF_FRAMES'),el('4487',count)));
  const tags=el('1254c367',statistic,...(duplicate?[statistic]:[]));
  const cues=pos=>{
    const cue=(track,...fields)=>el('bb',el('b3',n(2000)),
      el('b7',el('f7',n(track)),el('f1',n(pos)),...fields));
    const text=cue(3,el('f0',n(relative)),el('b2',n(duration)));
    return el('1c53bb6b',cue(1),text,...(repeat?[text]:[]));
  };
  const seek=(a,b)=>el('114d9b74',...[[0x1c53bb6b,a],...(include?[[0x1254c367,b]]:[])]
    .map(([id,pos])=>el('4dbb',el('53ab',n(id)),el('53ac',n(pos)))));
  const media=seek(0,0).length+tracks.length+info.length;
  const pad=el('ec',Buffer.alloc(tail ? 70000 : 0));
  const at=media+cluster.length+pad.length;
  const table=cues(media);
  return Buffer.concat([header,el('18538067',seek(at,at+table.length),
    info,tracks,cluster,pad,table,tags)]);
}

test('only complete subtitle indexes use the short reads, without probing for tags',async()=>{
  for (const tail of [false,true]) {
    const bytes=counted({tail}), reads=[];
    const index=await readIndex((a,b)=>{reads.push([a,b]);return bytes.subarray(a,b);},bytes.length);
    assert.deepEqual(index.indexedTextTracks,[3]);
    assert.equal(reads.length,tail?2:1);
    assert.equal(reads.at(-1)[1],bytes.length);
    for(const options of [{include:false},{count:'2'},{relative:0},{duration:0},
      {count:'2',repeat:true},{count:'0'},{count:'1x'},{duplicate:true},{target:'0011'}]) {
      assert.deepEqual((await parse(counted({tail,...options}))).indexedTextTracks,[]);
    }
  }
});

const MiB=1<<20;
const hevcIndex={
  hevc:true,scale:0.001,duration:30,video:1,audio:2,audioDelay:0,audioPreRoll:0.2,
  subtitles:[{track:3,codec:'S_TEXT/UTF8'}],subtitleOffsets:[],
  cues:[{time:0,offset:0},{time:10,offset:18*MiB},{time:20,offset:44*MiB}],end:69*MiB,
};

test('a compatibility seek reads only the indexed group and verifies its clock',async()=>{
  const stamp=el('e7',n(2000));
  const large=el('a3',block(1,0,Buffer.alloc(2*MiB),true));
  const text='x'.repeat(1250);
  const group=el('a0',el('a1',block(3,-10,text)),el('9b',n(3000)));
  const bytes=el('1f43b675',stamp,large,group);
  const cue={track:3,time:1.99,duration:3,offset:0,relative:stamp.length+large.length};
  const span={start:4.096,end:8.192};
  const index={...hevcIndex,subtitleOffsets:[cue],end:bytes.length};
  let total=0;
  const read=(a,b)=>{total+=b-a;return bytes.subarray(a,b);};
  assert.deepEqual(await indexedSubtitleCues(index,span,3,read),[{start:1.99,end:4.99,text}]);
  assert(total<2048);
  const absent=await indexedSubtitleCues(index,{start:8.192,end:12.288},3,()=>assert.fail());
  assert.deepEqual(absent,[]);
  for (const change of [{time:1.80},{duration:3.2},{relative:cue.relative+1},{relative:bytes.length}]) {
    await assert.rejects(indexedSubtitleCues({...index,subtitleOffsets:[{...cue,...change}]},span,3,read));
  }
  await assert.rejects(indexedSubtitleCues(index,span,3,(a,b)=>read(a,b-1)),/truncated/);
  const denied=new Error('denied');
  await assert.rejects(indexedSubtitleCues(index,span,3,()=>{throw denied}),e=>e===denied);
  await assert.rejects(indexedSubtitleCues({...index,subtitleOffsets:Array(65).fill(cue)},span,3,read),/too many/);
});

test('large HEVC neighbors can be separated without raising a single GOP limit',()=>{
  const {segments}=plan(hevcIndex);
  assert.deepEqual(segments.map(s=>s.core),[
    {from:0,to:18*MiB},{from:18*MiB,to:44*MiB},{from:44*MiB,to:69*MiB},
  ]);
  for(const change of [
    {hevc:false},{end:76*MiB+1},{cues:[{time:0,offset:0},{time:21,offset:18*MiB}]},
  ]) assert.throws(()=>plan({...hevcIndex,...change}),e=>e.status===422);
  assert.equal(plan({...hevcIndex,duration:10,cues:[hevcIndex.cues[0]],end:48*MiB}).segments[0].core,undefined);
  assert.throws(()=>plan({...hevcIndex,duration:10,cues:[hevcIndex.cues[0]],end:48*MiB+1}),e=>e.status===422);
});

const group=(ms,...packets)=>el('1f43b675',el('e7',n(ms)),...packets);
const sample=(...args)=>el('a3',block(...args));
const caption=(ms,duration,text)=>el('a0',el('a1',block(3,ms,text)),el('9b',n(duration)));
const previous=group(0,sample(1,0,'IDR',true),sample(1,4000,'early picture'),
  sample(1,9950,'last picture'),sample(2,9900,'audio warmup'),caption(9800,750,'across start'));
const current=group(10000,sample(1,0,'CRA',true),sample(1,-41,'leading'),
  sample(2,0,'AAC'),caption(5000,250,'current text'));
const following=group(20000,sample(1,-40,'last B'),sample(1,0,'next CRA',true),
  sample(2,80,'trailing audio'),sample(2,120,'future audio'),
  caption(-400,600,'across end'),sample(1,450,'later picture'));

test('compact HEVC preserves leading pictures, trailing audio and crossing subtitles',()=>{
  const span=plan(hevcIndex).segments[1];
  const before=adjacentPackets(previous,hevcIndex,span,{before:true});
  const after=adjacentPackets(following,hevcIndex,span);
  const parts=[before,current,after];
  const w=packetWindow(parts,hevcIndex,span.start,span.end,span.preStart);
  assert.equal(w.skip,2);
  assert.equal(w.earliest,9.959);
  for(const text of ['IDR','last picture','audio warmup','CRA','leading','AAC','last B','trailing audio']) {
    assert(w.data.includes(text),text);
  }
  for(const text of ['early picture','next CRA','later picture','future audio']) assert(!w.data.includes(text),text);
  assert.deepEqual(subtitleCues(parts,hevcIndex,3).map(c=>c.text),['across start','current text','across end']);
});

test('a prefix ending in a partial element only contributes complete Matroska blocks',()=>{
  const span=plan(hevcIndex).segments[1];
  const edge=following.indexOf('future audio')+'future audio'.length;
  const finished=following.indexOf('across end')+'across end'.length;
  for(let n=12;n<=following.length;n++){
    const buffer=following.subarray(0,n);
    const out=adjacentPackets(buffer,hevcIndex,span,{prefix:true});
    if (n<edge) {assert.equal(out,null);continue;}
    assert(out.includes('last B'));
    assert(out.includes('trailing audio'));
    assert(!out.includes('future audio'));
    assert(!out.includes('next CRA'));
    const cues=subtitleCues(out,hevcIndex,3);
    if(n<finished)assert.equal(cues.length,0);
    for(const c of cues)assert.equal(c.text,'across end');
  }
  assert.throws(()=>adjacentPackets(following.subarray(0,edge),hevcIndex,span));
});

test('large HEVC reads finish delayed interleave, honor grants and check the exact core',async()=>{
  // Model a three-GOP window with a tiny central GOP. The neighboring
  // buffers are compact fixture records; their byte cuts are checked below.
  const to=previous.length+current.length;
  const span={...plan(hevcIndex).segments[1],lo:0,hi:3*MiB,
    core:{from:previous.length,to},cuts:[0,previous.length,to,3*MiB]};
  for (const mode of ['ready','partial','lateText','noTextIndex','denied','short']) {
    const ix={...hevcIndex,subtitleOffsets:mode==='noTextIndex'?[]:
      [{time:19.6,offset:mode==='lateText'?to:0}]};
    const calls=[];
    const read=async cuts=>{
      calls.push(cuts);
      if (cuts[0]===0)return previous;
      if (cuts[0]===previous.length)return mode==='short'?current.subarray(1):current;
      assert.equal(cuts[0],to);
      if(mode==='denied')throw Object.assign(Error('denied'),{status:403});
      if(mode==='partial'&&cuts[1]===2*MiB)return following.subarray(0,following.indexOf('trailing audio'));
      return following;
    };
    const out=compactSpan(span,ix,read);
    if(mode==='denied'||mode==='short') {
      await assert.rejects(out,e=>e.status===(mode==='denied'?403:502));
      if(mode==='denied')assert.equal(calls.length,2);
      continue;
    }
    const parts=await out;
    assert.deepEqual(subtitleCues(parts,ix,3).map(c=>c.text),['across start','current text','across end']);
    assert.deepEqual(calls.filter(c=>c[0]===to).map(c=>c[1]),
      mode==='partial'?[2*MiB,3*MiB]:[mode==='ready'?2*MiB:3*MiB]);
  }
});

test('oversized overlap stops before allocating the central GOP or invoking FFmpeg',async()=>{
  const fixture=plan({...hevcIndex,cues:[
    {time:0,offset:0},{time:10,offset:18*MiB},{time:20,offset:50*MiB},
  ]});
  const span=fixture.segments[1],reads=[];
  // Simulate unusually large keyframes and interleaved tail pictures.
  // The high end of the core plus both neighbors must still fit 48 MiB.
  const large=group(0,sample(1,0,Buffer.alloc(8*MiB),true));
  const tail=group(20000,sample(1,-1,Buffer.alloc(8*MiB)));
  await assert.rejects(compactSpan(span,fixture,async cuts=>{
    reads.push(cuts[0]);
    if (cuts[0]===span.lo)return large;
    if (cuts[0]===span.core.to)return tail;
    assert.fail('unexpected core read');
  }),e=>e.status===422);
  assert.deepEqual(reads,[span.lo,span.core.to]);
});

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
