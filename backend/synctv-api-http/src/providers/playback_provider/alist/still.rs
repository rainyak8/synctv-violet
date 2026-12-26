use std::{
    sync::{Arc, LazyLock},
    time::Duration,
};

use axum::{
    http::{HeaderMap, HeaderValue, StatusCode, header},
    response::{IntoResponse, Response},
};
use bytes::Bytes;
use futures::StreamExt;
use moka::future::Cache;
use synctv_api_common::{
    impls::{ApiError, EndpointRateLimitCategory},
    playback_provider::alist::{
        AlistFileStreamResponseStream, AlistStillScope, authorize_alist_still,
        get_alist_file_stream,
    },
};
use synctv_core::provider::{AlistProvider, ExecutionControl};
use synctv_proto::playback_provider::alist::GetAlistFileStreamRequest;
use tokio::{sync::Semaphore, time::timeout};

use super::{
    AppState, RequestMetadata, alist_deps, still_decoder, still_keyframe, still_mkv, still_mp4,
    vary_direct,
};

const PREFIX: u64 = still_decoder::MAX_PREFIX as u64;
type Key = [u8; 32];

// A new grant can resolve to a different, already-cached image. The client
// must compare the fill ID, not just check whether *some* image exists.
#[derive(Clone)]
struct Frame {
    id: uuid::Uuid,
    jpeg: Bytes,
}

impl Frame {
    fn response(self, check: bool) -> Response {
        let mut response = if check {
            StatusCode::NO_CONTENT.into_response()
        } else {
            ([(header::CONTENT_TYPE, "image/jpeg")], self.jpeg).into_response()
        };
        response.headers_mut().insert(
            "x-violet-frame",
            HeaderValue::from_str(&self.id.simple().to_string()).expect("hex frame id"),
        );
        response
    }
}

#[derive(Debug, PartialEq, Eq)]
enum FillError {
    Busy,
    Unavailable,
}

// Never retain a URL, signature, source bytes or an error body. Same-file
// requests share one fill, but each viewer must pass authorization first.
static STILLS: LazyLock<Cache<Key, Frame>> = LazyLock::new(|| {
    Cache::builder()
        .max_capacity(64)
        .time_to_live(Duration::from_mins(45))
        .build()
});
static MISSES: LazyLock<Cache<Key, ()>> = LazyLock::new(|| {
    Cache::builder()
        .max_capacity(128)
        .time_to_live(Duration::from_secs(60))
        .build()
});
static SLOTS: Semaphore = Semaphore::const_new(2);

async fn fill_once(
    key: Key,
    fill: impl Future<Output = Option<Bytes>>,
) -> Result<Frame, Arc<FillError>> {
    STILLS
        .try_get_with(key, async {
            if MISSES.contains_key(&key) {
                return Err(FillError::Unavailable);
            }
            let _slot = SLOTS.try_acquire().map_err(|_| FillError::Busy)?;
            let Some(jpeg) = fill.await else {
                MISSES.insert(key, ()).await;
                return Err(FillError::Unavailable);
            };
            Ok(Frame {
                id: uuid::Uuid::new_v4(),
                jpeg,
            })
        })
        .await
}

fn request_kind(
    headers: &HeaderMap,
    req: &GetAlistFileStreamRequest,
) -> Option<(AlistStillScope, bool)> {
    let valid = !req.head
        && req.url_index == 0
        && matches!(
            req.mode_name.as_str(),
            "direct" | AlistProvider::WEB_MKV_HLS_MODE
        )
        && !headers.contains_key("x-violet-direct")
        && headers.get_all("x-violet-target").iter().count() <= 1
        && headers.get("x-violet-target").is_none_or(|value| {
            let hash = value.as_bytes();
            hash.len() == 64 && hash.iter().all(u8::is_ascii_hexdigit)
        })
        && headers.get_all("x-violet-still").iter().count() == 1
        && headers.get_all(header::RANGE).iter().eq(["bytes=0-0"]);
    if !valid {
        return None;
    }
    match headers["x-violet-still"].as_bytes() {
        b"1" => Some((AlistStillScope::Member, false)),
        b"check" => Some((AlistStillScope::Member, true)),
        b"public" => Some((AlistStillScope::PublicCard, false)),
        b"public-check" => Some((AlistStillScope::PublicCard, true)),
        _ => None,
    }
}

fn private(mut response: Response) -> Response {
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    response.headers_mut().insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    vary_direct(response)
}

pub(super) async fn respond(
    state: AppState,
    meta: RequestMetadata,
    headers: HeaderMap,
    req: GetAlistFileStreamRequest,
) -> Response {
    let Some((scope, check)) = request_kind(&headers, &req) else {
        return private(StatusCode::BAD_REQUEST.into_response());
    };
    let executor = state.shared_api_runtime.request_executor.clone();
    let result = executor.execute_user_with_control(
        &meta.0,
        EndpointRateLimitCategory::Streaming,
        move |control, auth| async move {
            let hash = headers
                .get("x-violet-target")
                .and_then(|value| value.to_str().ok());
            let authorize = || {
                authorize_alist_still(
                    alist_deps(&state, Some(&control)),
                    &req,
                    auth.user_id(),
                    hash,
                    scope,
                )
            };
            let key = authorize().await?;
            // A visible card may outlive a credential change. A check uses
            // the fresh playback grant, never reads video or starts FFmpeg.
            if let Some(cached) = STILLS.get(&key).await {
                return Ok(cached.response(check));
            }
            if check {
                return Ok(StatusCode::CONFLICT.into_response());
            }
            let frame = Box::pin(fill_once(key, extract(&state, &control, req.clone()))).await;
            // A switch or revocation can race a slow extraction or a shared fill.
            if frame.is_ok() && key != authorize().await? {
                return Err(ApiError::Authorization("Still unavailable".into()));
            }
            Ok(match frame {
                Ok(frame) => frame.response(false),
                Err(reason) if *reason == FillError::Busy => (
                    StatusCode::SERVICE_UNAVAILABLE,
                    [(header::RETRY_AFTER, "5")],
                )
                    .into_response(),
                Err(_) => StatusCode::NO_CONTENT.into_response(),
            })
        },
    );
    private(match timeout(Duration::from_secs(15), result).await {
        Ok(Ok(response)) => response,
        Ok(Err(ApiError::Authentication(_) | ApiError::Authorization(_))) => {
            StatusCode::FORBIDDEN.into_response()
        }
        Ok(Err(ApiError::RateLimited(_) | ApiError::RateLimitedWithRetry { .. })) => {
            StatusCode::TOO_MANY_REQUESTS.into_response()
        }
        _ => StatusCode::SERVICE_UNAVAILABLE.into_response(),
    })
}

struct Sample {
    bytes: Vec<u8>,
    total: u64,
    etag: Option<String>,
    modified: Option<String>,
}

impl Sample {
    fn same_file(&self, part: &Self) -> bool {
        self.total == part.total && self.etag == part.etag && self.modified == part.modified
    }
}

// Each extra extent goes through the original authorized provider, including
// the track index and the cue near the selected Matroska cluster.
async fn extent(
    state: &AppState,
    control: &ExecutionControl,
    original: &GetAlistFileStreamRequest,
    prefix: &Sample,
    (start, end): (u64, u64),
) -> Option<Vec<u8>> {
    if end >= prefix.total || start > end || end - start >= PREFIX {
        return None;
    }
    if end < prefix.bytes.len() as u64 {
        let range = usize::try_from(start).ok()?..=usize::try_from(end).ok()?;
        return Some(prefix.bytes.get(range)?.to_vec());
    }
    let mut req = original.clone();
    req.range = Some(format!("bytes={start}-{end}"));
    let stream = get_alist_file_stream(alist_deps(state, Some(control)), req)
        .await
        .ok()?;
    let part = sample(stream, start, end).await?;
    prefix.same_file(&part).then_some(part.bytes)
}

async fn extract(
    state: &AppState,
    control: &ExecutionControl,
    mut req: GetAlistFileStreamRequest,
) -> Option<Bytes> {
    req.range = Some(format!("bytes=0-{}", PREFIX - 1));
    let stream = get_alist_file_stream(alist_deps(state, Some(control)), req.clone())
        .await
        .ok()?;
    let prefix = sample(stream, 0, PREFIX - 1).await?;
    from_prefix(&prefix, |range| {
        extent(state, control, &req, &prefix, range)
    })
    .await
}

async fn from_prefix<F: Future<Output = Option<Vec<u8>>>>(
    prefix: &Sample,
    read: impl Fn((u64, u64)) -> F,
) -> Option<Bytes> {
    // A trailing moov is required even for decoding the start of a non-seekable MP4.
    let tail = match still_mp4::tail_range(&prefix.bytes, prefix.total) {
        Some(range) => Some(read(range).await?),
        None => None,
    };
    let index = tail.as_deref();

    // Prefer a frame past the intro. A slow or refused follow-up range must
    // still leave the already authorized opening available to the decoder.
    let feature = async {
        if let Some(range) = still_mkv::cues(&prefix.bytes, prefix.total) {
            let cues = read(range).await?;
            let span = still_mkv::cluster(&prefix.bytes, &cues, prefix.total)?;
            let cluster = read(span).await?;
            let movie = still_mkv::movie(&prefix.bytes, &cluster)?;
            return still_decoder::decode(&movie).await;
        }
        let frame = still_keyframe::locate(&prefix.bytes, index, prefix.total)?;
        let data = read((frame.start, frame.end)).await?;
        let picture = frame.annex_b(&data)?;
        still_decoder::random_access(&picture, frame.demuxer).await
    };
    if let Ok(Some(jpeg)) = timeout(Duration::from_secs(6), feature).await {
        return Some(jpeg);
    }
    if let Some(index) = index {
        let movie = still_mp4::fast_start(&prefix.bytes, index)?;
        still_decoder::decode(&movie).await
    } else {
        still_decoder::decode(&prefix.bytes).await
    }
}

// The provider sends one metadata chunk followed by data. Reject ignored,
// shifted, compressed, oversized or incomplete ranges before decoding.
async fn sample(mut stream: AlistFileStreamResponseStream, start: u64, end: u64) -> Option<Sample> {
    let first = stream.next().await?.ok()?.chunk?;
    if first.location.is_some()
        || first.content_encoding.as_deref().unwrap_or("identity") != "identity"
    {
        return None;
    }
    let limit = end.checked_sub(start)?.checked_add(1)?;
    if limit > PREFIX {
        return None;
    }
    let total = match first.status {
        206 => {
            let range = first.content_range.as_deref()?;
            let (_, total) = range.split_once('/')?;
            let total = total.parse::<u64>().ok()?;
            let last = end.min(total.checked_sub(1)?);
            if range != format!("bytes {start}-{last}/{total}") {
                return None;
            }
            total
        }
        200 if start == 0 && first.content_range.is_none() && first.content_length? <= limit => {
            first.content_length?
        }
        _ => return None,
    };
    let expected = total.checked_sub(start)?.min(limit);
    if expected == 0
        || first.content_length.is_some_and(|len| len != expected)
        || first.data.len() as u64 > expected
    {
        return None;
    }
    let expected = usize::try_from(expected).ok()?;
    let mut bytes = Vec::with_capacity(expected);
    bytes.extend_from_slice(&first.data);
    while let Some(item) = stream.next().await {
        let part = item.ok()?.chunk?;
        if part.status != 0 || part.data.len() > expected - bytes.len() {
            return None;
        }
        bytes.extend_from_slice(&part.data);
    }
    (bytes.len() == expected).then_some(Sample {
        bytes,
        total,
        etag: first.etag,
        modified: first.last_modified,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use synctv_proto::playback_provider::{alist::AlistFileStreamResponse, common::StreamChunk};

    #[tokio::test]
    async fn fills_share_work_and_busy_slots_do_not_poison_the_cache() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        let reads = AtomicUsize::new(0);
        let frame = Bytes::from_static(b"sample");
        let read = || async {
            reads.fetch_add(1, Ordering::SeqCst);
            tokio::task::yield_now().await;
            Some(frame.clone())
        };
        let key = [1; 32];
        let (left, right) = tokio::join!(fill_once(key, read()), fill_once(key, read()));
        let first = left.expect("first fill succeeds");
        let other = right.expect("concurrent request shares the frame");
        assert_eq!(first.jpeg, frame);
        assert_eq!(first.id, other.id);
        let response = first.clone().response(false);
        assert_eq!(response.status(), StatusCode::OK);
        let check = other.response(true);
        assert_eq!(check.status(), StatusCode::NO_CONTENT);
        assert_eq!(
            response.headers()["x-violet-frame"],
            check.headers()["x-violet-frame"]
        );
        assert_eq!(response.headers()["x-violet-frame"].as_bytes().len(), 32);
        let all_slots = SLOTS.try_acquire_many(2).expect("both slots released");
        assert_eq!(
            fill_once(key, read()).await.expect("cache hit").id,
            first.id
        );
        assert_eq!(
            *fill_once([2; 32], read())
                .await
                .err()
                .expect("no slots available"),
            FillError::Busy
        );
        assert_eq!(reads.load(Ordering::SeqCst), 1);
        drop(all_slots);
        let next = fill_once([2; 32], read()).await.expect("slot available");
        assert_eq!(next.jpeg, frame);
        assert_ne!(next.id, first.id);
        assert!(fill_once([3; 32], async { None }).await.is_err());
        assert_eq!(
            *fill_once([3; 32], read())
                .await
                .err()
                .expect("failure cached briefly"),
            FillError::Unavailable
        );
        assert_eq!(reads.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn opt_in_is_distinct_from_direct_playback_and_supports_only_a_digest() {
        let requested = |headers: &HeaderMap, req: &GetAlistFileStreamRequest| {
            request_kind(headers, req).is_some()
        };
        let mut req = GetAlistFileStreamRequest {
            mode_name: "direct".into(),
            ..Default::default()
        };
        let mut headers = HeaderMap::new();
        headers.insert(header::RANGE, HeaderValue::from_static("bytes=0-0"));
        assert!(!requested(&headers, &req));
        headers.insert("x-violet-still", HeaderValue::from_static("1"));
        assert_eq!(
            request_kind(&headers, &req),
            Some((AlistStillScope::Member, false))
        );
        req.mode_name = "violet_mkv".into();
        headers.insert("x-violet-target", HeaderValue::from_static("/movie.mkv"));
        assert!(!requested(&headers, &req));
        headers.insert(
            "x-violet-target",
            HeaderValue::from_static(
                "abcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcd",
            ),
        );
        assert!(requested(&headers, &req));
        headers.insert("x-violet-still", HeaderValue::from_static("check"));
        assert_eq!(
            request_kind(&headers, &req),
            Some((AlistStillScope::Member, true))
        );
        headers.insert("x-violet-still", HeaderValue::from_static("public"));
        assert_eq!(
            request_kind(&headers, &req),
            Some((AlistStillScope::PublicCard, false))
        );
        headers.insert("x-violet-still", HeaderValue::from_static("public-check"));
        assert_eq!(
            request_kind(&headers, &req),
            Some((AlistStillScope::PublicCard, true))
        );
        headers.append("x-violet-still", HeaderValue::from_static("1"));
        assert!(!requested(&headers, &req));
        headers.insert("x-violet-still", HeaderValue::from_static("1"));
        headers.insert("x-violet-direct", HeaderValue::from_static("1"));
        assert!(!requested(&headers, &req));
        headers.remove("x-violet-direct");
        req.head = true;
        assert!(!requested(&headers, &req));
        let response = private(StatusCode::NO_CONTENT.into_response());
        assert_eq!(
            response.headers()[header::CACHE_CONTROL],
            "private, no-store"
        );
        assert!(
            response
                .headers()
                .get_all(header::VARY)
                .iter()
                .any(|v| v == "X-Violet-Still")
        );
    }

    fn video(status: u32, range: Option<&str>, len: u64) -> AlistFileStreamResponseStream {
        let chunks = [
            StreamChunk {
                status,
                content_range: range.map(str::to_owned),
                content_length: Some(len),
                ..Default::default()
            },
            StreamChunk {
                data: Bytes::from_static(b"data"),
                ..Default::default()
            },
        ];
        Box::pin(futures::stream::iter(
            chunks.map(|chunk| Ok(AlistFileStreamResponse { chunk: Some(chunk) })),
        ))
    }

    #[tokio::test]
    async fn denied_cues_or_sync_sample_still_decodes_the_prefix() {
        use std::{cell::Cell, process::Command};

        let Ok(encoders) = Command::new("ffmpeg")
            .args(["-hide_banner", "-encoders"])
            .output()
        else {
            return;
        };
        for ext in ["mkv", "mp4"] {
            let dir = tempfile::tempdir().expect("temp dir");
            let path = dir.path().join(format!("prefix.{ext}"));
            let mut cmd = Command::new("ffmpeg");
            cmd.args([
                "-nostdin",
                "-loglevel",
                "error",
                "-n",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=320x180:rate=10:duration=8",
                "-threads",
                "1",
                "-g",
                "10",
                "-bf",
                "0",
            ]);
            if ext == "mp4" {
                if !String::from_utf8_lossy(&encoders.stdout)
                    .split_whitespace()
                    .any(|s| s == "libx264")
                {
                    continue;
                }
                cmd.args([
                    "-c:v",
                    "libx264",
                    "-preset",
                    "ultrafast",
                    "-movflags",
                    "+faststart",
                ]);
            } else {
                cmd.args(["-c:v", "mpeg4"]);
            }
            assert!(cmd.arg(&path).status().expect("create movie").success());
            let mut bytes = std::fs::read(&path).expect("read movie");
            let total = bytes.len() as u64;
            let missing = if ext == "mp4" {
                let frame = still_keyframe::locate(&bytes, None, total).expect("sync sample");
                (frame.start, frame.end)
            } else {
                still_mkv::cues(&bytes, total).expect("trailing cues")
            };
            bytes.truncate(usize::try_from(missing.0).expect("cut"));
            let prefix = Sample {
                bytes,
                total,
                etag: None,
                modified: None,
            };
            let attempted = Cell::new(false);
            let image = from_prefix(&prefix, |range| {
                assert_eq!(range, missing);
                assert!(!attempted.replace(true));
                std::future::ready(None)
            })
            .await;
            assert!(attempted.get(), "{ext} did not try the extra read");
            let jpeg = image.expect("decode the remaining non-black prefix");
            assert!(jpeg.starts_with(b"\xff\xd8\xff") && jpeg.ends_with(b"\xff\xd9"));
        }
    }

    #[tokio::test]
    async fn samples_are_exact_finite_ranges() {
        assert!(sample(video(200, None, 4), 0, 9).await.is_some());
        assert!(
            sample(video(206, Some("bytes 8-11/12"), 4), 8, 16)
                .await
                .is_some()
        );
        for invalid in [
            video(200, None, PREFIX + 1),
            video(206, Some("bytes 1-4/100"), 4),
            video(206, Some("bytes 0-3/100"), 5),
            video(206, Some("bytes 0-3/3"), 4),
            video(200, None, 3),
            video(401, None, 4),
            video(302, None, 4),
        ] {
            assert!(sample(invalid, 0, 3).await.is_none());
        }
    }
}
