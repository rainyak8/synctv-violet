import {strict as assert} from 'node:assert';
import {test} from 'node:test';
import {Cache} from './service.mjs';

test('only a touched block survives pressure from the next segment', async () => {
  for (const touch of [true,false]) {
    const cache=new Cache(4,60000);
    const signal=new AbortController().signal;
    const read=(key,touch)=>cache.get(key,signal,async()=>Buffer.alloc(2),undefined,touch);
    const head=await read('header');
    await read('first');
    assert.equal(await read('header',touch),head);
    await read('next');
    assert.equal((await read('header'))===head,touch);
    assert.equal(cache.bytes,4);
  }
});

test('a moved block expires on time even behind a newer, unexpired block', async t => {
  let now=100;
  t.mock.method(Date,'now',()=>now);
  const cache=new Cache(4,100);
  const signal=new AbortController().signal;
  const read=key=>cache.get(key,signal,async()=>Buffer.alloc(2),undefined,true);
  const head=await read('header');
  now=150;
  const media=await read('media');
  now=199;
  assert.equal(await read('header'),head);
  now=200;
  assert.notEqual(await read('header'),head);
  assert.equal(await read('media'),media);
  assert.equal(cache.bytes,4);
});

test('a disconnected waiter leaves immediately while a shared fill continues', async () => {
  const cache=new Cache(4,60000);
  const cancelled=new AbortController();
  const active=new AbortController();
  const gate=Promise.withResolvers();
  let shared;
  const first=cache.get('segment',cancelled.signal,signal=>{
    shared=signal;
    return gate.promise;
  });
  const second=cache.get('segment',active.signal,()=>assert.fail('duplicate encode'));
  const finished=assert.rejects(first,{name:'AbortError'}).then(()=>'aborted');
  cancelled.abort();
  try {
    assert.equal(await Promise.race([finished,new Promise(resolve=>setImmediate(resolve))]),'aborted');
    assert.equal(shared.aborted,false);
  } finally {
    gate.resolve(Buffer.of(1));
    await finished;
  }
  assert.deepEqual(await second,Buffer.of(1));
  assert.equal(cache.bytes,1);
  assert.equal(cache.pending.size,0);
});
