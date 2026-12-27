//! Negotiate a small initialization segment only after the ordinary signed
//! media stream has been authorized. Range offsets always refer to the original
//! file. A compressed prefix is a distinct representation, never a coded 206.
use async_compression::{Level, tokio::bufread::GzipEncoder};
use axum::{
    body::Body,
    http::{HeaderMap, HeaderValue, StatusCode, header},
    response::Response,
};
use futures::{StreamExt, stream};
use synctv_proto::playback_provider::alist::GetAlistFileStreamRequest;
use tokio::io::AsyncReadExt;
use tokio_util::io::{ReaderStream, StreamReader};

mod refs;

const BLOCK_BYTES: usize = 32 * 1024;
const BLOCK: u64 = BLOCK_BYTES as u64;
const MAX_INDEX_BYTES: usize = 4 * 1024 * 1024;
const LOOKAHEAD: u64 = 4 * BLOCK;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Encoding {
    Gzip,
    GzipDelta4,
    GzipRefs,
}

pub(super) fn requested(headers: &HeaderMap, req: &GetAlistFileStreamRequest) -> Option<Encoding> {
    if req.head
        || req.mode_name != "direct"
        || req.url_index != 0
        || headers.contains_key("x-violet-direct")
        || headers.contains_key("x-violet-still")
        || headers.contains_key("x-violet-window")
        || !headers.get_all(header::RANGE).iter().eq(["bytes=0-"])
    {
        return None;
    }
    let mut values = headers.get_all("x-violet-index").iter();
    match (values.next()?.to_str().ok()?, values.next()) {
        ("gzip", None) => Some(Encoding::Gzip),
        ("gzip-delta4", None)
            if headers
                .get_all("x-violet-index-blocks")
                .iter()
                .eq(["refs-v1"]) =>
        {
            Some(Encoding::GzipRefs)
        }
        ("gzip-delta4", None) => Some(Encoding::GzipDelta4),
        _ => None,
    }
}

fn full_range(response: &Response) -> Option<(u64, HeaderValue)> {
    let h = response.headers();
    if response.status() != StatusCode::PARTIAL_CONTENT
        || h.get_all(header::ETAG).iter().count() > 1
        || h.get_all(header::LAST_MODIFIED).iter().count() > 1
        || h.get(header::LAST_MODIFIED)
            .is_some_and(HeaderValue::is_empty)
        || h.get(header::CONTENT_ENCODING)
            .is_some_and(|v| v != "identity")
    {
        return None;
    }
    let size: u64 = h.get(header::CONTENT_LENGTH)?.to_str().ok()?.parse().ok()?;
    if size <= 8 * BLOCK + LOOKAHEAD
        || h.get(header::CONTENT_RANGE)? != &format!("bytes 0-{}/{size}", size - 1)
    {
        return None;
    }
    let validator = h
        .get(header::ETAG)
        .or_else(|| h.get(header::LAST_MODIFIED))?;
    (!validator.is_empty()).then(|| (size, validator.clone()))
}

// Keep enough adjacent media for the native demuxer's first sample request.
// A nonstandard box layout or a split header stays on the normal byte stream.
fn prefix_length(first: &[u8], size: u64) -> Option<u64> {
    let field = |offset: usize| {
        Some(u32::from_be_bytes(
            first.get(offset..offset + 4)?.try_into().ok()?,
        ))
    };
    let offset = field(0)? as usize;
    if !(16..=4096).contains(&offset)
        || first.get(4..8)? != b"ftyp"
        || first.get(offset + 4..offset + 8)? != b"moov"
    {
        return None;
    }
    let end = offset as u64 + u64::from(field(offset)?);
    let count = end.div_ceil(BLOCK) * BLOCK + LOOKAHEAD;
    (end >= 8 * BLOCK && count <= MAX_INDEX_BYTES as u64 && count < size).then_some(count)
}

// MP4 sample tables contain many consecutive four-byte entries. Group each
// byte position separately and store the difference modulo 256. Reset at each
// reader block, so no state is needed across blocks or across requests.
fn delta4(input: &[u8], output: &mut [u8]) {
    for (lane, column) in output.chunks_exact_mut(input.len() / 4).enumerate() {
        let mut last = 0;
        for (dest, &value) in column.iter_mut().zip(input[lane..].iter().step_by(4)) {
            *dest = value.wrapping_sub(last);
            last = value;
        }
    }
}

pub(super) async fn negotiate(response: Response, encoding: Encoding) -> Response {
    let Some((size, validator)) = full_range(&response) else {
        return response;
    };
    let (mut parts, body) = response.into_parts();
    let mut source = body.into_data_stream();
    // A metadata-only first message from the provider can have an empty body.
    let first = loop {
        match source.next().await {
            Some(Ok(chunk)) if chunk.is_empty() => {}
            item => break item,
        }
    };
    let count = first
        .as_ref()
        .and_then(|r| r.as_ref().ok())
        .and_then(|head| prefix_length(head, size));
    let input = stream::iter(first).chain(source);
    let Some(count) = count else {
        return Response::from_parts(parts, Body::from_stream(input));
    };
    // Small indexes gain little from cross-table compression. Returning
    // delta4 is valid for both generations of the reader.
    let encoding = match encoding {
        Encoding::GzipRefs if count < 1024 * 1024 => Encoding::GzipDelta4,
        other => other,
    };
    let tables = (encoding == Encoding::GzipRefs).then(|| refs::Tables::new(count - LOOKAHEAD));

    // End the upstream reader at the exact block boundary. Do not buffer the
    // whole index or fetch one more chunk after the last byte.
    let input = StreamReader::new(input.map(|chunk| chunk.map_err(std::io::Error::other)));
    let prefix = stream::try_unfold(
        (count, input, tables),
        move |(left, mut input, mut tables)| async move {
            if left == 0 {
                return Ok(None);
            }
            let mut block = vec![0; BLOCK_BYTES];
            input.read_exact(&mut block).await?;
            if let Some(tables) = &mut tables {
                block = tables.encode(block);
            } else if encoding == Encoding::GzipDelta4 {
                let mut filtered = vec![0; BLOCK_BYTES];
                delta4(&block, &mut filtered);
                block = filtered;
            }
            Ok::<_, std::io::Error>(Some((
                axum::body::Bytes::from(block),
                (left - BLOCK, input, tables),
            )))
        },
    );
    // Browsers force Accept-Encoding: identity on byte ranges. Negotiate an
    // explicit gzip payload, leaving HTTP content coding and Range untouched.
    let quality = match encoding {
        Encoding::Gzip => Level::Fastest,
        // Longer sample tables benefit from a deeper match search. Keep
        // small openings cheap and retain the same 32 KiB streaming units.
        Encoding::GzipDelta4 if count < 1024 * 1024 => Level::Precise(2),
        Encoding::GzipDelta4 | Encoding::GzipRefs => Level::Precise(3),
    };
    let gzip = GzipEncoder::with_quality(StreamReader::new(prefix), quality);
    parts.status = StatusCode::OK;
    let h = &mut parts.headers;
    // Preserve the legacy validator for existing readers. The compressed
    // prefix has no HTTP validator of its own. New readers compare both
    // source fields, including whether either was absent, with later ranges.
    let stamp = if h.contains_key(header::ETAG) {
        "etag-v1"
    } else {
        "last-modified-v1"
    };
    let modified = h.get(header::LAST_MODIFIED).cloned();
    h.clear();
    h.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    h.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/gzip"),
    );
    h.insert("x-violet-index-validator", validator);
    h.insert("x-violet-index-stamp", HeaderValue::from_static(stamp));
    if let Some(modified) = modified {
        h.insert("x-violet-index-last-modified", modified);
    }
    if encoding == Encoding::GzipDelta4 {
        h.insert("x-violet-index-filter", HeaderValue::from_static("delta4"));
    } else if encoding == Encoding::GzipRefs {
        h.insert(
            "x-violet-index-filter",
            HeaderValue::from_static("delta4-refs-v1"),
        );
    }
    let range = format!("bytes 0-{}/{size}", count - 1);
    h.insert(
        "x-violet-index-range",
        HeaderValue::from_str(&range).expect("decimal byte range"),
    );
    Response::from_parts(
        parts,
        Body::from_stream(ReaderStream::with_capacity(gzip, BLOCK_BYTES)),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{Bytes, to_bytes};

    fn movie() -> Vec<u8> {
        let mut bytes: Vec<u8> = (0..32 * BLOCK).map(|i| (i % 239) as u8).collect();
        bytes[..4].copy_from_slice(&24_u32.to_be_bytes());
        bytes[4..8].copy_from_slice(b"ftyp");
        let moov = u32::try_from(9 * BLOCK).expect("sample moov fits a 32-bit box");
        bytes[24..28].copy_from_slice(&moov.to_be_bytes());
        bytes[28..32].copy_from_slice(b"moov");
        bytes
    }

    fn response(body: Body) -> Response {
        let mut result = Response::new(body);
        *result.status_mut() = StatusCode::PARTIAL_CONTENT;
        let h = result.headers_mut();
        h.insert(
            header::CONTENT_RANGE,
            HeaderValue::from_static("bytes 0-1048575/1048576"),
        );
        h.insert(header::CONTENT_LENGTH, HeaderValue::from_static("1048576"));
        h.insert(header::CONTENT_TYPE, HeaderValue::from_static("video/mp4"));
        h.insert(header::ETAG, HeaderValue::from_static("\"v1\""));
        result
    }

    #[test]
    fn only_an_opted_in_original_get_can_negotiate_the_index() {
        let mut h = HeaderMap::new();
        let mut req = GetAlistFileStreamRequest {
            mode_name: "direct".into(),
            ..Default::default()
        };
        h.insert(header::RANGE, HeaderValue::from_static("bytes=0-"));
        assert!(requested(&h, &req).is_none());
        h.insert("x-violet-index", HeaderValue::from_static("gzip"));
        assert_eq!(requested(&h, &req), Some(Encoding::Gzip));
        h.insert("x-violet-index", HeaderValue::from_static("unknown"));
        assert!(requested(&h, &req).is_none());
        h.insert("x-violet-index", HeaderValue::from_static("gzip-delta4"));
        assert_eq!(requested(&h, &req), Some(Encoding::GzipDelta4));
        req.head = true;
        assert!(requested(&h, &req).is_none());
        req.head = false;
        for value in ["bytes=0-0", "bytes=1-", "bytes=0-5,9-"] {
            h.insert(header::RANGE, HeaderValue::from_static(value));
            assert!(requested(&h, &req).is_none());
        }
        h.insert(header::RANGE, HeaderValue::from_static("bytes=0-"));
        for name in [
            "x-violet-direct",
            "x-violet-still",
            "x-violet-index",
            "x-violet-window",
        ] {
            let mut invalid = h.clone();
            invalid.append(name, HeaderValue::from_static("1"));
            assert!(requested(&invalid, &req).is_none());
        }
        req.mode_name = "violet_mkv".into();
        assert!(requested(&h, &req).is_none());
    }

    #[tokio::test]
    async fn preserve_both_source_validators_for_compressed_index() {
        let date = "Sun, 06 Nov 1994 08:49:37 GMT";
        let bare = "0123456789abcdef0123456789abcdef";
        for (tag, modified, kind) in [
            (Some(bare), Some(date), "etag-v1"),
            (Some("W/\"opaque\""), Some(date), "etag-v1"),
            (Some("\"strong\""), None, "etag-v1"),
            (None, Some(date), "last-modified-v1"),
        ] {
            let mut input = response(Body::from(movie()));
            let h = input.headers_mut();
            h.remove(header::ETAG);
            if let Some(value) = tag {
                h.insert(header::ETAG, HeaderValue::from_static(value));
            }
            if let Some(value) = modified {
                h.insert(header::LAST_MODIFIED, HeaderValue::from_static(value));
            }
            let output = negotiate(input, Encoding::GzipDelta4).await;
            let h = output.headers();
            assert_eq!(output.status(), StatusCode::OK);
            assert_eq!(h["x-violet-index-validator"], tag.unwrap_or(date));
            assert_eq!(h["x-violet-index-stamp"], kind);
            assert_eq!(
                h.get("x-violet-index-last-modified"),
                modified.map(HeaderValue::from_static).as_ref()
            );
            assert!(!h.contains_key(header::LAST_MODIFIED));
            assert!(!h.contains_key(header::ETAG));
        }
    }

    #[tokio::test]
    async fn ambiguous_source_stamps_do_not_negotiate_compression() {
        for name in [header::ETAG, header::LAST_MODIFIED] {
            let mut input = response(Body::from(movie()));
            let h = input.headers_mut();
            h.insert(
                header::LAST_MODIFIED,
                HeaderValue::from_static("Sun, 06 Nov 1994 08:49:37 GMT"),
            );
            h.append(name, HeaderValue::from_static("other"));
            let output = negotiate(input, Encoding::GzipDelta4).await;
            assert_eq!(output.status(), StatusCode::PARTIAL_CONTENT);
            assert!(!output.headers().contains_key("x-violet-index-validator"));
        }
    }

    #[tokio::test]
    async fn returns_original_prefix_as_distinct_private_representation() -> anyhow::Result<()> {
        let raw = movie();
        let split = 14 * BLOCK_BYTES;
        let chunks = vec![
            Bytes::new(),
            Bytes::copy_from_slice(&raw[..4096]),
            Bytes::copy_from_slice(&raw[4096..split]),
        ];
        let source = stream::iter(chunks.into_iter().map(Ok::<_, std::io::Error>)).chain(
            stream::once(async { panic!("read beyond requested prefix") }),
        );
        let result = negotiate(response(Body::from_stream(source)), Encoding::Gzip).await;
        let h = result.headers();
        assert_eq!(result.status(), StatusCode::OK);
        assert_eq!(h["x-violet-index-validator"], "\"v1\"");
        assert_eq!(h["x-violet-index-range"], "bytes 0-458751/1048576");
        assert_eq!(h[header::CACHE_CONTROL], "private, no-store");
        assert!(!h.contains_key(header::ETAG));
        assert!(!h.contains_key(header::CONTENT_RANGE));
        assert!(!h.contains_key(header::CONTENT_ENCODING));
        assert!(!h.contains_key(header::CONTENT_LENGTH));
        assert_eq!(h[header::CONTENT_TYPE], "application/gzip");
        assert!(!h.contains_key("x-violet-index-filter"));
        let compressed = to_bytes(result.into_body(), split).await?;
        assert!(compressed.len() < split / 2);
        let mut decoder = async_compression::tokio::bufread::GzipDecoder::new(&compressed[..]);
        let mut decoded = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut decoder, &mut decoded).await?;
        assert_eq!(decoded, &raw[..split]);
        Ok(())
    }

    #[tokio::test]
    async fn old_or_unsupported_responses_preserve_all_bytes_and_status() -> anyhow::Result<()> {
        for case in 0..8 {
            let mut raw = movie();
            match case {
                0 => raw[28..32].copy_from_slice(b"mdat"),
                1 => raw[24..28].copy_from_slice(&u32::MAX.to_be_bytes()),
                2 => raw[24..28].copy_from_slice(&1_u32.to_be_bytes()),
                _ => {}
            }
            let mut r = response(Body::from(raw.clone()));
            match case {
                3 => {
                    r.headers_mut().remove(header::ETAG);
                }
                4 => {
                    r.headers_mut().remove(header::CONTENT_LENGTH);
                }
                5 => {
                    r.headers_mut()
                        .insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));
                }
                6 => {
                    r.headers_mut().insert(
                        header::CONTENT_RANGE,
                        HeaderValue::from_static("bytes 1-1048575/1048576"),
                    );
                }
                7 => *r.status_mut() = StatusCode::FORBIDDEN,
                _ => {}
            }
            let old = (r.status(), r.headers().clone());
            let r = negotiate(r, Encoding::GzipDelta4).await;
            assert_eq!((r.status(), r.headers().clone()), old);
            assert_eq!(to_bytes(r.into_body(), raw.len()).await?, raw);
        }
        Ok(())
    }

    #[tokio::test]
    async fn truncated_body_is_not_a_valid_segment() {
        for enc in [Encoding::Gzip, Encoding::GzipDelta4] {
            let r = negotiate(response(Body::from(movie()[..4096].to_vec())), enc).await;
            assert_eq!(r.status(), StatusCode::OK);
            assert!(to_bytes(r.into_body(), MAX_INDEX_BYTES).await.is_err());
        }
    }

    #[tokio::test]
    async fn delta4_resets_on_block_boundaries_even_with_uneven_input() -> anyhow::Result<()> {
        check_delta4_prefix(movie(), 14 * BLOCK_BYTES).await
    }

    #[tokio::test]
    async fn large_index_stream_preserves_all_four_lookahead_blocks() -> anyhow::Result<()> {
        let mut raw = movie();
        raw.resize(96 * BLOCK_BYTES, 0);
        raw[24..28].copy_from_slice(&u32::try_from(80 * BLOCK)?.to_be_bytes());
        check_delta4_prefix(raw, 85 * BLOCK_BYTES).await
    }

    #[test]
    fn reference_blocks_require_an_explicit_unambiguous_opt_in() {
        let request = GetAlistFileStreamRequest {
            mode_name: "direct".into(),
            ..Default::default()
        };
        let mut h = HeaderMap::new();
        h.insert(header::RANGE, HeaderValue::from_static("bytes=0-"));
        h.insert("x-violet-index-blocks", HeaderValue::from_static("refs-v1"));
        assert_eq!(requested(&h, &request), None);
        h.insert("x-violet-index", HeaderValue::from_static("gzip"));
        assert_eq!(requested(&h, &request), Some(Encoding::Gzip));
        h.insert("x-violet-index", HeaderValue::from_static("gzip-delta4"));
        assert_eq!(requested(&h, &request), Some(Encoding::GzipRefs));
        for key in ["x-violet-direct", "x-violet-window", "x-violet-still"] {
            let mut mixed = h.clone();
            mixed.insert(key, HeaderValue::from_static("1"));
            assert_eq!(requested(&mixed, &request), None);
        }
        h.append("x-violet-index-blocks", HeaderValue::from_static("refs-v1"));
        assert_eq!(requested(&h, &request), Some(Encoding::GzipDelta4));
        h.insert("x-violet-index-blocks", HeaderValue::from_static("other"));
        assert_eq!(requested(&h, &request), Some(Encoding::GzipDelta4));
    }

    #[tokio::test]
    async fn refs_preserve_small_indexes_and_incomplete_sources() -> anyhow::Result<()> {
        let small = negotiate(response(Body::from(movie())), Encoding::GzipRefs).await;
        assert_eq!(small.headers()["x-violet-index-filter"], "delta4");
        let mut head = movie()[..8192].to_vec();
        head[24..28].copy_from_slice(&u32::try_from(27 * BLOCK)?.to_be_bytes());
        let mut input = response(Body::from(head));
        input
            .headers_mut()
            .insert(header::CONTENT_LENGTH, HeaderValue::from_static("2097152"));
        input.headers_mut().insert(
            header::CONTENT_RANGE,
            HeaderValue::from_static("bytes 0-2097151/2097152"),
        );
        let output = negotiate(input, Encoding::GzipRefs).await;
        assert_eq!(output.headers()["x-violet-index-filter"], "delta4-refs-v1");
        assert!(to_bytes(output.into_body(), MAX_INDEX_BYTES).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn refs_preserve_range_and_require_no_extra_upstream_data() -> anyhow::Result<()> {
        let mut raw = movie();
        raw.resize(96 * BLOCK_BYTES, 0);
        raw[24..28].copy_from_slice(&u32::try_from(80 * BLOCK)?.to_be_bytes());
        let end = 85 * BLOCK_BYTES;
        let parts: Vec<_> = raw[..end]
            .chunks(9137)
            .map(|bytes| Ok::<_, std::io::Error>(Bytes::copy_from_slice(bytes)))
            .collect();
        let source = stream::iter(parts).chain(stream::once(async { panic!("overread") }));
        let mut input = response(Body::from_stream(source));
        let size = raw.len();
        input.headers_mut().insert(
            header::CONTENT_RANGE,
            format!("bytes 0-{}/{size}", size - 1).parse()?,
        );
        input
            .headers_mut()
            .insert(header::CONTENT_LENGTH, size.into());
        let output = negotiate(input, Encoding::GzipRefs).await;
        assert_eq!(output.status(), StatusCode::OK);
        let h = output.headers();
        assert_eq!(h["x-violet-index-filter"], "delta4-refs-v1");
        assert_eq!(
            h["x-violet-index-range"],
            format!("bytes 0-{}/{size}", end - 1)
        );
        assert_eq!(h["x-violet-index-validator"], "\"v1\"");
        assert_eq!(h["x-violet-index-stamp"], "etag-v1");
        assert_eq!(h[header::CACHE_CONTROL], "private, no-store");
        let compressed = to_bytes(output.into_body(), MAX_INDEX_BYTES).await?;
        let mut decoder = async_compression::tokio::bufread::GzipDecoder::new(&compressed[..]);
        let mut filtered = Vec::new();
        decoder.read_to_end(&mut filtered).await?;
        assert_eq!(filtered.len(), 85 * (BLOCK_BYTES + 12));
        for block in filtered.as_chunks::<{ BLOCK_BYTES + 12 }>().0 {
            assert_eq!(&block[..12], &[0; 12]);
        }
        Ok(())
    }

    async fn check_delta4_prefix(mut raw: Vec<u8>, end: usize) -> anyhow::Result<()> {
        for (i, byte) in raw.iter_mut().enumerate().skip(4096) {
            *byte = i.wrapping_mul(i / 17 + 83).to_le_bytes()[0];
        }
        let parts: Vec<_> = raw[..end]
            .chunks(9137)
            .map(|part| Ok::<_, std::io::Error>(Bytes::copy_from_slice(part)))
            .collect();
        let source = stream::iter(parts).chain(stream::once(async { panic!("overread") }));
        let mut input = response(Body::from_stream(source));
        let size = raw.len();
        let range = format!("bytes 0-{}/{size}", size - 1);
        input
            .headers_mut()
            .insert(header::CONTENT_RANGE, range.parse()?);
        input
            .headers_mut()
            .insert(header::CONTENT_LENGTH, size.into());
        let result = negotiate(input, Encoding::GzipDelta4).await;
        assert_eq!(result.headers()["x-violet-index-filter"], "delta4");
        assert_eq!(
            result.headers()["x-violet-index-range"],
            format!("bytes 0-{}/{size}", end - 1)
        );
        let compressed = to_bytes(result.into_body(), MAX_INDEX_BYTES).await?;
        let mut decoder = async_compression::tokio::bufread::GzipDecoder::new(&compressed[..]);
        let mut filtered = Vec::new();
        decoder.read_to_end(&mut filtered).await?;
        assert_eq!(filtered.len(), end);
        let mut restored = Vec::new();
        let (blocks, remainder) = filtered.as_chunks::<BLOCK_BYTES>();
        assert!(remainder.is_empty());
        for block in blocks {
            let mut last = [0u8; 4];
            for i in 0..block.len() {
                let lane = i % 4;
                last[lane] = last[lane].wrapping_add(block[lane * (block.len() / 4) + i / 4]);
                restored.push(last[lane]);
            }
        }
        assert_eq!(restored, raw[..end]);
        Ok(())
    }
}
