// Synthetic loopback origin and signed-file stand-in, never a real room.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFileSync, statSync, createReadStream} from 'node:fs';
import {join} from 'node:path';
import {once} from 'node:events';
import http from 'node:http';
import {createHandler} from './service.mjs';

const [fixture, bundle] = process.argv.slice(2);
const files = new Map([
  ['/normal.mp4',join(fixture,'original.mp4')],['/extra.srt',join(fixture,'extra.srt')],
  ['/hls.js','web/playback/hls-1.7.4.min.js']
]);
const mkv = join(fixture,'source.mkv');
assert.equal(createHash('sha256').update(readFileSync(files.get('/hls.js'))).digest('base64'),
  'z8cMyen8Y9BxkZ4IdnCrx2DI/RvIibiFiAJuTSIZO74=');
// A rebuilt Flutter integration test uses only the synthetic media routes.
function instrument(bundle){
  const raw = readFileSync(bundle,'utf8');
  assert.equal(createHash('sha256').update(raw).digest('hex'),
    '9909629623dc9106f1012dc2aa3f12b90d8a67e92fcf7becb2a9074681459488');
  const code=raw.replace('var s=A.cZl\nif(typeof dartMainRunner',
    'window.violet={A,B,t,$};return;\nif(typeof dartMainRunner');
  assert.notEqual(code,raw);
  // The checked-in Dart fix needs a rebuild. For this pinned artifact only,
  // apply its exact engine choice at the compiled selection site in memory.
  const probe='J.aG(k.canPlayType("application/vnd.apple.mpegurl"))!==0';
  assert.equal(code.split(probe).length,2);
  const adjusted=code.replace(probe,
    '!(new URL(n,location.href).pathname.includes("/api/violet-mkv/v1/")&&window.MediaSource&&MediaSource.isTypeSupported(\'video/mp4; codecs="avc1.42E01E, mp4a.40.2"\'))&&'+probe).replace(
    '"lowLatencyMode",!0,"backBufferLength",60', '"lowLatencyMode",!1,"backBufferLength",24,"maxBufferLength",12,"maxMaxBufferLength",24');
  assert(adjusted.includes('"maxBufferLength",12,"maxMaxBufferLength",24'));
  return adjusted;
}
const adjusted=bundle?instrument(bundle):null;
function file(req,res,path,type){
  const size=statSync(path).size;
  const m=/^bytes=(\d+)-(\d*)$/.exec(req.headers.range);
  const start=m?Number(m[1]):0,end=m?.[2]?Math.min(+m[2],size-1):size-1;
  if(start>end) return res.writeHead(416).end();
  if(m)res.setHeader('Content-Range',`bytes ${start}-${end}/${size}`);
  res.writeHead(m?206:200,{'Content-Type':type,'Content-Length':end-start+1,'Accept-Ranges':'bytes'});
  const stream=createReadStream(path,{start,end});
  res.on('close',()=>stream.destroy());
  stream.pipe(res);
}
async function listen(server){
  server.listen(0,'127.0.0.1');
  await once(server,'listening');
  return 'http://127.0.0.1:'+server.address().port;
}
const access=new Map([['alpha','one'],['beta','two'],['gamma','one']]);
const source='/api/playback-providers/test/alist/v1/files/violet_mkv/0';
const provider=http.createServer((req,res)=>{
  const u=new URL(req.url,'http://127.0.0.1');
  const token=u.searchParams.get('sig');
  if(u.pathname!==source || !access.has(token) || access.get(token)!==u.searchParams.get('uid') ||
    u.searchParams.get('exp')!=='2000000000') return res.writeHead(403).end();
  if(!req.headers.range) return res.writeHead(400).end();
  if(req.headers.range!=='bytes=0-0')console.error('range',req.headers.range);
  file(req,res,mkv,'video/x-matroska');
});
const handler=createHandler(await listen(provider),event=>console.error(JSON.stringify(event)));
const front=http.createServer((req,res)=>{
  res.setHeader('Cache-Control','no-store');
  if (!bundle && /^http:\/\/(localhost|127\.0\.0\.1):\d+$/.test(req.headers.origin)) {
    res.setHeader('Access-Control-Allow-Origin',req.headers.origin);
    res.setHeader('Vary','Origin');
  }
  if (req.url.startsWith('/api/violet-mkv/'))return handler(req,res);
  if(!bundle) return res.writeHead(404).end();
  if (req.url==='/') {
    res.setHeader('Content-Security-Policy',"default-src 'self'; style-src 'unsafe-inline'; worker-src 'self' blob:; media-src 'self' blob:");
    res.setHeader('Content-Type','text/html');
    return res.end('<!doctype html><body><script src="/hls.js"></script><script src="/violet.js"></script></body>');
  }
  if(req.url==='/violet.js')return res.writeHead(200,{'Content-Type':'text/javascript'}).end(adjusted);
  if(files.has(req.url))return file(req,res,files.get(req.url),req.url.endsWith('.js')?'text/javascript':req.url.endsWith('.srt')?'text/plain':'video/mp4');
  res.writeHead(404).end();
});
console.log(await listen(front)+'/');
