//! Sequential small Range requests from native video players.
//! Hints contain only positions and handles, indexed by the same URL and
//! provider-header hash as the slices. Losing a hint only costs a cache miss.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::Semaphore;
use tokio::task::AbortHandle;

use super::{SliceCache, SliceFetchRequest};
use crate::slice_cache::etag::WindowVersion;

const MAX_WINDOW: u64 = 1024 * 1024;
const FILL_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Default)]
struct Cursor {
    next_byte: u64,
    consecutive_bytes: u64,
    reserved_until: u64,
    active: Vec<AbortHandle>,
}

#[derive(Clone)]
pub(super) struct ReadAhead {
    cursors: moka::sync::Cache<String, Arc<Mutex<Cursor>>>,
    slots: Arc<Semaphore>,
}

impl Default for ReadAhead {
    fn default() -> Self {
        Self {
            cursors: moka::sync::Cache::builder()
                .max_capacity(256)
                .time_to_idle(Duration::from_secs(10))
                .build(),
            slots: Arc::new(Semaphore::new(8)),
        }
    }
}

impl ReadAhead {
    pub(super) fn forget(&self, resource: &str) {
        self.cursors.invalidate(resource);
    }

    pub(super) fn clear(&self) {
        for (_, cursor) in &self.cursors {
            if let Ok(mut cursor) = cursor.lock() {
                for job in cursor.active.drain(..) {
                    job.abort();
                }
            }
        }
        self.cursors.invalidate_all();
    }
}

impl SliceCache {
    pub(in crate::slice_cache) fn read_ahead(
        &self,
        fetch: &SliceFetchRequest<'_>,
        start: u64,
        end: u64,
        version: WindowVersion,
    ) {
        let Some(total) = fetch.known_total_size else {
            return;
        };
        let size = self.config.slice_size as u64;
        let resource = Self::meta_key(fetch.url, fetch.provider_headers);
        let cursor = self.read_ahead.cursors.get_with(resource, Default::default);
        let Ok(mut cursor) = cursor.try_lock() else {
            return;
        };
        cursor.active.retain(|job| !job.is_finished());

        // One small probe or a repeated request is not a playback signal.
        // A jump resets the budget. The next caller still uses normal locks.
        if cursor.next_byte == end + 1 {
            return;
        }
        let consecutive = cursor.next_byte == start && cursor.consecutive_bytes > 0;
        if !consecutive {
            cursor.consecutive_bytes = 0;
            cursor.reserved_until = fetch.slice_index;
        }
        cursor.next_byte = end + 1;
        cursor.consecutive_bytes = (cursor.consecutive_bytes + (end + 1 - start)).min(MAX_WINDOW);
        let width = (cursor.consecutive_bytes * 2).min(MAX_WINDOW) / size;
        if !consecutive
            || width < 2
            || cursor.active.len() >= self.config.range_fetch_concurrency.min(2)
            || cursor.reserved_until.saturating_sub(fetch.slice_index) > width / 2
        {
            return;
        }

        // Start the next read once playback consumes half of the previous
        // window. There is no work queue and no chaining from the worker.
        let first = cursor.reserved_until.max(fetch.slice_index);
        let stop = (first + width).min(total.div_ceil(size));
        if stop < first + 2 {
            return;
        }
        let Ok(slot) = self.read_ahead.slots.clone().try_acquire_owned() else {
            return;
        };
        let cache = self.clone();
        let control = fetch.request_control.cloned();
        let url = fetch.url.to_owned();
        let headers = fetch.provider_headers.clone();
        let upstream_header_timeout = fetch.upstream_header_timeout;
        let job = tokio::spawn(async move {
            let _slot = slot;
            let budget = control
                .as_ref()
                .and_then(synctv_common::ExecutionControl::remaining_timeout)
                .unwrap_or(FILL_TIMEOUT)
                .min(FILL_TIMEOUT);
            let fill = cache.fetch_window(
                SliceFetchRequest {
                    url: &url,
                    provider_headers: &headers,
                    slice_index: first,
                    known_total_size: Some(total),
                    request_control: control.as_ref(),
                    upstream_header_timeout,
                    bypass_on_non_partial: true,
                },
                stop - 1,
                Some(&version),
                None,
            );
            // Any failed or abandoned fill releases its reservations. The
            // next foreground request can retry through the regular path.
            let _ = tokio::time::timeout(budget, fill).await;
        });
        cursor.active.push(job.abort_handle());
        cursor.reserved_until = stop;
    }
}
