//! Bounded Matroska cue lookup. Never scan media bytes for tag signatures.
//! Preserve the selected video's codec private data and cluster timestamp.

const INFO: u64 = 0x1549_a966;
const TRACKS: u64 = 0x1654_ae6b;
const CUES: u64 = 0x1c53_bb6b;
const CLUSTER: u64 = 0x1f43_b675;
const MIB: usize = 1024 * 1024;

fn uint(bytes: &[u8]) -> Option<u64> {
    (1..=8)
        .contains(&bytes.len())
        .then(|| bytes.iter().fold(0_u64, |v, b| v << 8 | u64::from(*b)))
}

// For sizes the all-ones value is reserved for an unknown segment length.
fn vint(bytes: &mut &[u8], id: bool) -> Option<u64> {
    let len = bytes.first()?.leading_zeros() as usize + 1;
    if len > if id { 4 } else { 8 } {
        return None;
    }
    let (raw, rest) = bytes.split_at_checked(len)?;
    *bytes = rest;
    let value = uint(raw)?;
    if id {
        return Some(value);
    }
    let mask = (1_u64 << (7 * len)) - 1;
    let number = value & mask;
    Some(if number == mask { u64::MAX } else { number })
}

struct Element<'a> {
    id: u64,
    raw: &'a [u8],
    data: &'a [u8],
}

fn take<'a>(bytes: &mut &'a [u8]) -> Option<Element<'a>> {
    let original = *bytes;
    let id = vint(bytes, true)?;
    let size = usize::try_from(vint(bytes, false)?).ok()?;
    let (data, rest) = bytes.split_at_checked(size)?;
    *bytes = rest;
    Some(Element {
        id,
        data,
        raw: &original[..original.len() - rest.len()],
    })
}

fn field(mut bytes: &[u8], id: u64) -> Option<&[u8]> {
    let mut value = None;
    while !bytes.is_empty() {
        let entry = take(&mut bytes)?;
        if entry.id == id && value.replace(entry.data).is_some() {
            return None;
        }
    }
    value
}

fn video(mut tracks: &[u8]) -> Option<(u64, &[u8])> {
    while !tracks.is_empty() {
        let entry = take(&mut tracks)?;
        if entry.id != 0xae || uint(field(entry.data, 0x83)?)? != 1 {
            continue;
        }
        let track = uint(field(entry.data, 0xd7)?)?;
        let mut fields = entry.data;
        while !fields.is_empty() {
            let item = take(&mut fields)?;
            // Reject encrypted or compressed tracks and nonstandard time transforms.
            if matches!(item.id, 0x6d80 | 0x537f | 0x0023_314f)
                || (item.id == 0xb9 && uint(item.data)? != 1)
            {
                return None;
            }
        }
        let codec = field(entry.data, 0x86)?;
        let dimensions = field(entry.data, 0xe0)?;
        let pixels =
            uint(field(dimensions, 0xb0)?)?.checked_mul(uint(field(dimensions, 0xba)?)?)?;
        if track == 0
            || !(1..=9_437_184).contains(&pixels)
            || !matches!(
                codec,
                b"V_MPEG4/ISO/AVC"
                    | b"V_MPEGH/ISO/HEVC"
                    | b"V_AV1"
                    | b"V_VP8"
                    | b"V_VP9"
                    | b"V_MPEG2"
                    | b"V_MPEG4/ISO/ASP"
            )
        {
            return None;
        }
        return Some((track, entry.raw));
    }
    None
}

struct Head<'a> {
    ebml: &'a [u8],
    info: &'a [u8],
    track: &'a [u8],
    number: u64,
    base: u64,
    first: u64,
    index: u64,
    duration: f64,
    ticks_per_second: f64,
}

fn head(prefix: &[u8], total: Option<u64>) -> Option<Head<'_>> {
    if prefix.len() > 4 * MIB || total.is_some_and(|n| n < prefix.len() as u64) {
        return None;
    }
    let mut bytes = prefix;
    let ebml = take(&mut bytes)?;
    if ebml.id != 0x1a45_dfa3
        || ebml.raw.len() > 4096
        || field(ebml.data, 0x4282)? != b"matroska"
        || vint(&mut bytes, true)? != 0x1853_8067
    {
        return None;
    }
    let size = vint(&mut bytes, false)?;
    let base = (prefix.len() - bytes.len()) as u64;
    if size != u64::MAX && total.is_some_and(|n| n - base != size) {
        return None;
    }
    let mut info = None;
    let mut selected = None;
    let mut index = None;
    for _ in 0..128 {
        let pos = (prefix.len() - bytes.len()) as u64;
        let mut peek = bytes;
        if vint(&mut peek, true)? == CLUSTER {
            let info: Element<'_> = info?;
            let (number, track) = selected?;
            let duration = match field(info.data, 0x4489)? {
                v if v.len() == 4 => f64::from(f32::from_be_bytes(v.try_into().ok()?)),
                v if v.len() == 8 => f64::from_be_bytes(v.try_into().ok()?),
                _ => return None,
            };
            if !duration.is_finite() || duration <= 0.0 {
                return None;
            }
            let scale = match field(info.data, 0x002a_d7b1) {
                None => 1_000_000,
                Some(value) => u32::try_from(uint(value)?).ok()?,
            };
            if scale == 0 {
                return None;
            }
            return Some(Head {
                ebml: ebml.raw,
                info: info.raw,
                track,
                number,
                base,
                first: pos,
                index: index?,
                duration,
                ticks_per_second: 1_000_000_000.0 / f64::from(scale),
            });
        }
        let element = take(&mut bytes)?;
        match element.id {
            INFO if element.raw.len() <= 65536 && info.is_none() => info = Some(element),
            TRACKS if selected.is_none() => selected = Some(video(element.data)?),
            0x114d_9b74 if element.data.len() <= 65536 => {
                let mut seek = element.data;
                while !seek.is_empty() {
                    let item = take(&mut seek)?;
                    if item.id == 0x4dbb && uint(field(item.data, 0x53ab)?)? == CUES {
                        let off = base.checked_add(uint(field(item.data, 0x53ac)?)?)?;
                        if index.replace(off).is_some_and(|old| old != off) {
                            return None;
                        }
                    }
                }
            }
            CUES if element.raw.len() <= MIB => {
                if index.replace(pos).is_some_and(|old| old != pos) {
                    return None;
                }
            }
            0xec | 0xbf | 0x1254_c367 | 0x1043_a770 | 0x1941_a469 => {}
            _ => return None,
        }
    }
    None
}

pub(super) fn cues(prefix: &[u8], total: u64) -> Option<(u64, u64)> {
    let h = head(prefix, Some(total))?;
    let mut len = total.checked_sub(h.index)?.min(MIB as u64);
    if let Some(slice) = usize::try_from(h.index)
        .ok()
        .and_then(|pos| prefix.get(pos..))
        && slice.len() >= 12
    {
        let mut bytes = slice;
        if vint(&mut bytes, true)? != CUES {
            return None;
        }
        let size = vint(&mut bytes, false)?;
        let exact = size.checked_add((slice.len() - bytes.len()) as u64)?;
        if exact > len {
            return None;
        }
        len = exact;
    }
    (len >= 5).then(|| (h.index, h.index + len - 1))
}

#[cfg(test)]
pub(super) fn cluster(prefix: &[u8], table: &[u8], total: u64) -> Option<(u64, u64)> {
    cluster_near(prefix, table, total, None)
}

pub(super) fn cluster_near(
    prefix: &[u8],
    table: &[u8],
    total: u64,
    played_seconds: Option<f64>,
) -> Option<(u64, u64)> {
    let h = head(prefix, Some(total))?;
    let preferred = played_seconds.and_then(|seconds| {
        super::still_scene::scene_time(h.duration / h.ticks_per_second, seconds, 2.5)
            .map(|s| s * h.ticks_per_second)
            .or_else(|| {
                (seconds.is_finite() && seconds >= 3.0)
                    .then(|| ((seconds - 2.5) * h.ticks_per_second).min(h.duration / 4.0))
            })
    });
    let target = preferred.unwrap_or(h.duration / 4.0);
    if table.len() > MIB || h.index.checked_add(table.len() as u64)? > total {
        return None;
    }
    let mut bytes = table;
    let index = take(&mut bytes)?;
    let mut points = index.data;
    if index.id != CUES || (h.index < h.first && h.index + index.raw.len() as u64 > h.first) {
        return None;
    }
    let limit = if h.index < h.first { total } else { h.index };
    let mut start = None;
    let mut stop = limit;
    let mut best = f64::INFINITY;
    let mut previous = None;
    while !points.is_empty() {
        let cue = take(&mut points)?;
        if cue.id != 0xbb {
            continue;
        }
        let mut point = cue.data;
        let mut position = None;
        while !point.is_empty() {
            let item = take(&mut point)?;
            if item.id == 0xb7
                && uint(field(item.data, 0xf7)?)? == h.number
                && position.replace(uint(field(item.data, 0xf1)?)?).is_some()
            {
                return None;
            }
        }
        let Some(position) = position else {
            continue;
        };
        let offset = h.base.checked_add(position)?;
        let time = f64::from(u32::try_from(uint(field(cue.data, 0xb3)?)?).ok()?);
        if offset < h.first
            || offset.checked_add(5)? > limit
            || time >= h.duration
            || previous.is_some_and(|(t, p)| t >= time || p > offset)
        {
            return None;
        }
        previous = Some((time, offset));
        if let Some(raw) = usize::try_from(offset).ok().and_then(|p| prefix.get(p..))
            && raw.len() >= 4
            && !raw.starts_with(&[0x1f, 0x43, 0xb6, 0x75])
        {
            return None;
        }
        // Leave room for the small run of frames decoded from a video cue.
        let score = (time - target).abs()
            + if preferred.is_some() && time > target {
                h.duration
            } else {
                0.0
            };
        if score < best || (preferred.is_none() && start == Some(h.first) && offset > h.first) {
            start = Some(offset);
            best = score;
            stop = limit;
        } else if start.is_some_and(|p| offset > p) {
            stop = stop.min(offset);
        }
    }
    let start = start?;
    let length = (stop - start).min((2 * MIB) as u64);
    (length >= 5).then(|| (start, start + length - 1))
}

fn append(out: &mut Vec<u8>, kind: u64, payload: &[u8]) -> Option<()> {
    if out.len() + 8 + payload.len() >= 4 * MIB {
        return None;
    }
    out.extend_from_slice(&u32::try_from(kind).ok()?.to_be_bytes());
    out.extend_from_slice(&(0x1000_0000 | u32::try_from(payload.len()).ok()?).to_be_bytes());
    out.extend_from_slice(payload);
    Some(())
}

pub(super) fn movie(prefix: &[u8], data: &[u8]) -> Option<Vec<u8>> {
    let h = head(prefix, None)?;
    if data.len() > 2 * MIB {
        return None;
    }
    let mut bytes = data;
    if vint(&mut bytes, true)? != CLUSTER {
        return None;
    }
    let size = usize::try_from(vint(&mut bytes, false)?).ok()?;
    if size == usize::MAX {
        return None;
    }
    let partial = size > bytes.len();
    bytes = &bytes[..size.min(bytes.len())];
    let mut body = Vec::new();
    let mut timestamp = false;
    let mut key = false;
    // Keep complete video blocks only. A bounded read can end in the
    // middle of a block. Omit the incomplete tail and rewrite the size.
    while !bytes.is_empty() {
        let Some(entry) = take(&mut bytes) else {
            if partial {
                break;
            }
            return None;
        };
        let (mut block, simple) = match entry.id {
            0xe7 if !timestamp => {
                uint(entry.data)?;
                timestamp = true;
                body.extend_from_slice(entry.raw);
                continue;
            }
            0xa3 => (entry.data, true),
            0xa0 => (field(entry.data, 0xa1)?, false),
            0xec | 0xbf | 0xa7 | 0xab | 0x5854 => continue,
            _ => return None,
        };
        if vint(&mut block, false)? != h.number {
            continue;
        }
        if !timestamp || block.len() < 4 || block[2] & 6 != 0 {
            return None;
        }
        if !key {
            key = if simple {
                block[2] & 0x80 != 0
            } else {
                field(entry.data, 0xfb).is_none()
            };
        }
        if key {
            body.extend_from_slice(entry.raw);
        }
    }
    if !key {
        return None;
    }
    let mut out = h.ebml.to_vec();
    out.extend_from_slice(b"\x18\x53\x80\x67\x01\xff\xff\xff\xff\xff\xff\xff");
    out.extend_from_slice(h.info);
    append(&mut out, TRACKS, h.track)?;
    append(&mut out, CLUSTER, &body)?;
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write as _;
    use std::process::{Command, Stdio};

    #[test]
    fn rejects_bad_lengths_unknown_sizes_and_forged_headers() {
        assert!(take(&mut &b"\x00\x81"[..]).is_none());
        assert!(take(&mut &b"\xa3\xff"[..]).is_none());
        assert!(take(&mut &b"\xa3\x40\x00"[..2]).is_none());
        assert!(uint(&[0; 9]).is_none());
        // A Cues marker inside an unrelated payload cannot become an index.
        assert!(cues(b"\x1a\x45\xdf\xa3\x84\x1c\x53\xbb\x6b", 1000).is_none());
    }

    fn fixture(front: bool) -> Option<Vec<u8>> {
        let file = std::env::temp_dir().join(format!("violet-{}-{front}.mkv", std::process::id()));
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-nostdin","-loglevel","error","-n","-f","lavfi","-i",
            "testsrc2=size=640x360:rate=10:duration=8,drawbox=color=black:t=fill:enable=lt(t\\,1.5)"])
            .args(["-f","lavfi","-i","sine=duration=8","-c:a","aac"])
            .args(["-threads","1","-c:v","mpeg4","-g","10","-bf","0","-cluster_time_limit","1000"]);
        if front {
            cmd.args(["-cues_to_front", "1"]);
        }
        let result = cmd.arg(&file).status();
        if matches!(&result,Err(e) if e.kind()==std::io::ErrorKind::NotFound) {
            eprintln!("skipping local Matroska fixture without FFmpeg");
            return None;
        }
        assert!(result.expect("local fixture").success());
        let bytes = std::fs::read(&file).expect("load fixture");
        std::fs::remove_file(file).expect("remove fixture");
        Some(bytes)
    }

    #[test]
    fn reads_video_cues_and_decodes_a_standalone_non_black_cluster() {
        for front in [false, true] {
            let Some(file) = fixture(front) else {
                return;
            };
            let prefix = &file[..4096];
            let total = file.len() as u64;
            let (a, b) = cues(prefix, total).expect("cue range");
            assert!(b >= a && b - a < MIB as u64 && b < total);
            let table = &file[usize::try_from(a).expect("a")..=usize::try_from(b).expect("b")];
            assert!(cluster(prefix, &table[..4], total).is_none());
            let (start, end) = cluster(prefix, table, total).expect("video cue");
            let (watched, _) = cluster_near(prefix, table, total, Some(3.8)).expect("earlier cue");
            assert!(watched < start);
            assert_eq!(
                cluster_near(prefix, table, total, Some(f64::NAN)),
                Some((start, end))
            );
            assert!(end >= start && end - start < (2 * MIB) as u64 && end < total);
            assert!(start > head(prefix, Some(total)).expect("metadata").first);
            let data =
                &file[usize::try_from(start).expect("start")..=usize::try_from(end).expect("end")];
            assert!(movie(prefix, &data[..4]).is_none());
            assert!(movie(prefix, &data[1..]).is_none());
            let pipe = movie(prefix, &data[..data.len() - 1]).expect("partial cluster");
            assert!(pipe.len() < 4 * MIB);
            let mut decoder = Command::new("ffmpeg")
                .args([
                    "-nostdin",
                    "-loglevel",
                    "error",
                    "-threads",
                    "1",
                    "-f",
                    "matroska",
                    "-i",
                    "pipe:0",
                ])
                .args([
                    "-frames:v",
                    "1",
                    "-vf",
                    "scale=64:36",
                    "-pix_fmt",
                    "gray",
                    "-f",
                    "rawvideo",
                    "pipe:1",
                ])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .expect("decoder");
            decoder
                .stdin
                .take()
                .expect("pipe")
                .write_all(&pipe)
                .expect("write cluster");
            let out = decoder.wait_with_output().expect("read pixels");
            assert!(out.status.success());
            assert_eq!(out.stdout.len(), 64 * 36);
            assert!(out.stdout.iter().any(|v| *v > 128));
            eprintln!(
                "front={front} cue={} data={} movie={} non-black",
                table.len(),
                data.len(),
                pipe.len()
            );
        }
    }
}
