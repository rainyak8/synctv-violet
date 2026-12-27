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
