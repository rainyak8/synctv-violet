import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';

// Start our own browser with an empty profile. Connect only to the endpoint
// printed by this child, never to a desktop browser or an existing session.
export async function launch(dir) {
  const executable = process.env.CHROME_EXECUTABLE || (process.platform === 'win32'
    ? 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe'
    : 'google-chrome');
  const proc = spawn(executable, [
    '--user-data-dir=' + join(dir, 'profile'), '--headless=new', '--no-first-run',
    '--no-default-browser-check', '--disable-background-networking', '--disable-sync',
    '--disable-component-update', '--disable-extensions', '--remote-debugging-port=0',
    '--autoplay-policy=no-user-gesture-required', '--disable-renderer-backgrounding',
    '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1', 'about:blank',
  ], { windowsHide: true, stdio: ['ignore', 'ignore', 'pipe'] });
  const closed = once(proc, 'exit').catch(() => {});
  let socket;
  let serial = 0;
  const pending = new Map();

  function call(method, params = {}, sessionId) {
    return new Promise((resolve, reject) => {
      const id = ++serial;
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(Error(method + ' timed out'));
      }, 150000);
      pending.set(id, message => {
        clearTimeout(timer);
        if (message.error) reject(Error(message.error.message));
        else resolve(message.result);
      });
      socket.send(JSON.stringify({ id, method, params, sessionId }));
    });
  }

  async function close() {
    if (socket?.readyState === WebSocket.OPEN) {
      socket.send(JSON.stringify({ id: ++serial, method: 'Browser.close' }));
      socket.close();
    }
    if (proc.exitCode === null) await Promise.race([closed, wait(2000, null, { ref: false })]);
    if (proc.exitCode === null && proc.pid) {
      proc.kill();
      await closed;
    }
  }

  try {
    const endpoint = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(Error('Chrome start timed out')), 15000);
      proc.once('error', error => { clearTimeout(timer); reject(error); });
      proc.stderr.on('data', chunk => {
        const match = String(chunk).match(/DevTools listening on (ws:\/\/127\.0\.0\.1:\d+\/devtools\/browser\/[\w-]+)/);
        if (match) {
          clearTimeout(timer);
          resolve(match[1]);
        }
      });
    });
    socket = new WebSocket(endpoint);
    socket.onmessage = event => {
      const message = JSON.parse(event.data);
      const accept = pending.get(message.id);
      if (accept) {
        pending.delete(message.id);
        accept(message);
      }
    };
    socket.onclose = () => {
      for (const accept of pending.values()) accept({ error: { message: 'Chrome closed' } });
      pending.clear();
    };
    await new Promise((resolve, reject) => {
      socket.onopen = resolve;
      socket.onerror = reject;
    });
    const version = (await call('Browser.getVersion')).product;
    const { targetId } = await call('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await call('Target.attachToTarget', { targetId, flatten: true });

    async function evaluate(fn, arg) {
      const expression = '(' + fn.toString() + ')(' + JSON.stringify(arg) + ')';
      const response = await call('Runtime.evaluate', {
        expression, awaitPromise: true, returnByValue: true,
      }, sessionId);
      const details = response.exceptionDetails;
      if (details) throw Error(details.exception?.description || details.text);
      return response.result.value;
    }

    async function navigate(url) {
      await call('Page.navigate', { url }, sessionId);
      for (let i = 0; i < 150; i++) {
        await wait(80);
        const loaded = await evaluate(expected =>
          document.readyState === 'complete' && location.href === expected, url
        ).catch(() => false);
        if (loaded) return;
      }
      throw Error('Test page failed to load');
    }

    // A lifecycle transition to active can still leave the document hidden.
    // Keep another tab in front until the test explicitly returns.
    async function background(ms) {
      const peer = await call('Target.createTarget', { url: 'about:blank' });
      if (ms) {
        await call('Page.setWebLifecycleState', { state: 'frozen' }, sessionId);
        await wait(ms);
        await call('Page.setWebLifecycleState', { state: 'active' }, sessionId);
      }
      return async () => {
        await call('Target.activateTarget', { targetId });
        await call('Target.closeTarget', { targetId: peer.targetId });
      };
    }

    return { evaluate, navigate, version, close, background };
  } catch (error) {
    await close();
    throw error;
  }
}
