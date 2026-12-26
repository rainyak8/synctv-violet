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
use tokio_util::io::{ReaderStream, StreamReader};

const BLOCK: u64 = 32 * 1024;
const MAX_INDEX: u64 = 4 * 1024 * 1024;
const LOOKAHEAD: u64 = 4 * BLOCK;

pub(super) fn requested(headers: &HeaderMap, req: &GetAlistFileStreamRequest) -> bool {
    !req.head
        && req.mode_name == "direct"
        && req.url_index == 0
        && !headers.contains_key("x-violet-direct")
        && !headers.contains_key("x-violet-still")
        && headers.get_all("x-violet-index").iter().eq(["gzip"])
        && headers.get_all(header::RANGE).iter().eq(["bytes=0-"])
}

fn full_range(response: &Response) -> Option<(u64, HeaderValue)> {
    let h = response.headers();
    if response.status() != StatusCode::PARTIAL_CONTENT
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
    (end >= 8 * BLOCK && count <= MAX_INDEX && count < size).then_some(count)
}

pub(super) async fn negotiate(response: Response) -> Response {
    let Some((size, validator)) = full_range(&response) else {
        return response;
    };
    let (mut parts, body) = response.into_parts();
    let mut source = body.into_data_stream();
    // A metadata-only first message from the provider can have an empty body.
    let first = loop {
        match source.next().await {
            Some(Ok(chunk)) if chunk.is_empty() => continue,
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

    // End the upstream reader at the exact block boundary. Do not buffer the
    // whole index or fetch one more chunk after the last byte.
    let prefix = stream::try_unfold((count, input), |(left, mut input)| async move {
        if left == 0 {
            return Ok(None);
        }
        let mut data = input
            .next()
            .await
            .ok_or_else(|| std::io::Error::from(std::io::ErrorKind::UnexpectedEof))?
            .map_err(std::io::Error::other)?;
        data.truncate(left as usize);
        let remaining = left - data.len() as u64;
        Ok::<_, std::io::Error>(Some((data, (remaining, input))))
    });
    // Browsers force Accept-Encoding: identity on byte ranges. Negotiate an
    // explicit gzip payload, leaving HTTP content coding and Range untouched.
    let gzip = GzipEncoder::with_quality(StreamReader::new(prefix), Level::Fastest);
    parts.status = StatusCode::OK;
    let h = &mut parts.headers;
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
    let range = format!("bytes 0-{}/{size}", count - 1);
    h.insert(
        "x-violet-index-range",
        HeaderValue::from_str(&range).expect("decimal byte range"),
    );
    Response::from_parts(
        parts,
        Body::from_stream(ReaderStream::with_capacity(gzip, BLOCK as usize)),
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
        bytes[24..28].copy_from_slice(&(9_u32 * BLOCK as u32).to_be_bytes());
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
        assert!(!requested(&h, &req));
        h.insert("x-violet-index", HeaderValue::from_static("gzip"));
        assert!(requested(&h, &req));
        req.head = true;
        assert!(!requested(&h, &req));
        req.head = false;
        for value in ["bytes=0-0", "bytes=1-", "bytes=0-5,9-"] {
            h.insert(header::RANGE, HeaderValue::from_static(value));
            assert!(!requested(&h, &req));
        }
        h.insert(header::RANGE, HeaderValue::from_static("bytes=0-"));
        for name in ["x-violet-direct", "x-violet-still", "x-violet-index"] {
            let mut invalid = h.clone();
            invalid.append(name, HeaderValue::from_static("1"));
            assert!(!requested(&invalid, &req));
        }
        req.mode_name = "violet_mkv".into();
        assert!(!requested(&h, &req));
    }

    #[tokio::test]
    async fn returns_original_prefix_as_distinct_private_representation() -> anyhow::Result<()> {
        let raw = movie();
        let split = 14 * BLOCK as usize;
        let chunks = vec![
            Bytes::new(),
            Bytes::copy_from_slice(&raw[..4096]),
            Bytes::copy_from_slice(&raw[4096..split]),
        ];
        let source = stream::iter(chunks.into_iter().map(Ok::<_, std::io::Error>)).chain(
            stream::once(async { panic!("read beyond requested prefix") }),
        );
        let result = negotiate(response(Body::from_stream(source))).await;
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
            let r = negotiate(r).await;
            assert_eq!((r.status(), r.headers().clone()), old);
            assert_eq!(to_bytes(r.into_body(), raw.len()).await?, raw);
        }
        Ok(())
    }

    #[tokio::test]
    async fn truncated_body_is_not_a_valid_segment() {
        let r = negotiate(response(Body::from(movie()[..4096].to_vec()))).await;
        assert_eq!(r.status(), StatusCode::OK);
        assert!(to_bytes(r.into_body(), MAX_INDEX as usize).await.is_err());
    }
}
