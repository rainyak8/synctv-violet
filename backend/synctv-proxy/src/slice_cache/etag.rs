//! `ETag` consistency validation for cached resources, plus the `StoredEntry`
//! type used by cache backends.
//!
//! Mirrors nginx's slice filter `ETag` checking: the first slice's `ETag`
//! establishes the expected value; subsequent slices must match or the
//! entire resource is invalidated.

use std::time::{Duration, SystemTime};

use bytes::Bytes;

pub(super) fn strong_etag(value: &str) -> bool {
    value
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .is_some_and(|tag| tag.bytes().all(|b| b.is_ascii_graphic() && b != b'"'))
}

/// Some OpenList file origins send an unquoted 32-digit hex value alongside
/// an HTTP date. Compare both strings verbatim. This is not a strong ETag.
pub(super) fn paired_stamp(tag: &str, date: &str) -> bool {
    tag.len() == 32
        && tag.bytes().all(|byte| byte.is_ascii_hexdigit())
        && date.len() == 29
        && httpdate::parse_http_date(date).is_ok_and(|time| httpdate::fmt_http_date(time) == date)
}

/// Pin a window to the same validator used by normal slice reads. Some
/// OpenList providers send a Last-Modified timestamp but no ETag. Timestamps
/// can validate a complete range of a known size, never an If-Range retry.
#[derive(Clone)]
pub(super) enum WindowVersion {
    Etag(String),
    Modified(String),
    Paired { tag: String, date: String },
    Weak { tag: String, date: Option<String> },
    Unversioned,
}

impl WindowVersion {
    pub(super) fn from_headers(etag: Option<String>, modified: Option<String>) -> Option<Self> {
        match (etag, modified) {
            (Some(tag), Some(date)) if paired_stamp(&tag, &date) => {
                Some(Self::Paired { tag, date })
            }
            (Some(tag), date) if !strong_etag(&tag) => Some(Self::Weak { tag, date }),
            (Some(tag), _) => Some(Self::Etag(tag)),
            (None, Some(date)) if !date.trim().is_empty() => Some(Self::Modified(date)),
            (None, None) => Some(Self::Unversioned),
            _ => None,
        }
    }

    pub(super) fn reusable(&self) -> bool {
        match self {
            Self::Etag(tag) => strong_etag(tag),
            Self::Modified(_) => true,
            Self::Paired { .. } | Self::Weak { .. } | Self::Unversioned => false,
        }
    }

    pub(super) fn matches(&self, etag: Option<&str>, modified: Option<&str>) -> bool {
        match self {
            Self::Etag(tag) => etag == Some(tag),
            Self::Modified(date) => etag.is_none() && modified == Some(date),
            Self::Paired { tag, date } => etag == Some(tag) && modified == Some(date),
            Self::Weak { tag, date } => etag == Some(tag) && modified == date.as_deref(),
            Self::Unversioned => etag.is_none() && modified.is_none(),
        }
    }
}

/// Per-resource metadata stored alongside slice data to enable `ETag`
/// consistency checking across slices.
#[derive(Clone, Debug)]
pub struct CachedResourceMeta {
    /// Upstream HTTP status observed while validating this resource.
    ///
    /// Metadata learned from headers alone leaves this as `None`.
    pub status: Option<u16>,
    /// `ETag` returned by the upstream for this resource.
    pub etag: Option<String>,
    /// Last-Modified header returned by the upstream.
    pub last_modified: Option<String>,
    /// Total size of the resource as reported by upstream.
    pub total_size: Option<u64>,
    /// Whether upstream has proven byte-range support for this resource.
    /// `false` means unknown and must not suppress a later range probe.
    pub supports_ranges: bool,
    /// Content-Type of the resource.
    pub content_type: Option<String>,
    /// Content-Encoding of the resource.
    pub content_encoding: Option<String>,
    /// When this metadata was last validated against upstream.
    pub validated_at: SystemTime,
    /// When this metadata was last accessed. Used by `cleanup_stale_meta`
    /// to evict least-recently-accessed entries first.
    pub last_accessed: SystemTime,
}

impl CachedResourceMeta {
    pub(super) fn requires_fresh_range(&self) -> bool {
        self.last_modified.is_some() && self.etag.as_deref().is_some_and(|tag| !strong_etag(tag))
    }
}

/// Data stored in any cache backend. Uses `SystemTime` (not `Instant`) so that
/// entries can be serialized for file-based persistence.
#[derive(Clone, Debug)]
pub struct StoredEntry {
    /// The cached bytes.
    pub data: Bytes,
    /// When this entry was inserted into the cache.
    pub inserted_at: SystemTime,
    /// How long this entry is considered fresh.
    pub ttl: Duration,
    /// When this entry was last accessed (read).
    pub last_accessed: SystemTime,
}

impl StoredEntry {
    /// Create a new entry with the given data and TTL.
    /// Both `inserted_at` and `last_accessed` are set to `SystemTime::now()`.
    #[must_use]
    pub fn new(data: Bytes, ttl: Duration) -> Self {
        let now = SystemTime::now();
        Self {
            data,
            inserted_at: now,
            ttl,
            last_accessed: now,
        }
    }

    /// Returns `true` if the entry's TTL has elapsed.
    #[must_use]
    pub fn is_expired(&self) -> bool {
        self.is_expired_after(Duration::ZERO)
    }

    pub(super) fn is_expired_after(&self, grace: Duration) -> bool {
        self.age() > self.ttl.saturating_add(grace)
    }

    /// Returns true after the TTL and through the inclusive stale deadline.
    #[must_use]
    pub fn is_stale(&self, stale_max_age: Duration) -> bool {
        let age = self.age();
        age > self.ttl && age <= self.ttl.saturating_add(stale_max_age)
    }

    fn age(&self) -> Duration {
        self.inserted_at.elapsed().unwrap_or_default()
    }

    /// Returns the size of the stored data in bytes.
    #[must_use]
    pub const fn data_size(&self) -> u64 {
        self.data.len() as u64
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // CachedResourceMeta tests

    #[test]
    fn cached_resource_meta_has_last_modified_field() {
        let meta = CachedResourceMeta {
            status: Some(200),
            etag: Some("\"abc\"".to_string()),
            last_modified: Some("Tue, 01 Jan 2030 00:00:00 GMT".to_string()),
            total_size: Some(1024),
            supports_ranges: true,
            content_type: Some("video/mp4".to_string()),
            content_encoding: Some("deflate".to_string()),
            validated_at: SystemTime::now(),
            last_accessed: SystemTime::now(),
        };
        assert_eq!(
            meta.last_modified.as_deref(),
            Some("Tue, 01 Jan 2030 00:00:00 GMT")
        );
    }

    // StoredEntry tests

    #[test]
    fn new_entry_is_not_expired() {
        let entry = StoredEntry::new(Bytes::from("hello"), Duration::from_mins(1));
        assert!(!entry.is_expired());
    }

    #[test]
    fn expired_entry_is_detected() {
        let entry = StoredEntry {
            data: Bytes::from("data"),
            inserted_at: SystemTime::now() - Duration::from_mins(2),
            ttl: Duration::from_mins(1),
            last_accessed: SystemTime::now(),
        };
        assert!(entry.is_expired());
    }

    #[test]
    fn zero_ttl_entry_is_immediately_expired() {
        // A zero-TTL entry should be expired as soon as any time passes.
        let entry = StoredEntry {
            data: Bytes::from("x"),
            inserted_at: SystemTime::now() - Duration::from_nanos(1),
            ttl: Duration::ZERO,
            last_accessed: SystemTime::now(),
        };
        assert!(entry.is_expired());
    }

    #[test]
    fn stale_within_window() {
        // Entry expired 30s ago, stale window is 60s -> stale.
        let entry = StoredEntry {
            data: Bytes::from("data"),
            inserted_at: SystemTime::now() - Duration::from_secs(90),
            ttl: Duration::from_mins(1),
            last_accessed: SystemTime::now(),
        };
        assert!(entry.is_expired());
        assert!(entry.is_stale(Duration::from_mins(1)));
        assert!(entry.is_stale(Duration::MAX));
        assert!(!entry.is_expired_after(Duration::MAX));
    }

    #[test]
    fn stale_beyond_window() {
        // Entry expired 120s ago, stale window is 60s -> NOT stale (too old).
        let entry = StoredEntry {
            data: Bytes::from("data"),
            inserted_at: SystemTime::now() - Duration::from_mins(3),
            ttl: Duration::from_mins(1),
            last_accessed: SystemTime::now(),
        };
        assert!(entry.is_expired());
        assert!(!entry.is_stale(Duration::from_mins(1)));
    }

    #[test]
    fn fresh_entry_is_not_stale() {
        let entry = StoredEntry::new(Bytes::from("fresh"), Duration::from_mins(5));
        assert!(!entry.is_expired());
        assert!(!entry.is_stale(Duration::from_mins(1)));
    }

    #[test]
    fn data_size_matches_bytes_len() {
        let data = Bytes::from(vec![0u8; 1024]);
        let entry = StoredEntry::new(data, Duration::from_mins(1));
        assert_eq!(entry.data_size(), 1024);
    }

    #[test]
    fn data_size_empty() {
        let entry = StoredEntry::new(Bytes::new(), Duration::from_mins(1));
        assert_eq!(entry.data_size(), 0);
    }

    #[test]
    fn inserted_at_and_last_accessed_start_equal() {
        let entry = StoredEntry::new(Bytes::from("test"), Duration::from_secs(10));
        assert_eq!(entry.inserted_at, entry.last_accessed);
    }
}
