//! Read timing from a bounded Matroska or WebM prefix. No codec, cues or
//! complete cluster is needed to decide when a room should advance.

pub(super) const EBML: [u8; 4] = [0x1a, 0x45, 0xdf, 0xa3];
const SEGMENT: u64 = 0x1853_8067;
const INFO: u64 = 0x1549_a966;

fn unsigned(bytes: &[u8]) -> Option<u64> {
    (1..=8)
        .contains(&bytes.len())
        .then(|| bytes.iter().fold(0_u64, |a, &b| (a << 8) | u64::from(b)))
}

// Element IDs retain the length marker, sizes do not. Only the enclosing
// Segment may have an unknown size or extend past our downloaded prefix.
fn header(input: &mut &[u8]) -> Option<(u64, Option<u64>)> {
    let id_len = input.first()?.leading_zeros() as usize + 1;
    if id_len > 4 {
        return None;
    }
    let (id, rest) = input.split_at_checked(id_len)?;
    let size_len = rest.first()?.leading_zeros() as usize + 1;
    if size_len > 8 {
        return None;
    }
    let (size, rest) = rest.split_at_checked(size_len)?;
    let mask = (1_u64 << (7 * size_len)) - 1;
    let size = unsigned(size)? & mask;
    *input = rest;
    Some((unsigned(id)?, (size != mask).then_some(size)))
}

fn element<'a>(input: &mut &'a [u8]) -> Option<(u64, &'a [u8])> {
    let (id, size) = header(input)?;
    let (body, rest) = input.split_at_checked(usize::try_from(size?).ok()?)?;
    *input = rest;
    Some((id, body))
}

fn seconds(mut info: &[u8]) -> Option<f64> {
    let mut ticks = None;
    let mut scale = None;
    while !info.is_empty() {
        let (id, data) = element(&mut info)?;
        match id {
            0x4489 if ticks.is_none() => {
                ticks = Some(match data.len() {
                    4 => f64::from(f32::from_be_bytes(data.try_into().ok()?)),
                    8 => f64::from_be_bytes(data.try_into().ok()?),
                    _ => return None,
                });
            }
            0x002a_d7b1 if scale.is_none() => {
                scale = Some(u32::try_from(unsigned(data)?).ok()?);
            }
            0x4489 | 0x002a_d7b1 => return None,
            _ => {}
        }
    }
    let duration = ticks? * f64::from(scale.unwrap_or(1_000_000)) / 1_000_000_000.0;
    (duration.is_finite() && duration > 0.0).then_some(duration)
}

pub(super) fn duration(mut prefix: &[u8]) -> Option<f64> {
    let (id, mut ebml) = element(&mut prefix)?;
    if id != u64::from(u32::from_be_bytes(EBML)) || ebml.len() > 4096 {
        return None;
    }
    let mut doc_type = None;
    while !ebml.is_empty() {
        let (id, value) = element(&mut ebml)?;
        if id == 0x4282 && doc_type.replace(value).is_some() {
            return None;
        }
    }
    if !matches!(doc_type?, b"matroska" | b"webm") {
        return None;
    }
    let (id, size) = header(&mut prefix)?;
    if id != SEGMENT {
        return None;
    }
    if let Some(size) = size.and_then(|n| usize::try_from(n).ok()) {
        prefix = &prefix[..prefix.len().min(size)];
    }
    for _ in 0..128 {
        let (id, data) = element(&mut prefix)?;
        match id {
            INFO if data.len() <= 65_536 => return seconds(data),
            // SeekHead, Void, CRC, Tracks, Cues, Attachments, Chapters, Tags.
            0x114d_9b74 | 0xec | 0xbf | 0x1654_ae6b | 0x1c53_bb6b | 0x1941_a469 | 0x1043_a770
            | 0x1254_c367 => {}
            _ => return None,
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn element(id: &[u8], data: &[u8]) -> Vec<u8> {
        assert!(data.len() < 127);
        [id, &[0x80 | u8::try_from(data.len()).unwrap()], data].concat()
    }

    fn movie(kind: &[u8], body: &[u8]) -> Vec<u8> {
        let mut data = element(&EBML, &element(&[0x42, 0x82], kind));
        // Segment length exceeds the prefix. Skip both a SeekHead and Void.
        data.extend_from_slice(&[0x18, 0x53, 0x80, 0x67, 0x40, 0xfe]);
        data.extend_from_slice(&[0x11, 0x4d, 0x9b, 0x74, 0x80, 0xec, 0x80]);
        data.extend_from_slice(body);
        data
    }

    fn info(fields: &[u8]) -> Vec<u8> {
        element(&[0x15, 0x49, 0xa9, 0x66], fields)
    }

    #[test]
    fn matroska_reads_millisecond_float_after_seek_head() {
        let mut fields = element(&[0x44, 0x89], &1_420_062_f32.to_be_bytes());
        fields.extend(element(&[0x2a, 0xd7, 0xb1], &[0x0f, 0x42, 0x40]));
        let bytes = movie(b"matroska", &info(&fields));
        assert_eq!(duration(&bytes), Some(1420.062));
        for end in 0..bytes.len() {
            assert_eq!(duration(&bytes[..end]), None);
        }
    }

    #[test]
    fn webm_reads_double_with_default_and_custom_scale() {
        let mut fields = element(&[0x44, 0x89], &42_125.5_f64.to_be_bytes());
        assert_eq!(duration(&movie(b"webm", &info(&fields))), Some(42.1255));
        fields.extend(element(&[0x2a, 0xd7, 0xb1], &[0x1e, 0x84, 0x80]));
        let mut bytes = movie(b"webm", &info(&fields));
        let start = bytes
            .windows(4)
            .position(|v| v == &SEGMENT.to_be_bytes()[4..])
            .unwrap();
        bytes[start + 4..start + 6].copy_from_slice(&[0x7f, 0xff]);
        assert_eq!(duration(&bytes), Some(84.251));
        bytes[start + 4..start + 6].copy_from_slice(&[0x40, 0x08]);
        assert_eq!(duration(&bytes), None);
    }

    #[test]
    fn invalid_or_ambiguous_metadata_cannot_advance_the_room() {
        for ticks in [0.0_f64, -1.0, f64::NAN, f64::INFINITY] {
            let field = element(&[0x44, 0x89], &ticks.to_be_bytes());
            assert_eq!(duration(&movie(b"matroska", &info(&field))), None);
        }
        let ticks = element(&[0x44, 0x89], &2500_f32.to_be_bytes());
        let scale = element(&[0x2a, 0xd7, 0xb1], &[1]);
        for invalid in [
            ticks.clone(),
            element(&[0x2a, 0xd7, 0xb1], &[0]),
            scale.repeat(2),
        ] {
            let fields = [ticks.as_slice(), &invalid].concat();
            assert_eq!(duration(&movie(b"matroska", &info(&fields))), None);
        }
        assert_eq!(duration(&movie(b"other", &info(&ticks))), None);
        let cluster = element(&[0x1f, 0x43, 0xb6, 0x75], &info(&ticks));
        assert_eq!(duration(&movie(b"matroska", &cluster)), None);
    }
}
