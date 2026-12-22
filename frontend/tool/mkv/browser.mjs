// Probe the isolated loopback fixture using the pinned, compiled Violet runtime.
// The harness serves the instrumented bundle and the shipped HLS.js. No live API.
import {spawn} from 'node:child_process';
import {mkdtempSync,rmSync} from 'node:fs';
import {join,resolve} from 'node:path';
import {once} from 'node:events';
import assert from 'node:assert/strict';

const [url,scratch]=process.argv.slice(2);
assert(/^http:\/\/127\.0\.0\.1:\d+\/$/.test(url) && scratch,
  'Usage: node browser.mjs http://127.0.0.1:PORT/ SCRATCH_DIRECTORY');
let previousOrigin;
const profile=mkdtempSync(join(resolve(scratch),'synthetic-chrome-'));
const chrome=spawn(process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',[
  '--disable-background-timer-throttling','--disable-renderer-backgrounding',
  '--disable-backgrounding-occluded-windows','--headless=new','--disable-background-networking','--disable-component-update',
  '--disable-sync','--disable-default-apps','--disable-extensions','--disable-breakpad',
  '--disable-client-side-phishing-detection','--disable-domain-reliability',
  '--disable-features=MediaRouter,OptimizationHints,Translate,AutofillServerCommunication',
  '--no-first-run','--no-default-browser-check','--use-mock-keychain','--password-store=basic',
  '--proxy-server=http://127.0.0.1:1','--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
  '--autoplay-policy=no-user-gesture-required','--remote-debugging-pipe',
  '--user-data-dir='+profile,'about:blank'
],{stdio:['ignore','ignore','ignore','pipe','pipe'],env:{HOME:profile,TMPDIR:profile,PATH:'/usr/bin:/bin'}});
let serial=0, buffer='', sessionId;
const pending=new Map();
chrome.stdio[4].setEncoding('utf8').on('data',chunk=>{
  buffer+=chunk;
  let i;
  while((i=buffer.indexOf('\0'))>=0){
    const msg=JSON.parse(buffer.slice(0,i));
    buffer=buffer.slice(i+1);
    if(msg.id && pending.has(msg.id)) {
      pending.get(msg.id)(msg);
      pending.delete(msg.id);
    }
    if(msg.method==='Runtime.consoleAPICalled' && msg.params.type==='log') {
      const line=msg.params.args[0]?.value;
      if(typeof line==='string' && line.startsWith('[test] ')) console.error(line);
    }
    if(msg.method==='Runtime.exceptionThrown') console.error(msg.params.exceptionDetails.exception?.description);
  }
});
function send(method,params={},id=sessionId) {
  return new Promise((accept,reject)=>{
    const n=++serial;
    const timer=setTimeout(()=>reject(Error('timeout '+method)),135000);
    pending.set(n,msg=>{
      clearTimeout(timer);
      if(msg.error) reject(Error(msg.error.message)); else accept(msg.result);
    });
    chrome.stdio[3].write(JSON.stringify({id:n,method,params,sessionId:id??undefined})+'\0');
  });
}
async function run(expression,sid=sessionId){
  const r=await send('Runtime.evaluate',{expression,awaitPromise:true,returnByValue:true},sid);
  if(r.exceptionDetails) throw Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
  return r.result.value;
}
async function load(reload=false){
  if(reload) await send('Page.reload',{ignoreCache:true});
  else await send('Page.navigate',{url});
  for(let i=0;i<120;i++){
    await new Promise(r=>setTimeout(r,50));
    try {
      if(await run("!!window.violet && !!window.Hls && document.readyState==='complete'") &&
        (!reload || await run('performance.timeOrigin') !== previousOrigin)) return;
    } catch(e) {
      if(!/context/i.test(e.message)) throw e;
    }
  }
  throw Error('Violet module load failed');
}
try {
  const tab=await send('Target.createTarget',{url:'about:blank'});
  ({sessionId}=await send('Target.attachToTarget',{targetId:tab.targetId,flatten:true}));
  await send('Runtime.enable');
  await load();
  const result={browser:await run('navigator.userAgent'),hls:await run('Hls.version')};
  result.first=await run('('+exercise.toString()+')(false)');
  previousOrigin=await run('performance.timeOrigin');
  await load(true);
  result.reload=await run('('+exercise.toString()+')(true)');
  result.tabs=await twoTabs();
  console.log(JSON.stringify(result,null,2));
} catch(error) {
  try {console.error('Partial results',JSON.stringify(await run('window.probeLog')))} catch {}
  throw error;
} finally {
  if(chrome.exitCode===null) {
    chrome.stdio[3].write(JSON.stringify({id:++serial,method:'Browser.close'})+'\0');
    const kill=setTimeout(()=>chrome.kill(),2000);
    await once(chrome,'exit');
    clearTimeout(kill);
  }
  rmSync(profile,{force:true,recursive:true,maxRetries:4,retryDelay:150});
}

// Only the view mount, controller value and room transport are adapters.
// Runtime creation/open/seek/play, subtitle parser and sync executor are Dart.
async function exercise(reload,member){
  const {A,B,t}=window.violet;
  const trace=(event,value)=>console.log('[test] '+event+' '+JSON.stringify(value));
  const check=(ok,why)=>{if(!ok)throw Error(why)};
  const wait=ms=>new Promise(r=>setTimeout(r,ms));
  const log=window.probeLog={reload,hlsErrors:[],seeks:[]};
  const base='/api/violet-mkv/v1/master.m3u8/api/playback-providers/test/alist/v1/files/violet_mkv/0?';
  const path=base+(reload?'sig=gamma':'sig=alpha')+'&uid=one&exp=2000000000';
  const secondPath=base+'sig=beta&uid=two&exp=2000000000';
  async function until(test,label,timeout=10000){
    const end=performance.now()+timeout;
    while(!test()){
      check(performance.now()<end,'timeout: '+label+' '+JSON.stringify(
        [...document.querySelectorAll('video')].map(v=>({time:v.currentTime,
          ready:v.readyState,seeking:v.seeking,tracks:[...v.textTracks].map(t=>
            [t.label,t.mode,t.cues?.length,t.activeCues?.[0]?.text])}))));
      await wait(12);
    }
  }
  async function done(f){
    await until(()=>(f.a&24)!==0,'Dart Future',18000);
    check(!(f.a&16),'Dart error '+String(f.b));
  }
  const p=A.d7o().a;
  log.containers=p.a5(4,t.I1).a.map(x=>x.a);
  log.hlsCaps=p.a5(10,t.Ux).a.map(e=>e.a.b.slice(0,5).map(x=>x?.a))
    .filter(x=>x[0]===2);
  let id=0;
  async function player(){
    const r=A.eoN(++id), v=r.b;
    const mount=document.createElement('div');
    document.body.append(mount);
    mount.append(v);
    v.style.cssText='width:320px;height:180px';
    const duration=sec=>({a:Math.round(sec*1e6)});
    const ctl={
      get a(){return {a:duration(v.duration),b:duration(v.currentTime),f:!v.paused,y:v.playbackRate}},
      vq:rate=>r.vq(rate), pi:d=>r.pi(d), k8:()=>r.k8()
    };
    const synced=new A.cS2(ctl,{lx:()=>r.gRM().nU()});
    let fatal=null;
    const ready=()=>until(()=>{
      check(!fatal,'HLS error '+fatal);
      check(!v.error,'media error '+v.error?.message);
      return !v.seeking && v.readyState>=2 && v.videoWidth>0;
    },'video frame '+id, 18000);
    async function open(url,format='mp4'){
      await done(r.zn({a:location.origin+url,b:{i:(_,k)=>k==='formatHint'?format:null},c:null}));
      fatal=null;
      if(format==='hls'){
        log.engine = r.y instanceof Hls?'hls.js':'native';
        trace('engine',log.engine);
        if(r.y)
        r.y.on(Hls.Events.ERROR,(_,e)=>{
          const msg=e.details+' '+(e.response?.code??'')+' '+(e.error?.message??'');
          log.hlsErrors.push({fatal:e.fatal,msg});
          trace('HLS error',msg);
          if(e.fatal)fatal=msg;
        });
      }
      await ready();
      if(format==='hls'){
        if(r.y)check(v.currentSrc.startsWith('blob:') && r.y.media===v,'missing MSE attachment');
        check(Math.abs(v.duration-612)<0.3,'bad timeline '+v.duration);
      } else check(v.currentSrc===location.origin+url,'stale URL');
    }
    async function seek(sec){
      await done(r.pi(duration(sec)));
      await ready();
      check(Math.abs(v.currentTime-sec)<0.006,'seek '+sec+' -> '+v.currentTime);
    }
    async function sync(position,playing,rate,at,force=true,settle=true){
      const state=new A.fT(null,playing,position,rate,at);
      const errors=[];
      await done(A.acZ(B.pP,force,{$0:()=>true},{$0:()=>({a:Date.now()})},
        {$0:()=>{}},{$1:e=>errors.push(String(e))},synced,state));
      check(!errors.length,errors.join(','));
      if(settle)await ready();
      return state;
    }
    return {v,engine:()=>r.y,open,seek,sync,play:()=>done(r.gRM().nU()),pause:()=>done(r.k8()),
      close:async()=>{await done(r.v());check(!v.isConnected,'element leaked')}};
  }
  const a=await player(), video=a.v;
  if(member){
    await a.open(member===1?path:secondPath,'hls');
    window.participant=a;
    return video.duration;
  }
  const canvas=document.createElement('canvas');
  canvas.width=160;canvas.height=90;
  const ctx=canvas.getContext('2d',{willReadFrequently:true});
  function frame(v){
    ctx.drawImage(v,0,0,160,90);
    const pix=ctx.getImageData(0,0,160,90).data;
    let second=0;
    for(let i=0;i<10;i++)second=second*2+Number(pix[4*(82*160+8+16*i)]>128);
    return {second,white:pix[4*(45*160+80)]>128};
  }
  // Analyse the audio actually decoded from the element, before silencing
  // the test sink. No microphone or system volume access.
  const audio=new AudioContext({sampleRate:48000});
  await audio.resume();
  const mediaSource=audio.createMediaElementSource(video), sink=audio.createGain();
  sink.gain.value=0;
  mediaSource.connect(sink).connect(audio.destination);
  async function sample(seconds){
    // The browser retains the previous FFT window on a reused analyser.
    const analyser=audio.createAnalyser();
    analyser.fftSize=4096;
    analyser.smoothingTimeConstant=0;
    mediaSource.connect(analyser);
    const time=new Float32Array(analyser.fftSize), freq=new Float32Array(analyser.frequencyBinCount);
    const start=video.currentTime, initial=video.getVideoPlaybackQuality().totalVideoFrames;
    await a.play();
    let rms=0,hz=0,flash=false,dark=false;
    const end=performance.now()+5000;
    while(video.currentTime-start<seconds){
      check(performance.now()<end,'stalled playback');
      await wait(12);
      const f=frame(video);
      flash ||= f.white;
      dark ||= !f.white;
      analyser.getFloatTimeDomainData(time);
      const level=Math.sqrt(time.reduce((s,x)=>s+x*x,0)/time.length);
      if(level>rms){
        rms=level;
        analyser.getFloatFrequencyData(freq);
        hz=freq.indexOf(Math.max(...freq))*audio.sampleRate/analyser.fftSize;
      }
    }
    await a.pause();
    mediaSource.disconnect(analyser);
    analyser.disconnect();
    const frames=video.getVideoPlaybackQuality().totalVideoFrames-initial;
    check(frames>3,'missing frames');
    return {frames,rms,hz,flash,dark,start,end:video.currentTime};
  }
  async function seekFrame(s){
    const start=performance.now();
    trace('seeking',s);
    let pts=null;
    video.requestVideoFrameCallback((_,m)=>{pts=m.mediaTime});
    await a.seek(s);
    await until(()=>pts!==null,'presented frame '+s);
    const f=frame(video);
    const row={s,pts,...f,waitMs:Math.round(performance.now()-start)};
    log.seeks.push(row);
    trace('seek',row);
    check(Math.abs(s-pts)<0.05,'seek PTS '+s+' -> '+pts);
    if(s===600)check([599,600].includes(f.second),'600s frame');
    else {
      check(f.second===Math.floor(s),'wrong second '+JSON.stringify(row));
      check(f.white===(s%1<0.3),'wrong pulse '+JSON.stringify(row));
    }
  }
  async function pulse(){
    const result=await sample(0.86);
    trace('pulse',result);
    check(result.rms>0.025 && Math.abs(result.hz-880)<14 &&
      result.flash && result.dark,'missing MKV pulse '+JSON.stringify(result));
    return result;
  }
  async function subtitles(){
    const h=a.engine();
    await until(()=>video.textTracks.length>=2,'HLS text tracks');
    const tracks=[...video.textTracks].filter(t=>t.kind==='subtitles');
    check(tracks.length===2,'expected two VTT tracks');
    function refreshPausedCue(track) {
      if (!video.paused || track.activeCues?.length) return;
      for(const cue of Array.from(track.cues??[])) {
        if(cue.startTime<=video.currentTime && cue.endTime>video.currentTime){
          track.removeCue(cue);
          track.addCue(cue);
        }
      }
    }
    const found=[];
    for(const [i,track] of tracks.entries()){
      if(h){h.subtitleDisplay=true;h.subtitleTrack=i;}
      refreshPausedCue(tracks[i]);
      check(h.subtitleTrack===i,'subtitle selection');
      await until(()=>track.activeCues?.length,'active cue '+i,9000);
      const cue=track.activeCues[0];
      const row={language:track.language,text:cue.text,start:cue.startTime,end:cue.endTime};
      found.push(row);
      trace('cue',row);
      check(Math.abs(cue.startTime-600)<0.010 && Math.abs(cue.endTime-601)<0.010,'subtitle time');
    }
    check(found.some(t=>t.text==='中文 600') && found.some(t=>t.text==='English 600'),'wrong texts');
    const res=await fetch('/extra.srt');
    check(res.ok,'external subtitle HTTP');
    const cues=A.eEa({a:new Uint8Array(await res.arrayBuffer()),b:'srt'}).a;
    const external=cues.find(c=>c.a.a<=video.currentTime*1e6 && video.currentTime*1e6<=c.b.a)?.c;
    check(external==='External 600','external subtitle');
    h.subtitleDisplay=false;
    h.subtitleTrack=-1;
    await until(()=>tracks.every(t=>t.mode!=='showing'),'subtitle off');
    await wait(120);
    h.subtitleDisplay=true;
    h.subtitleTrack=0;
    refreshPausedCue(tracks[0]);
    await wait(120);
    trace('enabled',Array.from(tracks[0].cues??[]).map(c=>[c.text,c.startTime,c.endTime]));
    await until(()=>tracks[0].activeCues?.length,'subtitle re-enable',1800);
    return {found,external};
  }
  const start=performance.now();
  trace('open HLS',{reload});
  await a.open(path,'hls');
  log.openMs=Math.round(performance.now()-start);
  log.duration=video.duration;
  trace('ready',log.openMs);
  if(!reload){
    log.initial=await pulse();
    let seed=517;
    for(let i=0;i<4;i++){
      seed=(Math.imul(seed,1664525)+1013904223)>>>0;
      await seekFrame((seed%609)+(i%2?0.17:0.67));
    }
    await seekFrame(600);
    await seekFrame(600.17);
    await a.seek(599.77);
  } else {
    await a.sync(599.77,false,1,Date.now());
    check(Math.abs(video.currentTime-599.77)<0.01,'refresh position');
  }
  log.at600=await pulse();
  log.subtitles=await subtitles();
  if(reload){
    await a.seek(313.17);
    const selected=()=>[...video.textTracks].find(t=>t.mode==='showing')?.activeCues?.[0];
    await until(()=>selected()?.text==='中文 300','long subtitle after seek');
    log.longSubtitle={time:video.currentTime,text:selected().text,
      start:selected().startTime,end:selected().endTime};
    check(Math.abs(selected().endTime-316.8)<0.01,'long subtitle end');
  }
  if(!reload){
    await a.seek(601.35);
    check([...video.textTracks].every(t=>!t.activeCues?.length),'cue should have ended');
    const b=await player();
    b.v.muted=true;
    await b.open(secondPath,'hls');
    // Synchronize paused first so cold fragment generation is separate
    // from the playing clock comparison.
    const both=(s,play,rate,at,force=true)=>Promise.all([a,b].map(
      x=>x.sync(s,play,rate,at,force)));
    await both(298.72,false,1,Date.now());
    const [state]=await both(298.72,true,1.25,Date.now()-240);
    await wait(900);
    const target=A.d8T({a:video.duration*1e6},{a:Date.now()},state).a;
    const clocks=[video.currentTime,b.v.currentTime];
    log.room={target,clocks,skew:Math.abs(clocks[1]-clocks[0])};
    trace('room',log.room);
    check(clocks.every(x=>Math.abs(x-target)<0.2) && log.room.skew<0.15,'room sync');
    check([video,b.v].every(v=>v.playbackRate===1.25 && !v.paused),'rate/play');
    await both(8.17,false,1,Date.now(),false);
    log.room.paused=[video.currentTime,b.v.currentTime];
    check([video,b.v].every(v=>v.paused && frame(v).second===8 && Math.abs(v.currentTime-8.17)<0.01),'pause seek');
    await b.close();
    await a.open('/normal.mp4');
    await a.seek(5.5);
    log.regression=await sample(0.65);
    trace('mp4',log.regression);
    check(Math.abs(log.regression.hz-440)<14 && log.regression.rms>0.01 && video.duration<13,'MP4 regression');
    await a.open(path,'hls');
    await a.seek(600.17);
    check(frame(video).second===600,'switch back');
    log.switchBack=video.currentTime;
    await a.seek(599.77);
    log.switchBackAudio=await pulse();
  }
  await a.close();
  await audio.close();
  return log;
}

// Run independent Dart heaps and players. The shared test clock replaces
// SyncedClock; individual snapshots enter the real runPlaybackSync executor.
async function twoTabs(){
  const first=sessionId;
  const tab=await send('Target.createTarget',{url:'about:blank'},null);
  // Browser-level CDP commands must omit sessionId.
  const second=(await send('Target.attachToTarget',{targetId:tab.targetId,flatten:true},null)).sessionId;
  sessionId=second;
  await load();
  const both=expr=>Promise.all([first,second].map(id=>run(expr,id)));
  const sync=(position,play,rate,issued=Date.now())=>both(
    `participant.sync(${position},${play},${rate},${issued}).then(()=>participant.v.currentTime)`);
  const sample=()=>both('({pos:participant.v.currentTime,at:Date.now(),paused:participant.v.paused})');
  const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
  const result={};
  try {
    result.durations=await Promise.all([first,second].map((sid,i)=>
      run('('+exercise.toString()+')(false,'+(i+1)+')',sid)));
    result.coldSeek=await sync(598.9,false,1);
    assert(result.coldSeek.every(v=>Math.abs(v-598.9)<0.003));
    const at=Date.now()-120;
    await sync(598.9,true,1,at);
    result.samples=[];
    for(let i=0;i<5;i++){
      await delay(550);
      const clocks=await sample();
      const drift=clocks.map(x=>x.pos-598.9-(x.at-at)/1000);
      const skew=Math.abs(drift[0]-drift[1]);
      result.samples.push({clocks,drift,skew});
      assert(clocks.every(c=>!c.paused)&&skew<0.15 && drift.every(d=>Math.abs(d)<0.20),
        'two-tab drift '+JSON.stringify(clocks));
    }
    // One participant seeks locally. Relay the observed paused position
    // to the other and check that each client can choose its own language.
    const local=await run(`(async()=>{
      await participant.pause();
      await participant.seek(600.17);
      return {at:Date.now(),pos:participant.v.currentTime};
    })()`,first);
    await run(`participant.sync(${local.pos},false,1,${local.at},false).then(()=>true)`,second);
    result.remoteSeek=await Promise.all([first,second].map((sid,i)=>run(`(async()=>{
      const h=participant.engine(), v=participant.v;
      h.subtitleDisplay=true;
      h.subtitleTrack=${i};
      for(let k=0;k<250;k++){
        const cue=[...v.textTracks].find(t=>t.mode==='showing')?.activeCues?.[0];
        if(cue && cue.text==='${i?'English':'中文'} 600')return {
          pos:v.currentTime,paused:v.paused,text:cue.text,language:h.subtitleTracks[h.subtitleTrack].lang};
        await new Promise(r=>setTimeout(r,20));
      }
      throw Error('independent subtitle selections');
    })()`,sid)));
    assert(result.remoteSeek.every(c=>c.paused && Math.abs(c.pos-600.17)<0.003));
    // Inject a stale participant, then send the same room status with
    // forceSeek=false to exercise automatic drift recovery.
    await sync(10.15,false,1);
    await run('participant.seek(7.3)',second);
    const before=await sample();
    await both('participant.sync(10.15,false,1,Date.now(),false).then(()=>true)');
    const after=await sample();
    assert(after.every(c=>c.paused&&Math.abs(c.pos-10.15)<0.003));
    result.recovery={before,after};
    await both('participant.close().then(()=>true)');
    console.error('Two tabs: peak corrected skew',Math.max(...result.samples.map(x=>x.skew)));
    return result;
  } finally { sessionId=first; }
}
