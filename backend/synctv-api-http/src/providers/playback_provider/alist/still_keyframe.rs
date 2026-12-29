//! Extract a single video sync sample from a regular self-contained MP4.
//! All offsets are relative to the original file. Walk fixed box paths only.

use std::ops::Range;

const MAX_SAMPLE: usize = 2 * 1024 * 1024;
const MAX_INDEX: usize = 4 * 1024 * 1024;
const MAX_CONFIG: usize = 128 * 1024;

pub(super) struct Keyframe {
    pub(super) start: u64,
    pub(super) end: u64,
    pub(super) demuxer: &'static str,
    width: usize,
    parameters: Vec<u8>,
}

fn word(data: &[u8]) -> Option<u32> {
    Some(u32::from_be_bytes(data.get(..4)?.try_into().ok()?))
}

fn short(data: &[u8]) -> Option<u16> {
    Some(u16::from_be_bytes(data.get(..2)?.try_into().ok()?))
}

fn header(data: &[u8]) -> Option<(&[u8; 4], usize, u64)> {
    let kind = data.get(4..8)?.try_into().ok()?;
    match word(data)? {
        1 => {
            let len = u64::from_be_bytes(data.get(8..16)?.try_into().ok()?);
            (len >= 16).then_some((kind, 16, len))
        }
        len if len >= 8 => Some((kind, 8, u64::from(len))),
        _ => None,
    }
}

/// Hint only. Never scan payloads for box names. Leave room for a free
/// box and the media header, then let locate validate the full layout.
pub(super) fn front_index_size(prefix: &[u8]) -> Option<u64> {
    let (b"ftyp", head, first) = header(prefix)? else {
        return None;
    };
    if first < head as u64 + 8 {
        return None;
    }
    let rest = prefix.get(usize::try_from(first).ok()?..)?;
    let (b"moov", _, len) = header(rest)? else {
        return None;
    };
    let end = first.checked_add(len)?.checked_add(32)?;
    (end <= MAX_INDEX as u64).then_some(end)
}

fn pop<'a>(data: &mut &'a [u8]) -> Option<(&'a [u8; 4], &'a [u8])> {
    let (kind, head, len) = header(data)?;
    let (atom, rest) = data.split_at_checked(usize::try_from(len).ok()?)?;
    *data = rest;
    Some((kind, atom.get(head..)?))
}

fn child<'a>(mut data: &'a [u8], name: &[u8]) -> Option<&'a [u8]> {
    let mut found = None;
    while !data.is_empty() {
        let (kind, body) = pop(&mut data)?;
        if matches!(
            kind,
            b"cmov" | b"mvex" | b"pssh" | b"senc" | b"saio" | b"sinf" | b"rmra"
        ) {
            return None;
        }
        if kind == name && found.replace(body).is_some() {
            return None;
        }
    }
    found
}

fn layout<'a>(
    prefix: &'a [u8],
    tail: Option<&'a [u8]>,
    total: u64,
) -> Option<(&'a [u8], Range<u64>)> {
    if prefix.len() > MAX_INDEX || total < prefix.len() as u64 || prefix.get(4..8)? != b"ftyp" {
        return None;
    }
    let mut data = prefix;
    let mut index = None;
    loop {
        let (kind, head, size) = header(data)?;
        let position = (prefix.len() - data.len()) as u64;
        match kind {
            b"ftyp" if position == 0 && size >= head as u64 + 8 => {}
            b"free" | b"skip" | b"wide" => {}
            b"moov" if index.is_none() && tail.is_none() => {
                index = Some(pop(&mut data)?.1);
                continue;
            }
            b"mdat" if size > head as u64 => {
                let media = position + head as u64..position.checked_add(size)?;
                if let Some(moov) = index {
                    return (media.end == total).then_some((moov, media));
                }
                let overlap =
                    prefix.get(usize::try_from(media.end.min(prefix.len() as u64)).ok()?..)?;
                let mut bytes = tail.unwrap_or(overlap);
                if bytes.len() > MAX_INDEX
                    || !bytes.starts_with(overlap)
                    || media.end.checked_add(bytes.len() as u64)? != total
                {
                    return None;
                }
                let (kind, moov) = pop(&mut bytes)?;
                return (kind == b"moov" && bytes.is_empty()).then_some((moov, media));
            }
            _ => return None,
        }
        pop(&mut data)?;
    }
}

fn table(data: &[u8], width: usize) -> Option<&[u8]> {
    let count = usize::try_from(word(data.get(4..)?)?).ok()?;
    let entries = data.get(8..)?;
    (word(data)? == 0 && count > 0 && count.checked_mul(width)? == entries.len()).then_some(entries)
}

fn sync_sample(entries: &[u8], count: usize, played: Option<usize>) -> Option<usize> {
    let target = played.unwrap_or(count / 4);
    let mut previous = 0;
    let mut best = None;
    for entry in table(entries, 4)?.as_chunks::<4>().0 {
        let n = usize::try_from(word(entry)?).ok()?;
        if n <= previous || n > count {
            return None;
        }
        previous = n;
        // Avoid the opening IDR when any later random access point exists.
        let avoid = played.map_or(n == 1, |_| n - 1 > target);
        let score = (avoid, (n - 1).abs_diff(target), n - 1);
        best = Some(best.map_or(score, |old| score.min(old)));
    }
    best.map(|(_, _, sample)| sample)
}

// Map progress through the video track's time-to-sample table. This is
// only a choice among validated random access samples, never a byte offset.
fn played_sample(mdia: &[u8], stbl: &[u8], seconds: f64) -> Option<usize> {
    if !seconds.is_finite() || seconds < 0.0 {
        return None;
    }
    let mdhd = child(mdia, b"mdhd")?;
    let scale = match mdhd.first()? {
        0 => word(mdhd.get(12..)?)?,
        1 => word(mdhd.get(20..)?)?,
        _ => return None,
    };
    if scale == 0 {
        return None;
    }
    let runs = table(child(stbl, b"stts")?, 8)?.as_chunks::<8>().0;
    let duration_ticks = runs.iter().try_fold(0_u64, |total, row| {
        let n = u64::from(word(row)?);
        let delta = u64::from(word(&row[4..])?);
        (n > 0 && delta > 0).then_some(())?;
        total.checked_add(n * delta)
    })?;
    let whole = u32::try_from(duration_ticks / u64::from(scale)).ok()?;
    let remainder = u32::try_from(duration_ticks % u64::from(scale)).ok()?;
    let length = f64::from(whole) + f64::from(remainder) / f64::from(scale);
    let target = super::still_scene::scene_time(length, seconds, 1.0).or_else(|| {
        (seconds >= 3.0 && seconds - 1.0 < length).then_some((seconds - 1.0).min(length / 4.0))
    })?;
    sample_at_time(runs, scale, target)
}

fn sample_at_time(runs: &[[u8; 8]], scale: u32, target: f64) -> Option<usize> {
    let mut ticks = std::time::Duration::try_from_secs_f64(target)
        .ok()?
        .as_nanos()
        .checked_mul(u128::from(scale))?
        / 1_000_000_000;
    let mut sample = 0usize;
    for run in runs {
        let n = word(run)?;
        let delta = word(&run[4..])?;
        if n == 0 || delta == 0 {
            return None;
        }
        let span = u128::from(n) * u128::from(delta);
        if ticks < span {
            let offset = usize::try_from(ticks / u128::from(delta)).ok()?;
            return sample.checked_add(offset);
        }
        sample = sample.checked_add(usize::try_from(n).ok()?)?;
        ticks -= span;
    }
    None
}

fn chunk_offsets(mut stbl: &[u8]) -> Option<(&[u8], usize)> {
    let mut offsets = None;
    while !stbl.is_empty() {
        let (kind, body) = pop(&mut stbl)?;
        let width = match kind {
            b"stco" => 4,
            b"co64" => 8,
            _ => continue,
        };
        if offsets.replace((table(body, width)?, width)).is_some() {
            return None;
        }
    }
    offsets
}

#[cfg(test)]
fn sample_extent(stbl: &[u8], media: &Range<u64>) -> Option<(u64, u64)> {
    sample_extent_near(stbl, media, None)
}

fn sample_extent_near(
    stbl: &[u8],
    media: &Range<u64>,
    played: Option<usize>,
) -> Option<(u64, u64)> {
    let sizes = child(stbl, b"stsz")?;
    let fixed = usize::try_from(word(sizes.get(4..)?)?).ok()?;
    let count = usize::try_from(word(sizes.get(8..)?)?).ok()?;
    if word(sizes)? != 0
        || !(1..=2_000_000).contains(&count)
        || sizes.len() != 12 + if fixed == 0 { count * 4 } else { 0 }
    {
        return None;
    }
    let selected = sync_sample(child(stbl, b"stss")?, count, played)?;
    let map = table(child(stbl, b"stsc")?, 12)?;
    let (offsets, width) = chunk_offsets(stbl)?;
    let mut run = map.as_chunks::<12>().0.iter().peekable();
    let mut per_chunk = 0;
    let mut sample = 0;
    let mut extent = None;
    let mut previous_end = media.start;
    for (i, entry) in offsets.chunks_exact(width).enumerate() {
        if let Some(next) = run.peek() {
            let first = usize::try_from(word(*next)?).ok()?;
            if first < i + 1 {
                return None;
            }
            if first == i + 1 {
                let row = run.next()?;
                per_chunk = usize::try_from(word(&row[4..])?).ok()?;
                if word(&row[8..])? != 1 {
                    return None;
                }
            }
        }
        if per_chunk == 0 || per_chunk > count - sample {
            return None;
        }
        let mut pos = if width == 8 {
            u64::from_be_bytes(entry.try_into().ok()?)
        } else {
            u64::from(word(entry)?)
        };
        if pos < previous_end {
            return None;
        }
        if fixed > 0 {
            // Constant sizes have no per-sample table. Keep the work
            // proportional to the number of chunk entries on disk.
            let length = fixed as u64;
            previous_end = pos.checked_add((per_chunk as u64).checked_mul(length)?)?;
            if previous_end > media.end || fixed > MAX_SAMPLE {
                return None;
            }
            if (sample..sample + per_chunk).contains(&selected) {
                let start = pos + (selected - sample) as u64 * length;
                extent = Some((start, start + length - 1));
            }
            sample += per_chunk;
            continue;
        }
        for _ in 0..per_chunk {
            let len = usize::try_from(word(&sizes[12 + sample * 4..])?).ok()?;
            let end = pos.checked_add(len as u64)?;
            if len == 0 || end > media.end {
                return None;
            }
            if sample == selected {
                if len > MAX_SAMPLE {
                    return None;
                }
                extent = Some((pos, end - 1));
            }
            pos = end;
            sample += 1;
        }
        previous_end = pos;
    }
    if run.next().is_some() || sample != count {
        return None;
    }
    extent
}

fn nal_type(unit: &[u8], hevc: bool) -> Option<u8> {
    if *unit.first()? & 0x80 != 0 {
        return None;
    }
    if hevc {
        (unit.len() >= 3 && unit[1] & 7 != 0).then_some((unit[0] >> 1) & 63)
    } else {
        (unit.len() >= 2).then_some(unit[0] & 31)
    }
}

fn take_unit<'a>(data: &mut &'a [u8], width: usize) -> Option<&'a [u8]> {
    let (size, rest) = data.split_at_checked(width)?;
    let len = size.iter().try_fold(0_usize, |v, b| {
        v.checked_mul(256)?.checked_add(usize::from(*b))
    })?;
    let (unit, more) = rest.split_at_checked(len)?;
    *data = more;
    Some(unit)
}

fn parameter_sets(config: &[u8], hevc: bool) -> Option<(usize, Vec<u8>)> {
    if config.len() > MAX_CONFIG || *config.first()? != 1 {
        return None;
    }
    let width = usize::from(config.get(if hevc { 21 } else { 4 })? & 3) + 1;
    if width == 3 {
        return None;
    }
    let mut parameters = Vec::new();
    let mut append = |unit: &[u8], expected: u8| {
        if nal_type(unit, hevc)? != expected || parameters.len() + 4 + unit.len() > MAX_CONFIG {
            return None;
        }
        parameters.extend_from_slice(&[0, 0, 0, 1]);
        parameters.extend_from_slice(unit);
        Some(())
    };
    if hevc {
        let mut arrays = config.get(23..)?;
        let mut present = 0;
        for _ in 0..config[22] {
            let kind = *arrays.first()? & 63;
            let count = short(&arrays[1..])?;
            arrays = arrays.get(3..)?;
            for _ in 0..count {
                let unit = take_unit(&mut arrays, 2)?;
                if (32..=34).contains(&kind) {
                    append(unit, kind)?;
                    present |= 1 << (kind - 32);
                }
            }
        }
        if present != 7 || !arrays.is_empty() {
            return None;
        }
    } else {
        let mut sets = config.get(6..)?;
        let sps_count = config[5] & 31;
        if sps_count == 0 {
            return None;
        }
        for _ in 0..sps_count {
            append(take_unit(&mut sets, 2)?, 7)?;
        }
        let pps_count = *sets.first()?;
        if pps_count == 0 {
            return None;
        }
        sets = sets.get(1..)?;
        for _ in 0..pps_count {
            append(take_unit(&mut sets, 2)?, 8)?;
        }
        // High profiles may carry optional SPS extension fields.
    }
    Some((width, parameters))
}

impl Keyframe {
    pub(super) fn annex_b(&self, mut sample: &[u8]) -> Option<Vec<u8>> {
        if sample.len() > MAX_SAMPLE
            || self.end.checked_sub(self.start)?.checked_add(1)? != sample.len() as u64
        {
            return None;
        }
        let hevc = self.demuxer == "hevc";
        let mut output = self.parameters.clone();
        let mut random_access = false;
        for _ in 0..4096 {
            if sample.is_empty() {
                return random_access.then_some(output);
            }
            let unit = take_unit(&mut sample, self.width)?;
            let kind = nal_type(unit, hevc)?;
            random_access |= if hevc {
                (16..=21).contains(&kind)
            } else {
                kind == 5
            };
            output.extend_from_slice(&[0, 0, 0, 1]);
            output.extend_from_slice(unit);
        }
        None
    }
}

fn video_track(track_media: &[u8], media: &Range<u64>, played: Option<f64>) -> Option<Keyframe> {
    let minf = child(track_media, b"minf")?;
    let refs = child(child(minf, b"dinf")?, b"dref")?;
    if refs != b"\0\0\0\0\0\0\0\x01\0\0\0\x0curl \0\0\0\x01" {
        return None;
    }
    let stbl = child(minf, b"stbl")?;
    let descriptions = child(stbl, b"stsd")?;
    if descriptions.get(..8)? != 1_u64.to_be_bytes() {
        return None;
    }
    let mut entries = descriptions.get(8..)?;
    let (kind, visual) = pop(&mut entries)?;
    if !entries.is_empty() || short(visual.get(6..)?)? != 1 {
        return None;
    }
    let x = u32::from(short(visual.get(24..)?)?);
    let y = u32::from(short(visual.get(26..)?)?);
    if x == 0 || y == 0 || x * y > 9_437_184 {
        return None;
    }
    let (demuxer, config) = match kind {
        b"avc1" | b"avc3" => ("h264", b"avcC"),
        b"hvc1" | b"hev1" => ("hevc", b"hvcC"),
        _ => return None,
    };
    let (width, parameters) = parameter_sets(child(visual.get(78..)?, config)?, demuxer == "hevc")?;
    let preferred = played.and_then(|seconds| played_sample(track_media, stbl, seconds));
    let (start, end) = sample_extent_near(stbl, media, preferred)?;
    Some(Keyframe {
        start,
        end,
        demuxer,
        width,
        parameters,
    })
}

#[cfg(test)]
pub(super) fn locate(prefix: &[u8], tail: Option<&[u8]>, total: u64) -> Option<Keyframe> {
    locate_near(prefix, tail, total, None)
}

pub(super) fn locate_near(
    prefix: &[u8],
    tail: Option<&[u8]>,
    total: u64,
    played: Option<f64>,
) -> Option<Keyframe> {
    let (mut moov, media) = layout(prefix, tail, total)?;
    let mut frame = None;
    while !moov.is_empty() {
        let (kind, body) = pop(&mut moov)?;
        match kind {
            b"mvex" | b"cmov" | b"pssh" | b"rmra" => return None,
            b"trak" if frame.is_none() => {
                let track = child(body, b"mdia")?;
                if child(track, b"hdlr")?.get(8..12)? == b"vide" {
                    // Never take a secondary picture track just because the
                    // primary stream has an unsupported or damaged index.
                    // Let the normal video-only demuxer handle that case.
                    frame = Some(video_track(track, &media, played)?);
                }
            }
            _ => {}
        }
    }
    frame
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write as _;
    use std::process::{Command, Stdio};

    fn atom(kind: &[u8], payload: &[u8]) -> Vec<u8> {
        let len = u32::try_from(8 + payload.len()).expect("box size");
        [len.to_be_bytes().as_slice(), kind, payload].concat()
    }

    #[test]
    fn indexes_the_episode_not_only_the_opening() {
        let mut mdhd = [0_u8; 16];
        mdhd[12..].copy_from_slice(&1_000u32.to_be_bytes());
        let media = atom(b"mdhd", &mdhd);
        let timings = [0, 1, 90_000, 40].map(u32::to_be_bytes).concat();
        let stbl = atom(b"stts", &timings);
        assert_eq!(played_sample(&media, &stbl, 0.0), Some(9000));
        assert_eq!(played_sample(&media, &stbl, 15.0), Some(9000));
        assert_eq!(played_sample(&media, &stbl, 2401.0), Some(60000));
        assert_eq!(played_sample(&media, &stbl, 3600.0), Some(81000));
        let sync = [0, 4, 1, 3741, 59991, 81001].map(u32::to_be_bytes).concat();
        assert_eq!(sync_sample(&sync, 90_000, Some(60000)), Some(59990));
    }

    #[test]
    fn short_clips_keep_the_time_based_quarter_limit() {
        let mut mdhd = [0_u8; 16];
        mdhd[12..].copy_from_slice(&1_000u32.to_be_bytes());
        let media = atom(b"mdhd", &mdhd);
        let timings = [0, 2, 200, 50, 440, 250].map(u32::to_be_bytes).concat();
        let stbl = atom(b"stts", &timings);
        // 120 s, quarter at 30 s, per-run durations change at 10 s.
        assert_eq!(played_sample(&media, &stbl, 100.0), Some(280));
        assert_eq!(played_sample(&media, &stbl, 12.0), Some(204));
        assert_eq!(played_sample(&media, &stbl, 200.0), None);
        let invalid = [0, 1, 200, 0].map(u32::to_be_bytes).concat();
        assert_eq!(played_sample(&media, &atom(b"stts", &invalid), 5.0), None);
    }

    #[test]
    fn prefers_a_watched_sync_sample_with_variable_frame_times() {
        let mut mdhd = [0_u8; 16];
        mdhd[12..].copy_from_slice(&1_000u32.to_be_bytes());
        let media = atom(b"mdhd", &mdhd);
        let timings = [0, 2, 80, 25, 30, 100].map(u32::to_be_bytes).concat();
        let stbl = atom(b"stts", &timings);
        let runs = table(&timings, 8).expect("timing table").as_chunks::<8>().0;
        assert_eq!(sample_at_time(runs, 1000, 2.5), Some(85));
        assert_eq!(sample_at_time(runs, 1000, 5.0), None);
        assert_eq!(played_sample(&media, &stbl, 3.5), Some(50));
        assert_eq!(played_sample(&media, &stbl, f64::NAN), None);
        assert_eq!(played_sample(&media, &stbl, 2.0), None);
        assert_eq!(played_sample(&media, &stbl, 120.0), None);
        let sync = [0, 4, 1, 41, 81, 101].map(u32::to_be_bytes).concat();
        assert_eq!(sync_sample(&sync, 440, Some(85)), Some(80));
        assert_eq!(sync_sample(&sync, 440, None), Some(100));
    }

    #[test]
    fn front_index_hints_only_use_bounded_top_level_box_sizes() {
        let first = atom(b"ftyp", b"01234567");
        let make = |kind: &[u8], n: u64| {
            [
                first.as_slice(),
                &1_u32.to_be_bytes(),
                kind,
                &n.to_be_bytes(),
            ]
            .concat()
        };
        assert_eq!(front_index_size(&make(b"moov", 1_500_000)), Some(1_500_048));
        for bytes in [
            make(b"mdat", 1024),
            make(b"moov", 15),
            make(b"moov", u64::MAX),
            make(b"moov", MAX_INDEX as u64),
            atom(b"mdat", &make(b"moov", 1024)),
        ] {
            assert_eq!(front_index_size(&bytes), None);
        }
    }

    #[test]
    fn maps_variable_chunks_across_64_bit_offsets_and_rejects_bad_extents() {
        let base = 1_u64 << 33;
        let full_box = |kind: &[u8; 4], words: &[u32]| {
            atom(
                kind,
                &words
                    .iter()
                    .flat_map(|word| word.to_be_bytes())
                    .collect::<Vec<_>>(),
            )
        };
        let tables = [
            full_box(b"stss", &[0, 2, 1, 3]),
            full_box(b"stsz", &[0, 0, 5, 11, 12, 13, 14, 15]),
            full_box(b"stsc", &[0, 2, 1, 2, 1, 3, 1, 1]),
            full_box(b"co64", &[0, 3, 2, 0, 2, 100, 2, 200]),
        ]
        .concat();
        assert_eq!(
            sample_extent(&tables, &(base..base + 215)),
            Some((base + 100, base + 112))
        );
        assert_eq!(sample_extent(&tables, &(base..base + 214)), None);
        assert_eq!(sample_extent(&tables, &(base + 1..base + 215)), None);
        for len in 0..tables.len() {
            assert!(sample_extent(&tables[..len], &(base..base + 215)).is_none());
        }
        let mut corrupt = tables.clone();
        corrupt[12..16].copy_from_slice(&u32::MAX.to_be_bytes());
        assert!(sample_extent(&corrupt, &(0..u64::MAX)).is_none());
        let oversized = [
            full_box(b"stss", &[0, 1, 1]),
            full_box(b"stsz", &[0, 2_097_153, 1]),
            full_box(b"stsc", &[0, 1, 1, 1, 1]),
            full_box(b"stco", &[0, 1, 256]),
        ]
        .concat();
        assert!(sample_extent(&oversized, &(0..u64::MAX)).is_none());
    }

    #[test]
    fn rejects_truncated_headers_invalid_nals_and_missing_idr() {
        let mut huge = atom(b"ftyp", b"isom....");
        huge.extend_from_slice(b"\0\0\0\x01mdat");
        huge.extend_from_slice(&u64::MAX.to_be_bytes());
        for len in 0..=huge.len() {
            assert!(locate(&huge[..len], None, u64::MAX).is_none());
        }
        let frame = Keyframe {
            start: 100,
            end: 105,
            demuxer: "h264",
            width: 4,
            parameters: vec![],
        };
        assert!(frame.annex_b(b"\0\0\0\x02\x65\xff").is_some());
        for invalid in [
            b"\0\0\0\x03\x65\xff",
            b"\0\0\0\x02\x41\xff",
            b"\0\0\0\0\0\0",
        ] {
            assert!(frame.annex_b(invalid).is_none());
        }
    }

    fn fixture(encoder: &str, size: &str, front: bool) -> Vec<u8> {
        let path = std::env::temp_dir().join(format!(
            "violet-keyframe-{}-{encoder}.mp4",
            std::process::id()
        ));
        let source = format!(
            "testsrc2=size={size}:rate=8:duration=4,drawbox=color=black:t=fill:enable=lt(t\\,0.8)"
        );
        let mut fixture = Command::new("ffmpeg");
        fixture
            .args([
                "-n",
                "-nostdin",
                "-loglevel",
                "error",
                "-f",
                "lavfi",
                "-i",
                &source,
            ])
            .args(["-f", "lavfi", "-i", "sine=duration=4", "-c:a", "aac"])
            .args([
                "-c:v",
                encoder,
                "-preset",
                "ultrafast",
                "-g",
                "8",
                "-bf",
                "0",
                "-threads",
                "1",
            ]);
        if front {
            fixture.args(["-movflags", "+faststart"]);
        } else {
            fixture.args([
                "-x265-params",
                "pools=none:frame-threads=1:open-gop=0:scenecut=0:log-level=error",
            ]);
        }
        let status = fixture.arg(&path).status().expect("create local movie");
        assert!(status.success());
        let file = std::fs::read(&path).expect("read local movie");
        std::fs::remove_file(path).expect("delete fixture");
        file
    }

    #[test]
    fn decodes_non_black_quarter_frame_for_front_and_tail_indexes() {
        let Ok(encoders) = Command::new("ffmpeg")
            .args(["-hide_banner", "-encoders"])
            .output()
        else {
            eprintln!("skipping MP4 fixture test without FFmpeg");
            return;
        };
        for (encoder, format, size, front) in [
            ("libx264", "h264", "1920x1080", true),
            ("libx265", "hevc", "320x180", false),
        ] {
            if !String::from_utf8_lossy(&encoders.stdout)
                .split_whitespace()
                .any(|s| s == encoder)
            {
                eprintln!("skipping missing encoder {encoder}");
                continue;
            }
            let file = fixture(encoder, size, front);
            let total = file.len() as u64;
            let (_, media) = layout(&file, None, total).expect("single mdat");
            let cut = usize::try_from(media.start).expect("prefix") + 2;
            let tail = (!front).then(|| &file[usize::try_from(media.end).expect("end")..]);
            let frame = locate(&file[..cut], tail, total).expect("locate sync sample");
            assert_eq!(frame.demuxer, format);
            if let Some(index) = tail {
                // Chapter tracks may precede the main video. They do not
                // change absolute video offsets when the index is last.
                let handler = atom(b"hdlr", b"\0\0\0\0\0\0\0\0text");
                let chapter = atom(b"trak", &atom(b"mdia", &handler));
                let extra = atom(b"moov", &[chapter.as_slice(), &index[8..]].concat());
                let with_chapters =
                    locate(&file[..cut], Some(&extra), media.end + extra.len() as u64)
                        .expect("chapter before video");
                assert_eq!(with_chapters.start, frame.start);
                let unavailable = atom(b"hdlr", b"\0\0\0\0\0\0\0\0vide");
                let primary = atom(b"trak", &atom(b"mdia", &unavailable));
                let extra = atom(b"moov", &[primary.as_slice(), &index[8..]].concat());
                assert!(
                    locate(&file[..cut], Some(&extra), media.end + extra.len() as u64).is_none()
                );
            }
            let start = usize::try_from(frame.start).expect("start");
            let end = usize::try_from(frame.end).expect("end");
            let sample = &file[start..=end];
            assert!(frame.annex_b(&sample[1..]).is_none());
            let bytes = frame.annex_b(sample).expect("convert NAL units");
            let mut decoder = Command::new("ffmpeg")
                .args([
                    "-nostdin",
                    "-loglevel",
                    "error",
                    "-threads",
                    "1",
                    "-f",
                    format,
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
                .expect("start decoder");
            decoder
                .stdin
                .take()
                .expect("pipe")
                .write_all(&bytes)
                .expect("send sample");
            let out = decoder.wait_with_output().expect("read image");
            assert!(out.status.success());
            assert_eq!(out.stdout.len(), 64 * 36);
            assert!(out.stdout.iter().any(|value| *value > 128));
            eprintln!(
                "{size} {format} front={front} file={} sample={} non-black",
                file.len(),
                sample.len()
            );
        }
    }
}
