//! Coalesce adjacent cache misses without changing the cache key, slice size,
//! TTL or single-flight locks that other readers and seeks use.

use anyhow::{Context as _, ensure};
use bytes::{Bytes, BytesMut};
use tokio::sync::{OwnedMutexGuard, mpsc};

use super::{
    SliceCache, SliceCacheBackend, SliceFetchRequest, SliceFetchResult, StoredEntry,
    aligned_request, apply_provider_headers, format_request_range, read_exact_slice_body,
    run_with_proxy_cancellation, send_with_redirect_validation_with_control_and_timeout,
    slice_cache_key, warn_upstream_slice_rejection,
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

    /// Send slices in playback order. A non-206 is returned separately to
    /// preserve the pre-commit upstream error behavior of short ranges.
    pub(in crate::slice_cache) async fn fetch_window(
        &self,
        mut fetch: SliceFetchRequest<'_>,
        last: u64,
        output: mpsc::Sender<Bytes>,
    ) -> anyhow::Result<Option<reqwest::Response>> {
        let resource = Self::meta_key(fetch.url, fetch.provider_headers);
        while fetch.slice_index <= last {
            let slots = self
                .reserve_misses(&resource, fetch.slice_index, last)
                .await;
            if slots.len() < 2 {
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
                    SliceFetchResult::Slice(slice) => output.try_send(slice.slice.data)?,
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
            let request = apply_provider_headers(
                self.client.get(fetch.url),
                fetch.url,
                fetch.provider_headers,
            )?
            .header(reqwest::header::RANGE, format_request_range(start, end));
            let response = send_with_redirect_validation_with_control_and_timeout(
                &self.client,
                request,
                &self.ssrf_guard,
                fetch.request_control,
                fetch.upstream_header_timeout,
            )
            .await
            .context("Merged slice fetch failed")?
            .response;
            if response.status() != reqwest::StatusCode::PARTIAL_CONTENT {
                warn_upstream_slice_rejection(&response, start_index, fetch.url);
                return Ok(Some(response));
            }
            // Take the snapshot before validating the headers. For chunked
            // responses a sibling may invalidate the resource while we wait
            // for the complete body, before the first slice is available.
            let validators = self.resource_validators(&resource);
            let (_, expected, meta) = self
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
                    let chunk = run_with_proxy_cancellation(
                        "merged slice body read",
                        fetch.request_control,
                        response
                            .as_mut()
                            .context("Incomplete merged response")?
                            .chunk(),
                    )
                    .await??
                    .context("Truncated merged response")?;
                    ensure!(
                        chunk.len() <= remaining - pending.len(),
                        "Oversized merged response"
                    );
                    pending.extend_from_slice(&chunk);
                }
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
                drop(guard);
                output.try_send(data)?;
            }
            self.put_resource_meta_by_key(resource.clone(), meta);
            fetch.slice_index = end_index + 1;
        }
        Ok(None)
    }
}
