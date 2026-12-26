//! A pipe cannot seek back to the video after reading a trailing MP4 index.
//! Handle only the ordinary single-mdat layout with one final moov. Build a
//! bounded fast-start prefix in memory, never a sparse file or remote URL.

use std::ops::Range;

use super::still_decoder::MAX_PREFIX;

const MAX_TAIL: usize = 3 * 1024 * 1024;

// Return type, header length and declared size, including the header. Only
// the media payload may extend past the available bytes.
fn header(bytes: &[u8]) -> Option<([u8; 4], usize, u64)> {
    let kind = bytes.get(4..8)?.try_into().ok()?;
    match u32::from_be_bytes(bytes[..4].try_into().ok()?) {
        1 => {
            let size = u64::from_be_bytes(bytes.get(8..16)?.try_into().ok()?);
            (size >= 16).then_some((kind, 16, size))
        }
        size if size >= 8 => Some((kind, 8, size.into())),
        _ => None,
    }
}

fn media(prefix: &[u8]) -> Option<(usize, Range<u64>)> {
    if prefix.len() > MAX_PREFIX || prefix.get(4..8)? != b"ftyp" {
        return None;
    }
    let mut pos = 0;
    loop {
        let (kind, head, size) = header(prefix.get(pos..)?)?;
        match &kind {
            b"ftyp" if pos == 0 => {}
            b"free" | b"wide" | b"skip" => {}
            b"mdat" if pos + head < prefix.len() && size > head as u64 => {
                return Some((pos, (pos + head) as u64..(pos as u64).checked_add(size)?));
            }
            _ => return None,
        }
        pos = pos.checked_add(usize::try_from(size).ok()?)?;
    }
}

/// Inclusive range, also for a small file whose index is already in memory.
pub(super) fn tail_range(prefix: &[u8], total: u64) -> Option<(u64, u64)> {
    let (_, data) = media(prefix)?;
    if total < prefix.len() as u64 || !(8..=MAX_TAIL as u64).contains(&total.checked_sub(data.end)?)
    {
        return None;
    }
    Some((data.end, total - 1))
}

pub(super) fn fast_start(prefix: &[u8], tail: &[u8]) -> Option<Vec<u8>> {
    let (pos, data) = media(prefix)?;
    let (kind, head, size) = header(tail)?;
    if &kind != b"moov" || size != tail.len() as u64 || tail.len() > MAX_TAIL {
        return None;
    }
    let end = usize::try_from(data.end.min(prefix.len() as u64)).ok()?;
    if !tail.starts_with(&prefix[end..]) || data.start >= (MAX_PREFIX - tail.len()) as u64 {
        return None;
    }
    let limit = end.min(MAX_PREFIX - tail.len());
    let mut out = Vec::with_capacity(limit + tail.len());
    out.extend_from_slice(&prefix[..pos]);
    out.extend_from_slice(tail);
    shift_offsets(&mut out[pos + head..], 0, &data, size)?;
    out.extend_from_slice(&prefix[pos..limit]);
    Some(out)
}

// Traverse just the fixed path to chunk tables. No scanning for FourCCs in
// arbitrary payloads, no recursion controlled by the depth of an input tree.
fn shift_offsets(mut bytes: &mut [u8], level: usize, data: &Range<u64>, shift: u64) -> Option<()> {
    const PATH: [&[u8; 4]; 4] = [b"trak", b"mdia", b"minf", b"stbl"];
    // A single self-contained url entry in the track's dref table.
    const LOCAL_REF: &[u8] = b"\x00\x00\x00\x1cdref\0\0\0\0\0\0\0\x01\0\0\0\x0curl \0\0\0\x01";
    let mut found = false;
    while !bytes.is_empty() {
        let (kind, head, size) = header(bytes)?;
        let (atom, rest) = bytes.split_at_mut_checked(usize::try_from(size).ok()?)?;
        let payload = &mut atom[head..];
        match &kind {
            b"mvex" | b"moof" | b"cmov" | b"pssh" | b"saio" | b"rmra" => return None,
            b"dinf" if payload != LOCAL_REF => return None,
            b"stco" | b"co64" => {
                if level != PATH.len() || found {
                    return None;
                }
                patch_table(payload, &kind == b"co64", data, shift)?;
                found = true;
            }
            name if PATH.get(level) == Some(&name) => {
                if found && level != 0 {
                    return None;
                }
                shift_offsets(payload, level + 1, data, shift)?;
                found = true;
            }
            _ => {}
        }
        bytes = rest;
    }
    found.then_some(())
}

fn patch_table(payload: &mut [u8], wide: bool, data: &Range<u64>, shift: u64) -> Option<()> {
    let width = if wide { 8 } else { 4 };
    let (flags, entries) = payload.split_at_mut_checked(8)?;
    let count = u32::from_be_bytes(flags[4..].try_into().ok()?) as usize;
    if flags[..4] != [0; 4] || count == 0 || count.checked_mul(width)? != entries.len() {
        return None;
    }
    for entry in entries.chunks_exact_mut(width) {
        let mut raw = [0; 8];
        raw[8 - width..].copy_from_slice(entry);
        let offset = u64::from_be_bytes(raw);
        if !data.contains(&offset) {
            return None;
        }
        let moved = offset.checked_add(shift)?;
        if !wide && moved > u64::from(u32::MAX) {
            return None;
        }
        entry.copy_from_slice(&moved.to_be_bytes()[8 - width..]);
    }
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn atom(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let len = u32::try_from(payload.len() + 8).expect("test box length");
        [len.to_be_bytes().as_slice(), kind, payload].concat()
    }

    fn index(offset: u32) -> Vec<u8> {
        let track = |kind, value: &[u8]| {
            let table = [1_u64.to_be_bytes().as_slice(), value].concat();
            let mut nested = atom(kind, &table);
            for parent in [b"stbl", b"minf", b"mdia", b"trak"] {
                nested = atom(parent, &nested);
            }
            nested
        };
        let stco = track(b"stco", &offset.to_be_bytes());
        let co64 = track(b"co64", &(u64::from(offset) + 1).to_be_bytes());
        atom(b"moov", &[stco, co64].concat())
    }

    #[test]
    fn moves_one_final_index_and_adjusts_both_chunk_widths() {
        let ftyp = atom(b"ftyp", b"isom....");
        let mdat = atom(b"mdat", b"abcdef");
        let prefix = [ftyp.clone(), mdat.clone()].concat();
        let tail = index(24);
        let file = [prefix.clone(), tail.clone()].concat();
        let total = file.len() as u64;
        let moved = index(24 + u32::try_from(tail.len()).expect("index length"));
        let expected = [ftyp, moved, mdat].concat();
        for len in [26, 30, 37, file.len()] {
            let input = &file[..len];
            assert_eq!(tail_range(input, total), Some((30, total - 1)));
            let result = fast_start(input, &tail).expect("movable index");
            assert_eq!(result, expected[..len.min(30) + tail.len()]);
        }
        assert_eq!(tail_range(&expected, total), None);
        assert_eq!(tail_range(&prefix, MAX_TAIL as u64 + 31), None);
        assert!(fast_start(&file, &index(25)).is_none());
        assert!(fast_start(&prefix, &index(23)).is_none());
        assert!(fast_start(&prefix, &index(29)).is_none());
        for end in 0..tail.len() {
            assert!(fast_start(&prefix, &tail[..end]).is_none());
        }
    }

    #[test]
    fn accepts_extended_sizes_but_never_wraps_offsets() {
        let mut prefix = atom(b"ftyp", b"isom....");
        prefix.extend_from_slice(b"\0\0\0\x01mdat");
        prefix.extend_from_slice(&(1_u64 << 33).to_be_bytes());
        prefix.push(1);
        let start = (1_u64 << 33) + 16;
        assert_eq!(tail_range(&prefix, start + 80), Some((start, start + 79)));
        assert!(fast_start(&prefix, &index(32)).is_some());
        assert!(fast_start(&prefix, &index(u32::MAX)).is_none());
        prefix[24..32].copy_from_slice(&u64::MAX.to_be_bytes());
        assert_eq!(tail_range(&prefix, u64::MAX), None);
    }
}
