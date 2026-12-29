use std::{
    sync::{
        Arc, LazyLock,
        atomic::{AtomicBool, Ordering},
    },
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
// Keep the proxy's first two 1 MiB windows in flight together.
const PROBE: u64 = 2 * 1024 * 1024;
const MKV_PROBE: u64 = 128 * 1024;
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
    Interrupted,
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
    fill: impl Future<Output = Result<Option<Bytes>, FillError>>,
) -> Result<Frame, Arc<FillError>> {
    STILLS
        .try_get_with(key, async {
            if MISSES.contains_key(&key) {
                return Err(FillError::Unavailable);
            }
            let _slot = SLOTS.try_acquire().map_err(|_| FillError::Busy)?;
            let Some(jpeg) = fill.await? else {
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

fn still_mode(headers: &HeaderMap) -> Option<(AlistStillScope, bool)> {
    if headers.contains_key("x-violet-direct")
        || headers.get_all("x-violet-still").iter().count() != 1
        || !headers.get_all(header::RANGE).iter().eq(["bytes=0-0"])
    {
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

fn request_kind(
    headers: &HeaderMap,
    req: &GetAlistFileStreamRequest,
) -> Option<(AlistStillScope, bool)> {
    if req.head
        || req.url_index != 0
        || !matches!(
            req.mode_name.as_str(),
            "direct" | AlistProvider::WEB_MKV_HLS_MODE
        )
        || headers.get_all("x-violet-target").iter().count() > 1
        || headers.get("x-violet-target").is_some_and(|value| {
            let hash = value.as_bytes();
            hash.len() != 64 || !hash.iter().all(u8::is_ascii_hexdigit)
        })
    {
        return None;
    }
    still_mode(headers)
}

pub(super) fn bad_request() -> Response {
    private(StatusCode::BAD_REQUEST.into_response())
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

enum Source {
    Current {
        req: GetAlistFileStreamRequest,
        target: Option<String>,
    },
    Stopped {
        room_id: String,
        cursor: String,
    },
}

pub(super) async fn respond(
    state: AppState,
    meta: RequestMetadata,
    headers: HeaderMap,
    req: GetAlistFileStreamRequest,
) -> Response {
    let Some((scope, check)) = request_kind(&headers, &req) else {
        return bad_request();
    };
    let target = headers
        .get("x-violet-target")
        .and_then(|value| value.to_str().ok())
        .map(str::to_owned);
    serve(state, meta, scope, check, Source::Current { req, target }).await
}

pub(super) async fn respond_stopped(
    state: AppState,
    meta: RequestMetadata,
    headers: HeaderMap,
    room_id: String,
    cursor: String,
) -> Response {
    let Some((scope, check)) = still_mode(&headers) else {
        return bad_request();
    };
    if headers.contains_key("x-violet-target") || cursor.len() > 64 || room_id.len() > 64 {
        return bad_request();
    }
    serve(
        state,
        meta,
        scope,
        check,
        Source::Stopped { room_id, cursor },
    )
    .await
}

fn signed_file(room_id: &str, signed: &str) -> Option<GetAlistFileStreamRequest> {
    let (path, query) = signed.split_once('?')?;
    let stub = path.strip_prefix(&format!("/api/playback-providers/{room_id}/alist/"))?;
    let version = stub.strip_suffix("/files/direct/0")?;
    if version.is_empty()
        || !version
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-~".contains(&b))
    {
        return None;
    }
    let (sig, uid, rid, exp) = super::signed_query_fields(query, room_id).ok()?;
    Some(GetAlistFileStreamRequest {
        version: version.to_owned(),
        mode_name: "direct".to_owned(),
        url_index: 0,
        sig,
        uid,
        rid,
        exp,
        range: Some("bytes=0-0".into()),
        head: false,
    })
}

fn with_title(mut response: Response, title: Option<&str>) -> Response {
    use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
    if let Some(text) = title
        .map(str::trim)
        .filter(|name| !name.is_empty() && name.len() <= 1024)
        && let Ok(value) = HeaderValue::from_str(&URL_SAFE_NO_PAD.encode(text))
    {
        response.headers_mut().insert("x-violet-title", value);
    }
    response
}

async fn serve(
    state: AppState,
    meta: RequestMetadata,
    scope: AlistStillScope,
    check: bool,
    source: Source,
) -> Response {
    let executor = state.shared_api_runtime.request_executor.clone();
    let result = executor.execute_user_with_control(
        &meta.0,
        EndpointRateLimitCategory::Streaming,
        move |control, auth| async move {
            let viewer = auth.user_id();
            let denied = || ApiError::Authorization("Still unavailable".into());
            let (req, target, cursor, name) = match source {
                Source::Current { req, target } => (req, target, None, None),
                Source::Stopped { room_id, cursor } => {
                    let history =
                        Box::pin(state.shared_api_runtime.client_api.stopped_alist_still(
                            alist_deps(&state, Some(&control)),
                            viewer,
                            &room_id,
                            &cursor,
                            scope,
                        ))
                        .await?;
                    (
                        signed_file(&room_id, &history.signed_file).ok_or_else(denied)?,
                        history.target,
                        Some(history.cursor),
                        Some(history.name),
                    )
                }
            };
            let authorize = || {
                authorize_alist_still(
                    alist_deps(&state, Some(&control)),
                    &req,
                    viewer,
                    target.as_deref(),
                    scope,
                    cursor,
                )
            };
            let grant = Box::pin(authorize()).await?;
            let key = grant.key;
            // A check uses the fresh playback grant and never reads video.
            if let Some(cached) = STILLS.get(&key).await {
                return Ok(with_title(cached.response(check), name.as_deref()));
            }
            if check {
                return Ok(StatusCode::CONFLICT.into_response());
            }
            let cache = &state.proxy_slice_cache;
            let limit = if grant.matroska {
                MKV_PROBE
            } else {
                opening_limit(&req.mode_name, cache.config(), || {
                    cache.stats().current_size_bytes
                })
            };
            // An interrupted provider read is not evidence of a black or
            // unusable file. Only completed samples enter the negative cache.
            let interrupted = AtomicBool::new(false);
            let read = |span: (u64, u64)| {
                let (state, control, req) = (&state, &control, &req);
                let interrupted = &interrupted;
                async move {
                    interrupted.store(true, Ordering::Relaxed);
                    // A playlist or history permission may change without a
                    // generation change. Recheck before each additional extent.
                    if span != (0, limit - 1) && Box::pin(authorize()).await.ok()?.key != key {
                        return None;
                    }
                    let sample = read_range(state, control, req, span).await?;
                    interrupted.store(false, Ordering::Relaxed);
                    Some(sample)
                }
            };
            let fill = async {
                let jpeg = extract_near(limit, Some(grant.played_seconds), read).await;
                if jpeg.is_none() && interrupted.load(Ordering::Relaxed) {
                    Err(FillError::Interrupted)
                } else {
                    Ok(jpeg)
                }
            };
            let frame = Box::pin(fill_once(key, fill)).await;
            // Verify even empty results before returning a private title.
            if key != Box::pin(authorize()).await?.key {
                return Err(denied());
            }
            Ok(match frame {
                Ok(frame) => with_title(frame.response(false), name.as_deref()),
                Err(reason) if matches!(*reason, FillError::Busy | FillError::Interrupted) => (
                    StatusCode::SERVICE_UNAVAILABLE,
                    [(header::RETRY_AFTER, "5")],
                )
                    .into_response(),
                Err(_) => with_title(StatusCode::NO_CONTENT.into_response(), name.as_deref()),
            })
        },
    );
    private(match timeout(Duration::from_secs(15), result).await {
        Ok(Ok(response)) => response,
        Ok(Err(
            ApiError::Authentication(_) | ApiError::Authorization(_) | ApiError::NotFound(_),
        )) => StatusCode::FORBIDDEN.into_response(),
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

    // Fetch a keyframe from a shorter index only when both responses
    // can be matched by a strong tag or a paired OpenList stamp.
    fn can_seek_from_probe(&self) -> bool {
        let Some(tag) = self.etag.as_deref() else {
            return false;
        };
        if let Some(value) = tag.strip_prefix('"').and_then(|s| s.strip_suffix('"')) {
            return !value.is_empty() && value.bytes().all(|b| b.is_ascii_graphic() && b != b'"');
        }
        tag.len() == 32
            && tag.bytes().all(|b| b.is_ascii_hexdigit())
            && self.modified.as_deref().is_some_and(|date| {
                date.len() == 29
                    && chrono::DateTime::parse_from_rfc2822(date).is_ok_and(|dt| {
                        dt.timestamp() >= 0
                            && dt.timestamp_subsec_nanos() == 0
                            && dt.format("%a, %d %b %Y %H:%M:%S GMT").to_string() == date
                    })
            })
    }

    async fn grow<F: Future<Output = Option<Self>>>(
        &mut self,
        length: u64,
        read: &impl Fn((u64, u64)) -> F,
    ) -> Option<()> {
        if length > PREFIX || length > self.total {
            return None;
        }
        let present = self.bytes.len() as u64;
        if present >= length {
            return Some(());
        }
        // Always ask the authorized provider for one complete range.
        // Its slice cache can reuse the opening inside this window.
        let next = read((0, length - 1)).await?;
        if !self.same_file(&next)
            || next.bytes.len() as u64 != length
            || !next.bytes.starts_with(&self.bytes)
        {
            return None;
        }
        *self = next;
        Some(())
    }
}

// Each extra extent goes through the original authorized provider, including
// the track index and the cue near the selected Matroska cluster.
async fn read_range(
    state: &AppState,
    control: &ExecutionControl,
    original: &GetAlistFileStreamRequest,
    (start, end): (u64, u64),
) -> Option<Sample> {
    let mut req = original.clone();
    req.range = Some(format!("bytes={start}-{end}"));
    let stream = get_alist_file_stream(alist_deps(state, Some(control)), req)
        .await
        .ok()?;
    sample(stream, start, end).await
}

fn opening_limit(
    mode: &str,
    cache: &synctv_proxy::slice_cache::SliceCacheConfig,
    used: impl FnOnce() -> u64,
) -> u64 {
    // A larger second request relies on retaining the first one. Allow
    // space for both fills and two simultaneous playback reads. Skip the
    // probe when cache admission is already under pressure.
    if mode == "direct"
        && cache.enabled
        && cache.segment_ttl >= Duration::from_secs(15)
        && cache.slice_size.is_power_of_two()
        && (128 * 1024..1024 * 1024).contains(&cache.slice_size)
        && cache.max_cache_size.saturating_sub(used()) >= 4 * PREFIX
    {
        PROBE
    } else {
        PREFIX
    }
}

async fn extent<F: Future<Output = Option<Sample>>>(
    prefix: &Sample,
    read: &impl Fn((u64, u64)) -> F,
    (start, end): (u64, u64),
) -> Option<Vec<u8>> {
    if end >= prefix.total || start > end || end - start >= PREFIX {
        return None;
    }
    if end < prefix.bytes.len() as u64 {
        let range = usize::try_from(start).ok()?..=usize::try_from(end).ok()?;
        return Some(prefix.bytes.get(range)?.to_vec());
    }
    let part = read((start, end)).await?;
    prefix.same_file(&part).then_some(part.bytes)
}

enum ClusterSelection {
    Ready(Bytes),
    Empty,
}

async fn cluster_frame<F: Future<Output = Option<Vec<u8>>>>(
    prefix: &[u8],
    (start, end): (u64, u64),
    read: &impl Fn((u64, u64)) -> F,
) -> Option<ClusterSelection> {
    // A few complete video blocks normally fit in a single upstream
    // window. If the keyframe spans the cut or the first candidates are
    // dark, read the rest of this same, version-checked cluster once.
    const FIRST: u64 = 768 * 1024;
    let cut = end.min(start.checked_add(FIRST - 1)?);
    let mut cluster = read((start, cut)).await?;
    if let Some(movie) = still_mkv::movie(prefix, &cluster)
        && let Some(frame) = still_decoder::decode(&movie).await
    {
        return Some(ClusterSelection::Ready(frame));
    }
    if cut < end {
        cluster.extend_from_slice(&read((cut + 1, end)).await?);
        if let Some(movie) = still_mkv::movie(prefix, &cluster)
            && let Some(frame) = still_decoder::decode(&movie).await
        {
            return Some(ClusterSelection::Ready(frame));
        }
    }
    // A complete but unusable sample can fall back to the opening. A
    // refused, interrupted or mismatched range cannot.
    Some(ClusterSelection::Empty)
}

#[cfg(test)]
async fn extract_with<F: Future<Output = Option<Sample>>>(
    limit: u64,
    read: impl Fn((u64, u64)) -> F,
) -> Option<Bytes> {
    extract_near(limit, None, read).await
}

async fn extract_near<F: Future<Output = Option<Sample>>>(
    limit: u64,
    played: Option<f64>,
    read: impl Fn((u64, u64)) -> F,
) -> Option<Bytes> {
    let mut prefix = read((0, limit - 1)).await?;
    let full = prefix.total.min(PREFIX);
    // Modern Matroska SeekHead, Info and Tracks usually fit in 128 KiB.
    // Avoid fetching the full opening just to discard it for a later cue.
    if (prefix.bytes.len() as u64) < full
        && prefix.can_seek_from_probe()
        && let Some(range) = still_mkv::cues(&prefix.bytes, prefix.total)
    {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(9);
        let fetch = |span| extent(&prefix, &read, span);
        let cues = tokio::time::timeout_at(deadline, fetch(range))
            .await
            .ok()??;
        if let Some(span) = still_mkv::cluster_near(&prefix.bytes, &cues, prefix.total, played) {
            let decoded = cluster_frame(&prefix.bytes, span, &fetch);
            if let ClusterSelection::Ready(jpeg) =
                tokio::time::timeout_at(deadline, decoded).await.ok()??
            {
                return Some(jpeg);
            }
        }
        prefix.grow(full, &read).await?;
        return still_decoder::decode(&prefix.bytes).await;
    }
    if (prefix.bytes.len() as u64) < full
        && prefix.can_seek_from_probe()
        && let Some(size) = still_keyframe::front_index_size(&prefix.bytes)
        && size < full
    {
        prefix.grow(size, &read).await?;
        if let Some(frame) = still_keyframe::locate_near(&prefix.bytes, None, prefix.total, played)
            && frame.start >= full
        {
            // A refused or changed range must stop here. Only a complete,
            // version-matched sample can fall back to the opening when
            // the selected frame is corrupt or entirely black.
            let deadline = tokio::time::Instant::now() + Duration::from_secs(6);
            let fetch = extent(&prefix, &read, (frame.start, frame.end));
            let data = tokio::time::timeout_at(deadline, fetch).await.ok()??;
            if let Ok(Some(jpeg)) =
                tokio::time::timeout_at(deadline, decode_frame(frame, &data)).await
            {
                return Some(jpeg);
            }
            drop(data);
            prefix.grow(full, &read).await?;
            return still_decoder::decode(&prefix.bytes).await;
        }
    }
    prefix.grow(full, &read).await?;
    from_prefix_near(&prefix, played, |span| extent(&prefix, &read, span)).await
}

async fn decode_frame(frame: still_keyframe::Keyframe, data: &[u8]) -> Option<Bytes> {
    let picture = frame.annex_b(data)?;
    still_decoder::random_access(&picture, frame.demuxer).await
}

#[cfg(test)]
async fn from_prefix<F: Future<Output = Option<Vec<u8>>>>(
    prefix: &Sample,
    read: impl Fn((u64, u64)) -> F,
) -> Option<Bytes> {
    from_prefix_near(prefix, None, read).await
}

async fn from_prefix_near<F: Future<Output = Option<Vec<u8>>>>(
    prefix: &Sample,
    played: Option<f64>,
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
            let span = still_mkv::cluster_near(&prefix.bytes, &cues, prefix.total, played)?;
            let cluster = read(span).await?;
            let movie = still_mkv::movie(&prefix.bytes, &cluster)?;
            return still_decoder::decode(&movie).await;
        }
        let frame = still_keyframe::locate_near(&prefix.bytes, index, prefix.total, played)?;
        let data = read((frame.start, frame.end)).await?;
        decode_frame(frame, &data).await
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
    let mut limit = end.checked_sub(start)?.checked_add(1)?;
    // A server ignoring the initial range can still return a complete
    // small file. Preserve the previous cap without reading it twice.
    if first.status == 200 && start == 0 && matches!(limit, PROBE | MKV_PROBE) {
        limit = PREFIX;
    }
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

    #[test]
    fn history_accepts_only_the_server_generated_same_room_original() {
        let path =
            "/api/playback-providers/room_A/alist/version_2/files/direct/0?uid=u&sig=s&exp=2";
        let req = signed_file("room_A", path).expect("original");
        assert_eq!(req.version, "version_2");
        assert_eq!(req.range.as_deref(), Some("bytes=0-0"));
        assert!(signed_file("room_B", path).is_none());
        for bad in [
            format!("https://example.test{path}"),
            path.replace("version_2", "../x"),
            path.replace("direct", "transcoded"),
            path.replace("direct/0", "direct/1"),
            path.replace("sig=s&", ""),
            path.replace("files/direct/0", "thumbnail"),
        ] {
            assert!(signed_file("room_A", &bad).is_none());
        }
        let with = with_title(StatusCode::NO_CONTENT.into_response(), Some("第 2 集"));
        assert!(with.headers().contains_key("x-violet-title"));
        let without = with_title(
            StatusCode::NO_CONTENT.into_response(),
            Some(&"x".repeat(1025)),
        );
        assert!(!without.headers().contains_key("x-violet-title"));
    }

    #[tokio::test]
    async fn fills_share_work_and_busy_slots_do_not_poison_the_cache() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        let reads = AtomicUsize::new(0);
        let frame = Bytes::from_static(b"sample");
        let read = || async {
            reads.fetch_add(1, Ordering::SeqCst);
            tokio::task::yield_now().await;
            Ok(Some(frame.clone()))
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
        assert!(fill_once([3; 32], async { Ok(None) }).await.is_err());
        assert_eq!(
            *fill_once([3; 32], read())
                .await
                .err()
                .expect("failure cached briefly"),
            FillError::Unavailable
        );
        assert_eq!(reads.load(Ordering::SeqCst), 2);
        assert_eq!(
            *fill_once([4; 32], async { Err(FillError::Interrupted) })
                .await
                .err()
                .expect("transport failure"),
            FillError::Interrupted
        );
        assert!(fill_once([4; 32], read()).await.is_ok());
        assert_eq!(reads.load(Ordering::SeqCst), 3);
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

    #[test]
    fn only_enabled_small_slices_for_direct_files_use_a_probe() {
        let mut cache = synctv_proxy::slice_cache::SliceCacheConfig {
            enabled: true,
            slice_size: 128 * 1024,
            ..Default::default()
        };
        assert_eq!(opening_limit("direct", &cache, || 0), PROBE);
        assert_eq!(
            opening_limit("direct", &cache, || cache.max_cache_size - PREFIX),
            PREFIX
        );
        assert_eq!(opening_limit("direct", &cache, || u64::MAX), PREFIX);
        assert_eq!(opening_limit("violet_mkv", &cache, || 0), PREFIX);
        cache.enabled = false;
        assert_eq!(
            opening_limit("direct", &cache, || panic!("disabled")),
            PREFIX
        );
        cache.enabled = true;
        cache.slice_size = 2 * 1024 * 1024;
        assert_eq!(opening_limit("direct", &cache, || 0), PREFIX);
        cache.slice_size = 127 * 1024;
        assert_eq!(opening_limit("direct", &cache, || 0), PREFIX);
        cache.slice_size = 128 * 1024;
        cache.segment_ttl = Duration::from_secs(5);
        assert_eq!(opening_limit("direct", &cache, || 0), PREFIX);
    }

    fn piece(bytes: &[u8], tag: Option<&str>, date: Option<&str>) -> Sample {
        Sample {
            bytes: bytes.to_vec(),
            total: 12,
            etag: tag.map(str::to_owned),
            modified: date.map(str::to_owned),
        }
    }

    #[tokio::test]
    async fn opening_extensions_reject_denied_incomplete_or_changed_ranges() {
        const TAG: &str = "0123456789abcdef0123456789abcdef";
        const DATE: &str = "Sun, 06 Nov 1994 08:49:37 GMT";
        for (etag, date) in [(Some("\"v1\""), None), (Some(TAG), Some(DATE))] {
            let mut opening = piece(b"1234", etag, date);
            assert!(opening.can_seek_from_probe());
            let mut other = piece(b"12345678", etag, date);
            other.total += 1;
            for response in [
                None,
                Some(other),
                Some(piece(b"1234567", etag, date)),
                Some(piece(b"123456789", etag, date)),
                Some(piece(b"abcd5678", etag, date)),
                Some(piece(b"12345678", Some("\"v2\""), date)),
                Some(piece(
                    b"12345678",
                    etag,
                    Some("Sun, 06 Nov 1994 08:49:38 GMT"),
                )),
                Some(piece(b"12345678", None, None)),
            ] {
                let read = std::cell::RefCell::new(response);
                let result = opening
                    .grow(8, &|span| {
                        assert_eq!(span, (0, 7));
                        std::future::ready(read.take())
                    })
                    .await;
                assert!(result.is_none());
                assert_eq!(opening.bytes, b"1234");
            }
            opening
                .grow(8, &|span| {
                    assert_eq!(span, (0, 7));
                    std::future::ready(Some(piece(b"12345678", etag, date)))
                })
                .await
                .expect("versioned extension");
            assert_eq!(opening.bytes, b"12345678");
            let next = |span| {
                assert_eq!(span, (8, 11));
                std::future::ready(Some(piece(b"xyz0", Some("\"v2\""), date)))
            };
            assert_eq!(extent(&opening, &next, (8, 11)).await, None);
        }
    }

    #[tokio::test]
    async fn uncertain_versions_require_one_complete_replacement() {
        for (etag, date) in [
            (None, None),
            (Some("W/\"item\""), None),
            (Some("\"\""), None),
            (Some("\"v\"x\""), None),
            (None, Some("Sun, 06 Nov 1994 08:49:37 GMT")),
            (Some("0123456789abcdef0123456789abcdef"), None),
            (
                Some("0123456789abcdef0123456789abcdef"),
                Some("Sun, 37 Nov 1994 08:49:37 GMT"),
            ),
        ] {
            let mut opening = piece(b"1234", etag, date);
            assert!(!opening.can_seek_from_probe());
            let read = |data: &'static [u8]| {
                move |span| {
                    assert_eq!(span, (0, 7));
                    std::future::ready(Some(piece(data, etag, date)))
                }
            };
            assert!(opening.grow(8, &read(b"abcd5678")).await.is_none());
            assert_eq!(opening.bytes, b"1234");
            opening
                .grow(8, &read(b"12345678"))
                .await
                .expect("whole prefix");
            assert_eq!(opening.bytes, b"12345678");
        }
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
    async fn only_a_verified_bad_keyframe_can_fall_back_to_the_full_opening() {
        use std::{cell::RefCell, io::Read as _, process::Command};

        let Ok(encoders) = Command::new("ffmpeg")
            .args(["-hide_banner", "-encoders"])
            .output()
        else {
            return;
        };
        if !String::from_utf8_lossy(&encoders.stdout)
            .split_whitespace()
            .any(|s| s == "libx264")
        {
            return;
        }
        // Constant-rate filler puts the selected sync sample past the
        // 4 MiB opening while keeping encoding work small.
        let dir = tempfile::tempdir().expect("temp dir");
        let file = dir.path().join("far.mp4");
        let status = Command::new("ffmpeg")
            .args([
                "-nostdin",
                "-loglevel",
                "error",
                "-n",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=320x180:rate=24:duration=8",
                "-threads",
                "1",
                "-g",
                "24",
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-bf",
                "0",
                "-b:v",
                "22M",
                "-maxrate",
                "22M",
                "-minrate",
                "22M",
                "-bufsize",
                "22M",
                "-x264-params",
                "nal-hrd=cbr:scenecut=0",
                "-movflags",
                "+faststart",
            ])
            .arg(&file)
            .status()
            .expect("create movie");
        assert!(status.success());
        let mut file = std::fs::File::open(&file).expect("open fixture");
        let total = file.metadata().expect("size").len();
        let mut bytes = vec![0; still_decoder::MAX_PREFIX];
        file.read_exact(&mut bytes).expect("read opening");
        let frame = still_keyframe::locate(&bytes, None, total).expect("sync sample");
        assert!(frame.start >= PREFIX);
        let seek = (frame.start, frame.end);
        for tag in [None, Some("\"other\""), Some("\"same\"")] {
            let calls = RefCell::new(Vec::new());
            let image = extract_with(PROBE, |span| {
                calls.borrow_mut().push(span);
                let part = if span == seek {
                    tag.map(|id| Sample {
                        bytes: vec![0; usize::try_from(span.1 - span.0 + 1).expect("sample size")],
                        total,
                        etag: Some(id.to_owned()),
                        modified: None,
                    })
                } else {
                    assert_eq!(span.0, 0);
                    Some(Sample {
                        bytes: bytes[..=usize::try_from(span.1).expect("end")].to_vec(),
                        total,
                        etag: Some("\"same\"".to_owned()),
                        modified: None,
                    })
                };
                std::future::ready(part)
            })
            .await;
            let mut expected = vec![(0, PROBE - 1), seek];
            if tag == Some("\"same\"") {
                expected.push((0, PREFIX - 1));
                assert!(
                    image
                        .expect("opening fallback")
                        .starts_with(b"\xff\xd8\xff")
                );
            } else {
                assert!(image.is_none());
            }
            assert_eq!(calls.into_inner(), expected);
        }
    }

    #[tokio::test]
    async fn a_short_cluster_probe_extends_once_but_never_retries_a_refused_read() {
        use std::cell::RefCell;
        let requested = RefCell::new(Vec::new());
        let load = |range| {
            requested.borrow_mut().push(range);
            std::future::ready(Some(vec![0; 32]))
        };
        let cut = 768 * 1024;
        let range = (500, 2 * cut + 499);
        assert!(matches!(
            cluster_frame(&[], range, &load).await,
            Some(ClusterSelection::Empty)
        ));
        assert_eq!(requested.take(), [(500, cut + 499), (cut + 500, range.1)]);
        let refuse = |span| {
            requested.borrow_mut().push(span);
            std::future::ready(None)
        };
        assert!(cluster_frame(&[], range, &refuse).await.is_none());
        assert_eq!(requested.take(), [(500, cut + 499)]);
    }

    #[tokio::test]
    async fn a_server_ignoring_the_initial_probe_can_only_return_one_small_file() {
        let file = |size| {
            let response = AlistFileStreamResponse {
                chunk: Some(StreamChunk {
                    status: 200,
                    content_length: Some(size),
                    data: Bytes::from(vec![0; usize::try_from(size).expect("bounded test file")]),
                    ..Default::default()
                }),
            };
            Box::pin(futures::stream::iter([Ok(response)])) as AlistFileStreamResponseStream
        };
        for size in [PROBE, MKV_PROBE] {
            let small = sample(file(size + 1), 0, size - 1)
                .await
                .expect("complete file");
            assert_eq!(small.bytes.len() as u64, size + 1);
            assert!(sample(file(PREFIX + 1), 0, size - 1).await.is_none());
            assert!(sample(file(size + 1), 1, size).await.is_none());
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
