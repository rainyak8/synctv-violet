//! Optional prefilter for large, interleaved MP4 sample tables.
//!
//! A video chunk often starts one video sample and a few audio packets
//! after the last chunk. The adjacent audio chunk often starts exactly
//! one sample after the video chunk. Both distances repeat information
//! already present in the sample sizes. Predict them from earlier bytes
//! of this response before applying the usual per-block delta4 filter.
//!
//! Box detection is only a compression hint. The wire description and
//! wrapping arithmetic reverse even a false match without parsing MP4 on
//! the client. Neither offsets nor sizes ever initiate additional reads.

use super::{BLOCK_BYTES, MAX_INDEX_BYTES, delta4};

const HEADER: usize = 12;
const MAX_ENTRIES: usize = 131_072;

fn word(bytes: &[u8], at: usize) -> u32 {
    u32::from_be_bytes(bytes[at..at + 4].try_into().expect("complete table word"))
}

#[derive(Clone, Copy)]
struct Span {
    start: usize,
    entries: usize,
}

impl Span {
    fn end(self) -> usize {
        self.start + 4 * self.entries
    }

    // Skip unusual layouts, split box headers and small tables. A header
    // is considered only if its entire declared table fits in the index.
    fn find(block: &[u8], base: usize, limit: usize, name: &[u8; 4]) -> Option<Self> {
        let at = block.windows(4).position(|s| s == name)?.checked_sub(4)?;
        let len = if name == b"stsz" { 20 } else { 16 };
        let header = block.get(at..at + len)?;
        let entries = word(header, len - 4) as usize;
        if !(8192..=MAX_ENTRIES).contains(&entries)
            || word(header, 0) as usize != len + 4 * entries
            || header[8..len - 4].iter().any(|&b| b != 0)
        {
            return None;
        }
        let span = Self {
            start: base + at + len,
            entries,
        };
        (span.end() <= limit).then_some(span)
    }
}

// Hold at most one size table and one offset table (1 MiB combined).
// A table becomes a possible reference only at the next block boundary.
struct History {
    span: Span,
    bytes: Vec<u8>,
}

impl History {
    fn new(span: Span) -> Self {
        Self {
            span,
            bytes: Vec::with_capacity(4 * span.entries),
        }
    }

    fn collect(&mut self, block: &[u8], base: usize) {
        if base < self.span.end() {
            let lo = self.span.start.saturating_sub(base);
            let hi = (self.span.end() - base).min(BLOCK_BYTES);
            self.bytes.extend_from_slice(&block[lo..hi]);
        }
    }
}

pub(super) struct Tables {
    base: usize,
    limit: usize,
    sizes: Option<History>,
    offsets: Option<History>,
    current: Option<Span>,
}

impl Tables {
    pub(super) fn new(limit: u64) -> Self {
        Self {
            base: 0,
            limit: usize::try_from(limit).unwrap_or(0).min(MAX_INDEX_BYTES),
            sizes: None,
            offsets: None,
            current: None,
        }
    }

    fn observe(&mut self, block: &[u8]) {
        if self.sizes.is_none() {
            self.sizes = Span::find(block, self.base, self.limit, b"stsz").map(History::new);
        }
        let Some(sizes) = &mut self.sizes else { return };
        sizes.collect(block, self.base);
        // A second track's table may begin in the block where the first
        // ends. Prefer the new table in that block so we can follow it.
        let start = self
            .current
            .map_or(sizes.span.end(), Span::end)
            .max(self.base);
        if start < self.base + BLOCK_BYTES {
            let next = Span::find(&block[start - self.base..], start, self.limit, b"stco")
                .filter(|s| s.entries.abs_diff(sizes.span.entries) <= 4);
            self.current = next.or_else(|| self.current.filter(|s| s.end() > self.base));
            if self.offsets.is_none() {
                self.offsets = self.current.map(History::new);
            }
        }
        if let Some(previous) = &mut self.offsets {
            previous.collect(block, self.base);
        }
    }

    pub(super) fn encode(&mut self, mut block: Vec<u8>) -> Vec<u8> {
        let mut out = vec![0; HEADER + BLOCK_BYTES];
        if self.base < self.limit {
            self.observe(&block);
            if let (Some(table), Some(sizes)) = (self.current, &self.sizes)
                && sizes.span.end() <= self.base
            {
                let other = self.offsets.as_ref().filter(|s| s.span.end() <= self.base);
                filter(
                    &mut block,
                    &mut out[..HEADER],
                    self.base,
                    table,
                    sizes,
                    other,
                );
            }
        }
        delta4(&block, &mut out[HEADER..]);
        self.base += BLOCK_BYTES;
        out
    }
}

// Keep the preceding word inside this block and use only complete words.
// Descriptions use big-endian byte offsets. An all-zero header means plain
// delta4. Otherwise it specifies a run (start, count) and two references.
// A zero second reference selects the preceding restored word instead.
fn filter(
    block: &mut [u8],
    header: &mut [u8],
    base: usize,
    table: Span,
    sizes: &History,
    other: Option<&History>,
) {
    let first = (base + 4).saturating_sub(table.start).div_ceil(4).max(2);
    let stop = ((base + BLOCK_BYTES - table.start) / 4)
        .min(table.entries)
        .min(sizes.span.entries - 2);
    if stop < first + 384 {
        return;
    }
    let from = table.start + first * 4 - base;
    let count = stop - first;
    // Sample uniformly. Only use a size table that explains most of the
    // observed strides, allowing for an initial multi-sample chunk.
    let other = other.filter(|s| stop <= s.span.entries);
    let Some((use_previous_word, _, index)) = (first - 2..=first + 2)
        .filter_map(|index| {
            let mut exact = 0;
            let mut small = 0;
            let mut cost = 0_u64;
            for i in 0..128 {
                let step = i * count / 128;
                let pos = from + step * 4;
                let stride = word(block, pos).wrapping_sub(word(block, pos - 4));
                let size = word(&sizes.bytes, (index + step) * 4);
                if let Some(previous) = other {
                    let offset = word(&previous.bytes, (first + step) * 4);
                    exact += usize::from(word(block, pos) == offset.wrapping_add(size));
                }
                small += usize::from(stride.wrapping_sub(size) < 4096);
                cost += u64::from(stride.abs_diff(size));
            }
            // Prefer an exact relationship between tracks to a small
            // residual within one track, even for similar sample sizes.
            (exact >= 120 || small >= 116).then_some((exact < 120, cost, index))
        })
        .min()
    else {
        return;
    };

    let paired = other.filter(|_| !use_previous_word);
    let size_offset = sizes.span.start + index * 4;
    let paired_offset = paired.map_or(0, |s| s.span.start + first * 4);
    header[0..2].copy_from_slice(&u16::try_from(from).expect("within a block").to_be_bytes());
    header[2..4].copy_from_slice(&u16::try_from(count).expect("within a block").to_be_bytes());
    header[4..8].copy_from_slice(
        &u32::try_from(size_offset)
            .expect("within the prefix")
            .to_be_bytes(),
    );
    header[8..12].copy_from_slice(
        &u32::try_from(paired_offset)
            .expect("within the prefix")
            .to_be_bytes(),
    );
    // Walk backwards so the previous word is still in its original form.
    for step in (0..count).rev() {
        let pos = from + 4 * step;
        let prev = paired.map_or_else(
            || word(block, pos - 4),
            |s| word(&s.bytes, (first + step) * 4),
        );
        let residue = word(block, pos)
            .wrapping_sub(prev)
            .wrapping_sub(word(&sizes.bytes, (index + step) * 4));
        block[pos..pos + 4].copy_from_slice(&residue.to_be_bytes());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn put(data: &mut [u8], pos: usize, value: u32) {
        data[pos..pos + 4].copy_from_slice(&value.to_be_bytes());
    }

    fn fixture(start: usize) -> Vec<u8> {
        const N: u32 = 17_003;
        let mut data = vec![0; BLOCK_BYTES * 16];
        let size = start + 20;
        let offsets = size + 4 * N as usize + 16;
        let audio = offsets + 4 * N as usize + 16;
        put(&mut data, start, 20 + 4 * N);
        data[start + 4..start + 8].copy_from_slice(b"stsz");
        put(&mut data, size - 4, N);
        for table in [offsets, audio] {
            put(&mut data, table - 16, 16 + 4 * N);
            data[table - 12..table - 8].copy_from_slice(b"stco");
            put(&mut data, table - 4, N);
        }
        let mut pos = u32::MAX - 20000;
        for i in 0..N {
            let idx = i as usize * 4;
            let len = 50 + (i.wrapping_mul(1_664_525) >> 16);
            put(&mut data, size + idx, len);
            put(&mut data, offsets + idx, pos);
            pos = pos.wrapping_add(len);
            put(&mut data, audio + idx, pos);
            pos = pos.wrapping_add(i % 1200);
        }
        // The prediction need not be accurate for every entry.
        put(&mut data, audio + 4 * 11555, 1);
        data
    }

    #[test]
    fn unaligned_tables_and_wrapping_words_restore_exactly() {
        for shift in 0..4 {
            let raw = fixture(425 + shift);
            let mut tables =
                Tables::new(u64::try_from(raw.len() - 4 * BLOCK_BYTES).expect("fixture size"));
            let mut restored = Vec::new();
            let mut kinds = [0; 3];
            for block in raw.as_chunks::<BLOCK_BYTES>().0 {
                let packed = tables.encode(block.to_vec());
                let from = usize::from(u16::from_be_bytes([packed[0], packed[1]]));
                let count = usize::from(u16::from_be_bytes([packed[2], packed[3]]));
                let source = word(&packed, 4) as usize;
                let other = word(&packed, 8) as usize;
                let base = restored.len();
                for i in 0..BLOCK_BYTES {
                    let prev = if i < 4 { 0u8 } else { restored[base + i - 4] };
                    restored
                        .push(prev.wrapping_add(packed[12 + i % 4 * (BLOCK_BYTES / 4) + i / 4]));
                }
                if count == 0 {
                    assert_eq!(&packed[..12], &[0; 12]);
                    kinds[0] += 1;
                    continue;
                }
                assert!(from >= 4 && from + 4 * count <= BLOCK_BYTES);
                assert!(source > 0 && source + 4 * count <= base);
                assert!(other == 0 || other + 4 * count <= base);
                kinds[if other == 0 { 1 } else { 2 }] += 1;
                for i in 0..count {
                    let at = base + from + 4 * i;
                    let prev = if other == 0 { at - 4 } else { other + 4 * i };
                    let value = word(&restored, at)
                        .wrapping_add(word(&restored, prev))
                        .wrapping_add(word(&restored, source + 4 * i));
                    put(&mut restored, at, value);
                }
            }
            assert!(kinds.iter().all(|n| *n > 0), "{kinds:?}");
            assert_eq!(restored, raw);
        }
    }

    #[test]
    fn invalid_counts_constants_and_split_headers_do_not_create_references() {
        for start in [0, BLOCK_BYTES - 19, BLOCK_BYTES - 7, BLOCK_BYTES - 1] {
            for (offset, value) in [(0, 12), (8, 1), (12, 120), (16, u32::MAX)] {
                let mut raw = fixture(start);
                put(&mut raw, start + offset, value);
                let mut tables = Tables::new(12 * 32768);
                for block in raw.as_chunks::<BLOCK_BYTES>().0 {
                    assert_eq!(&tables.encode(block.to_vec())[..12], &[0; 12]);
                }
                assert!(tables.sizes.is_none());
            }
        }
    }
}
