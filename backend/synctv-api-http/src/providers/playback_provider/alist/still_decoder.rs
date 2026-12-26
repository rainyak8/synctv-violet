use std::{process::Stdio, time::Duration};

use bytes::Bytes;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::Command,
    time::timeout,
};

pub(super) const MAX_PREFIX: usize = 4 * 1024 * 1024;
const MAX_JPEG: usize = 512 * 1024;

// Do not let FFmpeg probe arbitrary inputs (in particular playlists). The
// demuxer is chosen from the bytes alone, never from a supplied MIME or URL.
fn demuxer(prefix: &[u8]) -> Option<&'static str> {
    const ASF_HEADER: &[u8; 16] =
        b"\x30\x26\xb2\x75\x8e\x66\xcf\x11\xa6\xd9\x00\xaa\x00\x62\xce\x6c";
    if !(16..=MAX_PREFIX).contains(&prefix.len()) {
        return None;
    }
    match prefix {
        [0x1a, 0x45, 0xdf, 0xa3, ..] => Some("matroska"),
        _ if &prefix[4..8] == b"ftyp" => Some("mov"),
        _ if prefix.starts_with(b"RIFF") && &prefix[8..12] == b"AVI " => Some("avi"),
        _ if prefix.starts_with(ASF_HEADER) => Some("asf"),
        _ => None,
    }
}

// Sample the opening at a modest cadence. A black lead-in must not occupy
// the entire poster cache lifetime. Limit the filter to small 8-bit frames.
const FILTER: &str = concat!(
    "select='not(mod(n,6))',",
    "scale='min(iw,960)':'min(ih,540)':force_original_aspect_ratio=decrease:force_divisible_by=2,",
    "format=yuv420p,blackframe=amount=0:threshold=40,",
    "metadata=mode=select:key=lavfi.blackframe.pblack:value=82:function=less,thumbnail=12,format=yuvj420p",
);

pub(super) async fn random_access(bytes: &[u8], format: &str) -> Option<Bytes> {
    if !matches!(format, "h264" | "hevc")
        || bytes.len() > MAX_PREFIX
        || !bytes.starts_with(&[0, 0, 0, 1])
    {
        return None;
    }
    timeout(Duration::from_secs(3), decode_one(bytes, format))
        .await
        .ok()?
}

pub(super) async fn decode(prefix: &[u8]) -> Option<Bytes> {
    let format = demuxer(prefix)?;
    timeout(Duration::from_secs(4), decode_one(prefix, format))
        .await
        .ok()?
}

async fn decode_one(prefix: &[u8], format: &str) -> Option<Bytes> {
    let mut command = Command::new("ffmpeg");
    command.env_clear();
    if let Some(path) = std::env::var_os("PATH") {
        command.env("PATH", path);
    }
    let mut child = command
        .kill_on_drop(true)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .args(["-nostdin", "-loglevel", "quiet", "-cpucount", "1"])
        .args(["-threads", "1", "-filter_threads", "1"])
        .args(["-max_alloc", "67108864", "-max_pixels", "9437184"])
        .args(["-max_streams", "48", "-probesize", "1048576"])
        .args(["-analyzeduration", "500000"])
        .args([
            "-protocol_whitelist",
            "pipe",
            "-codec_whitelist",
            concat!(
                "h264,hevc,av1,libaom-av1,libdav1d,vp8,vp9,libvpx,libvpx-vp9,",
                "mpeg1video,mpeg2video,mpeg4,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,vc1,h263,mjpeg"
            ),
        ])
        .args(["-f", format, "-i", "pipe:0", "-map", "0:V:0"])
        .args(["-an", "-sn", "-dn", "-map_metadata", "-1"])
        .args(["-frames:v", "1", "-vf", FILTER, "-c:v", "mjpeg"])
        .args(["-q:v", "4", "-threads", "1", "-f", "image2pipe", "pipe:1"])
        .spawn()
        .ok()?;
    let mut input = child.stdin.take()?;
    let output = child.stdout.take()?;
    // Drain stdout while writing. FFmpeg may close stdin as soon as it has
    // one frame. Dropping the future kills the child even during a blocked IO.
    let write = async move {
        let _ = input.write_all(prefix).await;
    };
    let read = async move {
        let mut jpeg = Vec::new();
        output
            .take(MAX_JPEG as u64 + 1)
            .read_to_end(&mut jpeg)
            .await
            .ok()?;
        (jpeg.len() <= MAX_JPEG && jpeg.starts_with(b"\xff\xd8\xff") && jpeg.ends_with(b"\xff\xd9"))
            .then(|| Bytes::from(jpeg))
    };
    let ((), jpeg) = tokio::join!(write, read);
    let jpeg = jpeg?;
    child.wait().await.ok()?.success().then_some(jpeg)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_unbounded_input_playlists_and_unrelated_containers() {
        assert_eq!(demuxer(b"#EXTM3U\n#EXTINF:1,\n"), None);
        assert_eq!(demuxer(b"RIFF....WAVEfmt "), None);
        assert_eq!(demuxer(b"\x1a\x45\xdf\xa3"), None);
        let mut large = vec![0; MAX_PREFIX + 1];
        large[4..8].copy_from_slice(b"ftyp");
        assert_eq!(demuxer(&large), None);
        assert_eq!(demuxer(&large[..16]), Some("mov"));
    }

    #[tokio::test]
    async fn extracts_a_non_black_frame_from_a_partial_movie() {
        const SOURCE: &str = concat!(
            "testsrc2=size=320x180:rate=24:duration=3,",
            "drawbox=color=black:t=fill:enable=lt(t\\,0.7)"
        );
        for muxer in ["matroska", "mp4"] {
            let mut fixture = Command::new("ffmpeg");
            fixture
                .args([
                    "-nostdin",
                    "-loglevel",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    SOURCE,
                ])
                .args(["-threads", "1", "-c:v", "mpeg4"]);
            if muxer == "mp4" {
                fixture.args(["-movflags", "+frag_keyframe+empty_moov"]);
            }
            let result = fixture.args(["-f", muxer, "pipe:1"]).output().await;
            if matches!(&result, Err(err) if err.kind() == std::io::ErrorKind::NotFound) {
                eprintln!("skipping movie fixture test without FFmpeg");
                return;
            }
            let movie = result.expect("run local FFmpeg");
            assert!(movie.status.success());
            let prefix = &movie.stdout[..movie.stdout.len() / 2];
            let jpeg = decode(prefix).await.expect("JPEG after black lead-in");
            assert!(jpeg.len() > 2048 && jpeg.len() <= MAX_JPEG);
        }
    }
}
