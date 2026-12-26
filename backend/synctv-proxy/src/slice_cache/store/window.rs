//! Coalesce adjacent cache misses without changing the cache key, slice size,
//! TTL or single-flight locks that other readers and seeks use.

use crate::slice_cache::etag::{WindowVersion, strong_etag};
use anyhow::{Context as _, ensure};
use bytes::BytesMut;
use tokio::sync::{OwnedMutexGuard, mpsc};

use super::{
    CacheStatus, FetchedSlice, SLICE_IDLE_TIMEOUT, SliceCache, SliceCacheBackend,
    SliceFetchRequest, SliceFetchResult, StoredEntry, aligned_request, apply_provider_headers,
    format_request_range, next_slice_chunk, read_exact_slice_body, run_with_proxy_cancellation,
    send_with_redirect_validation_with_control_and_timeout, slice_cache_key,
    warn_upstream_slice_rejection,
};

impl SliceCache {
    /// Stop at a hit (even a stale one) or an in-flight read. Never wait on a
    /// second lock while holding others. The regular path handles both cases.
    async fn reserve_misses(
        &self,
        resource: &str,
        first: u64,
        last: u64,
    ) -> Vec<(String, OwnedMutexGuard<()>)> {
        let mut slots = Vec::new();
        for index in first..=last {
            let key = slice_cache_key(resource, index);
            let Ok(guard) = self.key_lock(key.clone()).try_lock_owned() else {
                break;
            };
            if self.backend.get(&key).await.is_some() {
                break;
            }
            slots.push((key, guard));
        }
        slots
    }

    async fn window_request(
        &self,
        fetch: &SliceFetchRequest<'_>,
        start: u64,
        end: u64,
        if_range: Option<&str>,
    ) -> anyhow::Result<reqwest::Response> {
        let mut request = apply_provider_headers(
            self.client.get(fetch.url),
            fetch.url,
            fetch.provider_headers,
        )?
        .header(reqwest::header::RANGE, format_request_range(start, end));
        let mut timeout = fetch.upstream_header_timeout;
        if let Some(etag) = if_range {
            request = request.header(reqwest::header::IF_RANGE, etag);
            timeout = Some(timeout.map_or(SLICE_IDLE_TIMEOUT, |t| t.min(SLICE_IDLE_TIMEOUT)));
        }
        Ok(send_with_redirect_validation_with_control_and_timeout(
            &self.client,
            request,
            &self.ssrf_guard,
            fetch.request_control,
            timeout,
        )
        .await
        .context("Merged slice fetch failed")?
        .response)
    }

    /// Send slices in playback order. A non-206 is returned separately to
    /// preserve the pre-commit upstream error behavior of short ranges.
    pub(in crate::slice_cache) async fn fetch_window(
        &self,
        mut fetch: SliceFetchRequest<'_>,
        last: u64,
        version: Option<&WindowVersion>,
        output: Option<mpsc::Sender<FetchedSlice>>,
    ) -> anyhow::Result<Option<reqwest::Response>> {
        let resource = Self::meta_key(fetch.url, fetch.provider_headers);
        let meta_lock = self.resource_meta_lock(&resource);
        let acquire = || {
            run_with_proxy_cancellation(
                "window metadata lock",
                fetch.request_control,
                meta_lock.lock(),
            )
        };
        // A speculative fill never waits on occupied slots, revalidates
        // old entries or retries. Its maximum cost is one upstream GET.
        let speculative = output.is_none();
        let mut resume_tag = match version {
            Some(WindowVersion::Etag(tag)) if !speculative && strong_etag(tag) => {
                Some(tag.as_str())
            }
            _ => None,
        };
        while fetch.slice_index <= last {
            let slots = self
                .reserve_misses(&resource, fetch.slice_index, last)
                .await;
            if slots.len() < 2 {
                if speculative {
                    return Ok(None);
                }
                drop(slots);
                match self
                    .get_or_fetch_slice_or_bypass_with_control(
                        fetch.url,
                        fetch.provider_headers,
                        fetch.slice_index,
                        fetch.known_total_size,
                        fetch.request_control,
                        fetch.upstream_header_timeout,
                    )
                    .await?
                {
                    SliceFetchResult::Slice(slice) => {
                        ensure!(
                            version.is_none_or(|v| v.matches(
                                slice.slice.etag.as_deref(),
                                slice.slice.last_modified.as_deref()
                            )),
                            "ETag or Last-Modified mismatch while reading cached window"
                        );
                        if let Some(output) = &output {
                            output.try_send(slice)?;
                        }
                    }
                    SliceFetchResult::Bypass(response) => return Ok(Some(response)),
                }
                fetch.slice_index += 1;
                continue;
            }

            let start_index = fetch.slice_index;
            let end_index = start_index + slots.len() as u64 - 1;
            let size = self.config.slice_size;
            let start = aligned_request(start_index, size as u64)
                .context("Invalid window start")?
                .0;
            let end = aligned_request(end_index, size as u64)
                .context("Invalid window end")?
                .1;
            let response = self.window_request(&fetch, start, end, None).await?;
            if response.status() != reqwest::StatusCode::PARTIAL_CONTENT {
                warn_upstream_slice_rejection(&response, start_index, fetch.url);
                return Ok(Some(response));
            }
            // Take the snapshot before validating the headers. For chunked
            // responses a sibling may invalidate the resource while we wait
            // for the complete body, before the first slice is available.
            let metadata_guard = acquire().await?;
            let validators = self.resource_validators(&resource);
            // A late response for the old entity must not invalidate a
            // replacement already accepted by another seek or by HEAD.
            if let Some(version) = version
                && !validators
                    .as_ref()
                    .is_some_and(|(tag, date)| version.matches(tag.as_deref(), date.as_deref()))
            {
                if speculative {
                    return Ok(None);
                }
                anyhow::bail!("Resource changed while awaiting merged range");
            }
            let (total, expected, meta) = self
                .validate_slice_response(
                    &response,
                    &resource,
                    start_index,
                    fetch.known_total_size,
                    start,
                    size.checked_mul(slots.len())
                        .context("Window width overflow")?,
                )
                .await?;

            // A sibling or a HEAD may have replaced the cached validators
            // while this read waited. Also compare with the playback request.
            ensure!(
                version
                    .is_none_or(|v| v.matches(meta.etag.as_deref(), meta.last_modified.as_deref())),
                "ETag or Last-Modified mismatch while reading merged window"
            );
            drop(metadata_guard);
            // No declared length: require EOF and exact length before publishing.
            // With HTTP framing, emit each completed slice immediately and
            // discard only the unfinished tail on a seek or a connection error.
            let mut pending = BytesMut::new();
            let mut response = if response.content_length().is_some() {
                Some(response)
            } else {
                pending.extend_from_slice(
                    &read_exact_slice_body(response, expected, fetch.request_control).await?,
                );
                None
            };
            let mut remaining = expected;
            for (key, guard) in slots {
                let length = remaining.min(size);
                while pending.len() < length {
                    let read = run_with_proxy_cancellation(
                        "merged slice body read",
                        fetch.request_control,
                        next_slice_chunk(response.as_mut().context("Incomplete merged response")?),
                    )
                    .await?;
                    let failure = match read {
                        Ok(Some(chunk)) => {
                            ensure!(
                                chunk.len() <= remaining - pending.len(),
                                "Oversized merged response"
                            );
                            pending.extend_from_slice(&chunk);
                            continue;
                        }
                        Ok(None) => anyhow::anyhow!("Truncated merged response"),
                        Err(error) => error.into(),
                    };

                    // One attempt per window. Keep locks, drop the partial
                    // slice and re-read from its boundary. Never splice on
                    // size, weak ETags or timestamps alone.
                    let etag = resume_tag
                        .take()
                        .filter(|tag| meta.etag.as_deref() == Some(*tag))
                        .ok_or(failure)?;
                    drop(response.take());
                    ensure!(
                        self.resource_validators(&resource) == validators,
                        "Resource changed before resuming merged read"
                    );
                    let committed = expected - remaining;
                    let restart = start + committed as u64;
                    let index = start_index + (committed / size) as u64;
                    let retry = self
                        .window_request(&fetch, restart, end, Some(etag))
                        .await?;
                    let retry_guard = acquire().await?;
                    // 200 can be an If-Range miss. Check a 206's validator
                    // before its extent, since the new file may differ in
                    // size too. Never evict a newer generation seen meanwhile.
                    if retry.status() == reqwest::StatusCode::OK
                        || (retry.status() == reqwest::StatusCode::PARTIAL_CONTENT
                            && retry
                                .headers()
                                .get(reqwest::header::ETAG)
                                .and_then(|value| value.to_str().ok())
                                != Some(etag))
                    {
                        drop(retry);
                        if self.resource_validators(&resource) == validators {
                            self.invalidate_resource(&resource).await;
                        }
                        anyhow::bail!(
                            "If-Range rejected or ETag mismatch while resuming merged read"
                        );
                    }
                    if retry.status() != reqwest::StatusCode::PARTIAL_CONTENT {
                        warn_upstream_slice_rejection(&retry, index, fetch.url);
                        return Ok(Some(retry));
                    }
                    ensure!(
                        self.resource_validators(&resource) == validators,
                        "Resource changed while awaiting merged range retry"
                    );
                    let (_, count, recovered) = self
                        .validate_slice_response(
                            &retry,
                            &resource,
                            index,
                            fetch.known_total_size,
                            restart,
                            remaining,
                        )
                        .await?;
                    ensure!(
                        recovered.etag.as_deref() == Some(etag)
                            && recovered.content_encoding == meta.content_encoding
                            && count == remaining,
                        "Resource changed while resuming merged read"
                    );
                    drop(retry_guard);
                    pending.clear();
                    pending.extend_from_slice(
                        &read_exact_slice_body(retry, remaining, fetch.request_control).await?,
                    );
                }
                // Serialize publication with validator invalidation. Other
                // windows can still fetch and decode their bodies in parallel.
                let _commit = acquire().await?;
                ensure!(
                    self.resource_validators(&resource) == validators,
                    "Resource changed during merged read"
                );
                let data = pending.split_to(length).freeze();
                remaining -= length;
                self.backend
                    .put(
                        &key,
                        StoredEntry::new(data.clone(), self.config.segment_ttl),
                    )
                    .await?;
                if self.resource_validators(&resource) != validators {
                    // Disk cache writes can yield while another window
                    // invalidates the old resource. We still own this key.
                    self.backend.remove(&key).await;
                    anyhow::bail!("Resource changed while storing merged slice");
                }
                if remaining == 0 {
                    self.put_resource_meta_by_key(resource.clone(), meta.clone());
                }
                drop(guard);
                if let Some(output) = &output {
                    output.try_send(Self::fetched_slice_from_meta(
                        total,
                        Some(&meta),
                        data,
                        CacheStatus::Miss,
                    ))?;
                }
            }
            if speculative {
                return Ok(None);
            }
            fetch.slice_index = end_index + 1;
        }
        Ok(None)
    }
}
