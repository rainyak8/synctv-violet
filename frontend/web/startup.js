(() => {
  const startup = document.getElementById('startup');
  const retry = document.getElementById('startup-retry');
  const message = document.getElementById('startup-error');
  if (!startup || !retry || !message) return;
  const progress = startup.querySelector('progress');

  // Match the Flutter controllers. A stale preference must not affect the other.
  function preference(name) {
    try {
      return JSON.parse(window.localStorage.getItem('flutter.synctv.' + name));
    } catch {
      return null;
    }
  }
  const mode = preference('theme_mode');
  if (mode === 'light' ||
      (mode === 'system' && window.matchMedia('(prefers-color-scheme: light)').matches)) {
    document.documentElement.dataset.theme = 'light';
    document.getElementById('theme-color').content = '#F6F6F6';
  }
  const locale = preference('locale');
  const chinese = locale === 'simplifiedChinese' ||
    (locale !== 'english' && navigator.language.toLowerCase().startsWith('zh'));
  startup.lang = chinese ? 'zh-CN' : 'en';
  progress.setAttribute('aria-label', chinese ? '正在加载' : 'Loading');

  let waiting = false;
  let slow = false;
  let failed = false;
  let wasOffline = false;
  let check = null;
  let unreachable = false;

  function update() {
    if (!startup.isConnected) return;
    const offline = navigator.onLine === false;
    if (offline) wasOffline = true;
    if (!failed && !waiting && !wasOffline) return;
    let text;
    if (check) {
      text = chinese ? '正在检查连接…' : 'Checking the connection…';
    } else if (offline && unreachable) {
      text = chinese ? '暂时无法连接 Violet，请再试一次。' : 'Couldn’t reach Violet. Please try again.';
    } else if (offline) {
      text = chinese
        ? '可能已离线，请检查网络连接。'
        : 'You may be offline. Check your connection.';
    } else if (failed) {
      text = chinese ? '加载失败，请重试' : 'Unable to load Violet.';
    } else if (slow) {
      text = chinese
        ? '加载较慢，可以继续等待或重新加载。'
        : 'Still loading. Keep waiting or reload the page.';
    } else {
      text = chinese
        ? '正在加载 Violet，完成后会自动打开。'
        : 'Violet will open when loading finishes.';
    }
    if (message.textContent !== text) message.textContent = text;
    message.hidden = false;
    progress.hidden = failed;
    retry.hidden = !failed && !slow && !wasOffline;
    const action = failed || offline
      ? (chinese ? '重试' : 'Retry')
      : (chinese ? '重新加载' : 'Reload page');
    if (retry.textContent !== action) retry.textContent = action;
  }

  // Slow startup is still pending. Only user action may restart the page.
  const waitingTimer = setTimeout(() => { waiting = true; update(); }, 3000);
  const slowTimer = setTimeout(() => { slow = true; update(); }, 20000);
  function stopTimers() {
    clearTimeout(waitingTimer);
    clearTimeout(slowTimer);
  }
  function cancelCheck() {
    if (!check) return;
    clearTimeout(check.timer);
    check.controller.abort();
    check = null;
  }
  function networkChanged() {
    cancelCheck();
    unreachable = false;
    update();
  }
  async function reload() {
    if (!startup.isConnected || retry.hidden || check) return;
    if (navigator.onLine === false) {
      // Replacing this page on a disconnected browser loses the retry UI.
      // Any HTTP response (including 405) proves the origin can be reached.
      const controller = new AbortController();
      function unavailable() {
        cancelCheck();
        unreachable = true;
        update();
      }
      check = { controller, timer: setTimeout(unavailable, 4000) };
      update();
      try {
        await fetch(new URL('./', document.baseURI), {
          method: 'HEAD', mode: 'same-origin', credentials: 'omit',
          cache: 'no-store', redirect: 'manual', referrerPolicy: 'no-referrer',
          signal: controller.signal,
        });
      } catch {
        if (!controller.signal.aborted) unavailable();
        return;
      }
      if (controller.signal.aborted) return;
      clearTimeout(check.timer);
      check = null;
    }
    if (startup.isConnected) location.reload();
  }
  retry.addEventListener('click', reload);
  window.addEventListener('online', networkChanged);
  window.addEventListener('offline', networkChanged);
  update();

  function showStartupError(error) {
    console.error('Violet startup failed', error);
    failed = true;
    stopTimers();
    update();
  }

  function onStartupError(event) {
    showStartupError(event.detail);
  }

  function onResourceError(event) {
    const source = event.target instanceof HTMLScriptElement
      ? event.target.src
      : event.filename;
    if (source && /\/(flutter_bootstrap|main\.dart)\.js$/.test(
      new URL(source, document.baseURI).pathname,
    )) {
      showStartupError(event.error ?? new Error('Application script could not be loaded.'));
    }
  }

  window.addEventListener('error', onResourceError, { capture: true });
  window.addEventListener('synctv-startup-error', onStartupError);
  window.addEventListener('flutter-first-frame', () => {
    stopTimers();
    cancelCheck();
    retry.removeEventListener('click', reload);
    window.removeEventListener('online', networkChanged);
    window.removeEventListener('offline', networkChanged);
    window.removeEventListener('error', onResourceError, { capture: true });
    window.removeEventListener('synctv-startup-error', onStartupError);
  }, { once: true });
})();
