// Serialized and evaluated in our isolated Chrome page.
export async function playCase({ url, format, mode, start, jump, back, seconds, timeout,
  speed = 1, sustain = 0 }) {
  const video = document.createElement('video');
  Object.assign(video, { muted: true, playsInline: true, preload: 'auto', width: 640, height: 360 });
  document.body.appendChild(video);
  const t0 = performance.now();
  const time = () => Math.round(performance.now() - t0);
  const info = { events: [], stages: [], reader: false };
  const events = [
    'loadedmetadata', 'loadeddata', 'canplay', 'playing', 'seeking',
    'seeked', 'waiting', 'stalled', 'error', 'ended',
  ];
  for (const kind of events) {
    video.addEventListener(kind, () => {
      info.events.push({ kind, ms: time(), pos: +video.currentTime.toFixed(3), ready: video.readyState });
    });
  }
  const error = new Promise((_, reject) => {
    video.addEventListener('error', () => reject(Error('media error ' + video.error?.code)));
  });
  error.catch(() => {});
  async function limit(promise, stage) {
    let timer;
    try {
      return await Promise.race([promise, error, new Promise((_, reject) => {
        timer = setTimeout(() => reject(Error('timeout in ' + stage)), timeout);
      })]);
    } finally {
      clearTimeout(timer);
    }
  }

  function frame(pos) {
    return new Promise(resolve => {
      function onFrame(_, data) {
        if (Math.abs(data.mediaTime - pos) < 0.35 && !video.seeking) {
          resolve({ ms: time(), mediaTime: +data.mediaTime.toFixed(3) });
        } else if (video.isConnected) {
          video.requestVideoFrameCallback(onFrame);
        }
      }
      video.requestVideoFrameCallback(onFrame);
    });
  }
  async function advance(stage) {
    while (sustain ? time() - stage.playMs < sustain * 1000 :
      video.currentTime < stage.playPos + seconds || video.seeking || video.readyState < 2) {
      await new Promise(resolve => setTimeout(resolve, 20));
      if (video.error || !video.isConnected) return;
    }
  }

  let session;
  try {
    if (mode === 'reader') {
      session = await limit(window.VioletReader.open(url, format, video), 'open');
      info.reader = Boolean(session?.url);
    }
    info.prepareMs = time();
    const targets = [['open', start]];
    if (!sustain) targets.push(['cold', jump], ['back', back]);
    for (const [kind, pos] of targets) {
      const begins = kind === 'open' ? 0 : time();
      const ready = frame(pos);
      let playing;
      if (kind === 'open') {
        video.src = (session?.url || url) + (pos > 0 ? '#t=' + pos : '');
        video.defaultPlaybackRate = speed;
        video.load();
        video.playbackRate = speed;
        playing = video.play();
      } else {
        video.currentTime = pos;
      }
      const [shown] = await limit(Promise.all([ready, playing]), kind + ' frame');
      const stage = { kind, atMs: begins, frameMs: shown.ms - begins, shown: shown.mediaTime };
      info.stages.push(stage);
      const before = video.getVideoPlaybackQuality().totalVideoFrames;
      stage.playMs = time();
      stage.playPos = video.currentTime;
      await limit(advance(stage), kind + ' progression');
      const after = video.getVideoPlaybackQuality();
      Object.assign(stage, {
        untilMs: time(), position: +video.currentTime.toFixed(3),
        frames: after.totalVideoFrames - before, dropped: after.droppedVideoFrames,
      });
      stage.actualSpeed = +((video.currentTime - stage.playPos) * 1000 /
        Math.max(1, stage.untilMs - stage.playMs)).toFixed(3);
      if (stage.frames < 1) throw Error(kind + ' no decoded frames');
    }
    info.duration = +video.duration.toFixed(3);
    info.audioBytes = video.webkitAudioDecodedByteCount;
    info.completedMs = time();
  } catch (error) {
    info.error = String(error);
  } finally {
    info.stats = session?.stats?.() || null;
    video.pause();
    video.removeAttribute('src');
    video.load();
    video.remove();
    session?.dispose?.();
  }
  return info;
}
