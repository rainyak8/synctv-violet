import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

export const media = {
  front: ['front.mp4', 'video/mp4', 'mp4'],
  tail: ['tail.mp4', 'video/mp4', 'mp4'],
  webm: ['vp9.webm', 'video/webm', 'webm'],
  mkv: ['avc.mkv', 'video/x-matroska', 'mkv'],
};

// Encode short clips, then remux 30 copies. The same H.264/AAC packets
// drive both MP4 layouts and MKV. Keyframes are about four seconds apart.
export function generate(dir, files, hd = false) {
  function ff(...args) {
    const result = spawnSync(process.env.FFMPEG || 'ffmpeg',
      ['-nostdin', '-v', 'error', '-n', ...args],
      { cwd: dir, stdio: 'inherit', windowsHide: true });
    if (result.error) throw result.error;
    if (result.status !== 0) throw Error('ffmpeg failed with exit code ' + result.status);
  }
  const input = [
    '-f', 'lavfi', '-i', hd ? 'testsrc2=size=1280x720:rate=24' : 'testsrc2=size=640x360:rate=25',
    '-f', 'lavfi', '-i', 'sine=frequency=460:sample_rate=48000', '-t', '12',
  ];
  if (files.some(file => file !== 'webm')) {
    ff(...input, '-c:v', 'libx264', '-preset', hd ? 'veryfast' : 'ultrafast',
      '-g', hd ? '96' : '100', '-bf', hd ? '2' : '0', '-b:v', hd ? '3000k' : '1500k',
      '-c:a', 'aac', '-threads', '2', 'clip.mp4');
    ff('-stream_loop', '29', '-i', 'clip.mp4', '-c', 'copy', 'tail.mp4',
      '-c', 'copy', '-movflags', '+faststart', 'front.mp4');
    if (files.includes('mkv')) ff('-i', 'front.mp4', '-c', 'copy', 'avc.mkv');
    for (const file of ['front.mp4', 'tail.mp4']) {
      const data = readFileSync(join(dir, file));
      const moov = data.indexOf('moov');
      const mdat = data.indexOf('mdat');
      if (moov < 0 || mdat < 0 || (moov < mdat) !== file.startsWith('front')) {
        throw Error('Unexpected index location in ' + file);
      }
    }
  }
  if (files.includes('webm')) {
    ff(...input, '-c:v', 'libvpx-vp9', '-deadline', 'realtime', '-cpu-used', '7',
      '-g', '100', '-b:v', '1200k', '-c:a', 'libopus', '-threads', '2', 'clip.webm');
    ff('-stream_loop', '29', '-i', 'clip.webm', '-c', 'copy', 'vp9.webm');
  }
}
