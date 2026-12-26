//! OpenList progressive reads use at most two 1 MiB windows. Keep the
//! original slice boundaries for seeks and reuse.

use std::collections::VecDeque;
use std::io;
use std::sync::Arc;

use anyhow::ensure;
use axum::body::Body;
use axum::http::StatusCode;
use axum::response::Response;
use bytes::BytesMut;
use futures::TryStreamExt as _;
use tokio::sync::mpsc;
use tokio_util::task::AbortOnDropHandle;

use super::{
    CacheStatus, ClientRangePlan, FetchedSlice, ProxyRequestContext,
    RANGE_EAGER_ASSEMBLY_MAX_BYTES, RangeAssemblyError, SliceCache,
    apply_cached_slice_response_headers, check_stream_active, crop_slice_for_range,
    format_content_range, proxy_error_from_client_range_error, range_bounds_for_total,
    stream_existing_response_with_status, upstream_client_error_should_pass_through,
};
use crate::slice_cache::etag::WindowVersion;
use crate::slice_cache::types::SliceFetchRequest;

pub(super) const WINDOW_BYTES: usize = 1024 * 1024;

pub(super) enum Initial {
    Cold,
    Probe(FetchedSlice),
    Seek {
        version: WindowVersion,
        total_size: u64,
    },
}

#[derive(PartialEq, Eq)]
pub(super) enum ReadMode {
    Standard,
    ShortMkv,
    Merged,
}

pub(super) fn read_mode(
    cache: &SliceCache,
    url: &str,
    range: Option<(ClientRangePlan, u64)>,
) -> ReadMode {
    let size = cache.config().slice_size;
    if !(128 * 1024..WINDOW_BYTES).contains(&size) || !size.is_power_of_two() {
        return ReadMode::Standard;
    }
    let Ok(url) = url::Url::parse(url) else {
        return ReadMode::Standard;
    };
    let Some((_, ext)) = url
        .path()
        .strip_prefix("/p/")
        .and_then(|path| path.rsplit_once('.'))
    else {
        return ReadMode::Standard;
    };
    if ext.eq_ignore_ascii_case("mp4") || ext.eq_ignore_ascii_case("m4v") {
        return ReadMode::Merged;
    }
    // Additional seekable OpenList video files only. Leave ordinary GETs,
    // small probes, playlists and other providers on their existing paths.
    if range.is_some_and(|(_, length)| length >= WINDOW_BYTES as u64)
        && ["webm", "mov", "avi", "flv", "wmv"]
            .iter()
            .any(|s| ext.eq_ignore_ascii_case(s))
    {
        return ReadMode::Merged;
    }
    // Only explicit MKV ranges that can be checked fully before commit.
    // Keep probes and short tails on single slices, but limit their fan-out.
    if ext.eq_ignore_ascii_case("mkv")
        && let Some((ClientRangePlan::Explicit { .. }, length)) = range
        && length <= RANGE_EAGER_ASSEMBLY_MAX_BYTES
    {
        return if length >= WINDOW_BYTES as u64 {
            ReadMode::Merged
        } else {
            ReadMode::ShortMkv
        };
    }
    ReadMode::Standard
}

// Keep the task attached to the response. Dropping the body during a seek
// cancels pending network reads and releases any unfilled slice locks.
struct Window {
    chunks: mpsc::Receiver<(FetchedSlice, bool)>,
    task: AbortOnDropHandle<anyhow::Result<Option<reqwest::Response>>>,
}

impl Window {
    async fn finish(self) -> Result<(), RangeAssemblyError> {
        let response = self
            .task
            .await
            .map_err(|e| RangeAssemblyError::Fetch(e.into()))?
            .map_err(RangeAssemblyError::Fetch)?;
        if let Some(response) = response {
            if upstream_client_error_should_pass_through(response.status()) {
                return Err(RangeAssemblyError::UpstreamRejected(Box::new(response)));
            }
            return Err(RangeAssemblyError::Fetch(anyhow::anyhow!(
                "Upstream returned {} while reading cached range",
                response.status()
            )));
        }
        Ok(())
    }
}

pub(super) async fn respond(
    cache: &SliceCache,
    context: ProxyRequestContext<'_>,
    initial: Initial,
    range_start: u64,
    range_end: u64,
    open_ended_seek: bool,
) -> anyhow::Result<Response> {
    let size = cache.config().slice_size as u64;
    let width = WINDOW_BYTES as u64 / size;
    let first_index = range_start / size;
    let last_index = range_end / size;
    // Keep probes, other formats, partial trailing slices and multi-window
    // requests on their normal path. A seek may start inside a slice.
    let stream_window = context.stream_window
        && !open_ended_seek
        && !matches!(initial, Initial::Probe(_))
        && last_index - first_index < width
        && range_end % size == size - 1
        && read_mode(cache, context.url, None) == ReadMode::Merged;
    let (first, total, version, start) = match initial {
        Initial::Cold => (None, None, None, first_index),
        Initial::Probe(first) => {
            let total = first.slice.total_size;
            let version = WindowVersion::from_headers(
                first.slice.etag.clone(),
                first.slice.last_modified.clone(),
            );
            (Some(first), Some(total), version, first_index + 1)
        }
        Initial::Seek {
            version,
            total_size,
        } => (None, Some(total_size), Some(version), first_index),
    };
    let cache = cache.clone();
    let url = Arc::<str>::from(context.url);
    let headers = Arc::new(context.provider_headers.clone());
    let control = context.request_control.cloned();
    let timeout = context.upstream_header_timeout;
    let concurrency = cache.config().range_fetch_concurrency.clamp(1, 2);
    // Preserve the old absolute boundaries for nearby paired seeks so
    // later windows overlap. Near a boundary, a very short opening window
    // forces another request almost immediately. Start a full one instead.
    let to_boundary = width - first_index % width;
    let align_to = if first.is_some()
        || (open_ended_seek
            && to_boundary >= (width / 2).max(2)
            && matches!(version, Some(WindowVersion::Paired { .. })))
    {
        0
    } else {
        first_index
    };
    let window_control = control.clone();
    let spawn = move |start, end, total, version: Option<WindowVersion>| {
        let (tx, chunks) = mpsc::channel(WINDOW_BYTES / cache.config().slice_size);
        let cache = cache.clone();
        let url = url.clone();
        let headers = headers.clone();
        let control = window_control.clone();
        let task = AbortOnDropHandle::new(tokio::spawn(async move {
            cache
                .fetch_window(
                    SliceFetchRequest {
                        url: &url,
                        provider_headers: &headers,
                        slice_index: start,
                        known_total_size: total,
                        request_control: control.as_ref(),
                        upstream_header_timeout: timeout,
                        bypass_on_non_partial: true,
                    },
                    end,
                    version,
                    Some(tx),
                )
                .await
        }));
        Window { chunks, task }
    };

    // Launch the first window before the caller starts polling the body.
    let end = (start + width - 1 - (start - align_to) % width).min(last_index);
    let mut window = spawn(start, end, total, version);
    let (first, covers_window) = if let Some(first) = first {
        (first, false)
    } else {
        // No follow-up request until the first complete slice passes all
        // normal validation. A denied seek must return the original status.
        let Some(first) = window.chunks.recv().await else {
            if let Some(response) = window.task.await?? {
                return stream_existing_response_with_status(response, CacheStatus::Bypass);
            }
            anyhow::bail!("Empty seek window");
        };
        first
    };
    let total = first.slice.total_size;
    let version =
        WindowVersion::from_headers(first.slice.etag.clone(), first.slice.last_modified.clone());
    let (_, range_end) = range_bounds_for_total(
        ClientRangePlan::Explicit {
            start: range_start,
            end: range_end,
        },
        total,
    )
    .map_err(proxy_error_from_client_range_error)?;
    let last_index = range_end / size;
    let length = range_end - range_start + 1;
    // A seek to EOF can have a short tail. Deliver its first validated
    // slice immediately, retaining the configured limit for the rest.
    let bounded = context.range_header.is_some() && length <= RANGE_EAGER_ASSEMBLY_MAX_BYTES;
    let eager = bounded && !open_ended_seek && !(stream_window && covers_window);
    let mut next = end + 1;
    let windows = std::iter::from_fn(move || {
        if next > last_index {
            return None;
        }
        let start = next;
        let end = (start + width - 1).min(last_index);
        next = end + 1;
        Some(spawn(start, end, Some(total), version.clone()))
    });
    let pending = VecDeque::from([window]);
    let mut builder = Response::builder()
        .header("Content-Length", length.to_string())
        .header("Accept-Ranges", "bytes")
        .header("X-Cache-Status", first.status.as_str());
    if context.range_header.is_some() {
        builder = builder.status(StatusCode::PARTIAL_CONTENT).header(
            "Content-Range",
            format_content_range(range_start, range_end, total),
        );
    }
    builder = apply_cached_slice_response_headers(builder, &first.slice);
    let first = crop_slice_for_range(
        &first.slice.data,
        first_index * size,
        range_start,
        range_end,
    )?;
    let state = (Some(first), pending, windows, first_index + 1);
    let chunks =
        futures::stream::try_unfold(state, move |(first, mut pending, mut windows, index)| {
            let control = control.clone();
            async move {
                loop {
                    check_stream_active(control.as_ref())
                        .map_err(|e| RangeAssemblyError::Fetch(e.into()))?;
                    pending.extend(windows.by_ref().take(concurrency - pending.len()));
                    if let Some(data) = first {
                        return Ok(Some((data, (None, pending, windows, index))));
                    }
                    let Some(window) = pending.front_mut() else {
                        return Ok(None);
                    };
                    if let Some((data, _)) = window.chunks.recv().await {
                        let data = crop_slice_for_range(
                            &data.slice.data,
                            index * size,
                            range_start,
                            range_end,
                        )
                        .map_err(|e| RangeAssemblyError::Fetch(e.into()))?;
                        return Ok(Some((data, (None, pending, windows, index + 1))));
                    }
                    if let Some(done) = pending.pop_front() {
                        done.finish().await?;
                    }
                }
            }
        });
    if eager {
        // As for ordinary short ranges, relay errors before committing a 206.
        let mut body = BytesMut::with_capacity(usize::try_from(length)?);
        futures::pin_mut!(chunks);
        loop {
            match chunks.try_next().await {
                Ok(Some(data)) => body.extend_from_slice(&data),
                Ok(None) => break,
                Err(RangeAssemblyError::Fetch(error)) => return Err(error),
                Err(RangeAssemblyError::UpstreamRejected(response)) => {
                    return stream_existing_response_with_status(*response, CacheStatus::Bypass);
                }
            }
        }
        ensure!(
            body.len() as u64 == length,
            "Incomplete assembled progressive range"
        );
        return Ok(builder.body(Body::from(body.freeze()))?);
    }
    let stream = chunks.map_err(|error| match error {
        RangeAssemblyError::Fetch(error) => io::Error::other(error),
        RangeAssemblyError::UpstreamRejected(response) => io::Error::other(format!(
            "Upstream returned {} while streaming",
            response.status()
        )),
    });
    Ok(builder.body(Body::from_stream(stream))?)
}
