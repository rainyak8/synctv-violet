use super::*;

const FIRST_HALF: &str = "bytes=0-65535";
const SECOND_HALF: &str = "bytes=65536-131071";
const MODIFIED: &str = "Wed, 09 Jul 2025 12:34:56 GMT";

#[tokio::test]
async fn last_modified_to_etag_invalidates_old_slices_and_allows_a_clean_seek() {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let server = MockServer::start().await;
    let count = AtomicUsize::new(0);
    Mock::given(method("GET"))
        .respond_with(move |req: &Request| {
            let (lo, hi) = parse_range(req);
            let response = ResponseTemplate::new(206)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 2 * MIB))
                .insert_header("Last-Modified", MODIFIED);
            if count.fetch_add(1, Ordering::SeqCst) == 0 {
                response.set_body_bytes(vec![1; hi - lo + 1])
            } else {
                response
                    .insert_header("ETag", "\"v2\"")
                    .set_body_bytes(vec![2; hi - lo + 1])
            }
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/test.mp4");
    let headers = HashMap::new();
    let seek = "bytes=1048576-1572863";
    proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
        .await
        .unwrap();
    let transition = proxy_slice(&cache, Some(seek), &url, &headers).await;
    assert!(transition.is_err(), "never mix validators");
    assert_eq!(requests(&server).await.len(), 2, "no implicit retry");
    let fresh = proxy_slice(&cache, Some(seek), &url, &headers)
        .await
        .expect("the next seek must not be pinned to the old date");
    assert_eq!(fresh.headers()["etag"], "\"v2\"");
    assert_eq!(
        fresh.into_body().collect().await.unwrap().to_bytes(),
        vec![2; MIB / 2]
    );
    let first = proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
        .await
        .unwrap();
    assert_eq!(
        first.into_body().collect().await.unwrap().to_bytes(),
        &[2][..]
    );
    assert_eq!(
        requests(&server).await,
        [
            (0, BLOCK - 1),
            (0, BLOCK - 1),
            (MIB, MIB + MIB / 2 - 1),
            (MIB, MIB + MIB / 2 - 1),
        ]
    );
}

#[tokio::test]
async fn delayed_old_range_cannot_evict_a_new_etag_or_publish_old_bytes() {
    use tokio::io::AsyncWriteExt as _;
    use tokio::net::TcpListener;

    for (merged, send_headers) in [(true, false), (false, false), (true, true), (false, true)] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let cache = cache_for_listener(address);
        let url = format!("http://cdn.example.com:{}/p/video.mp4", address.port());
        let headers = HashMap::new();
        let (started, pending) = tokio::sync::oneshot::channel();
        let (release, resume) = tokio::sync::oneshot::channel();
        let width = if merged { 2 * BLOCK } else { BLOCK };
        let server = tokio::spawn(async move {
            let mut delayed = None;
            let mut started = Some(started);
            for (lo, len, new) in [
                (0, BLOCK, false),
                (MIB, width, false),
                (2 * MIB, 2 * BLOCK, true),
                (0, BLOCK, true),
            ] {
                let (mut connection, _) = listener.accept().await.unwrap();
                let request = read_test_http_request(&mut connection).await;
                let hi = lo + len - 1;
                assert!(String::from_utf8_lossy(&request).contains(&format!("bytes={lo}-{hi}")));
                let tag = if new { "ETag: \"v2\"\r\n" } else { "" };
                let mut reply = format!(
                    "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {lo}-{hi}/{}\r\nLast-Modified: {MODIFIED}\r\n{tag}Content-Length: {len}\r\nConnection: close\r\n\r\n",
                    3 * MIB
                ).into_bytes();
                reply.extend(std::iter::repeat_n(if new { 2 } else { 1 }, len));
                if lo == MIB {
                    // Delay either the headers or an incomplete first slice.
                    // Both the validation and the publication must be guarded.
                    if send_headers {
                        let tail = reply.split_off(reply.len() - len + 1);
                        connection.write_all(&reply).await.unwrap();
                        reply = tail;
                    }
                    delayed = Some((connection, reply));
                    started.take().unwrap().send(()).unwrap();
                } else {
                    connection.write_all(&reply).await.unwrap();
                }
            }
            resume.await.unwrap();
            let (mut connection, reply) = delayed.unwrap();
            // The reader is allowed to reject the old version on headers.
            let _ = connection.write_all(&reply).await;
        });
        tokio::time::timeout(Duration::from_secs(5), async {
            proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
                .await
                .unwrap();
            let seek = format!("bytes={MIB}-{}", MIB + width - 1);
            let old = proxy_slice(&cache, Some(&seek), &url, &headers);
            let refresh = async {
                pending.await.unwrap();
                let changed =
                    proxy_slice(&cache, Some("bytes=2097152-2359295"), &url, &headers).await;
                assert!(changed.is_err());
                let fresh = proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
                    .await
                    .unwrap();
                assert_eq!(fresh.headers()["etag"], "\"v2\"");
                release.send(()).unwrap();
            };
            let (old, ()) = tokio::join!(old, refresh);
            assert!(old.is_err());
            server.await.unwrap();
            assert_eq!(
                cache.backend().entry_count(),
                1,
                "merged={merged}, headers={send_headers}"
            );
            let fresh = proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
                .await
                .unwrap();
            assert_eq!(fresh.headers()["x-cache-status"], "HIT");
            assert_eq!(
                fresh.into_body().collect().await.unwrap().to_bytes(),
                &[2][..]
            );
        })
        .await
        .unwrap();
    }
}

#[tokio::test]
async fn head_upgrading_a_timestamp_to_a_tag_discards_untagged_slices() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(
            ResponseTemplate::new(206)
                .insert_header("Last-Modified", MODIFIED)
                .insert_header("Content-Range", format!("bytes 0-{}/{MIB}", BLOCK - 1))
                .set_body_bytes(vec![1; BLOCK]),
        )
        .mount(&server)
        .await;
    Mock::given(method("HEAD"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v2\"")
                .insert_header("Last-Modified", MODIFIED)
                .insert_header("Content-Length", MIB.to_string()),
        )
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(
        SliceCacheConfig {
            segment_ttl: Duration::ZERO,
            ..config()
        },
        &server,
    );
    let url = mock_public_url(&server, "/p/test.mp4");
    let headers = HashMap::new();
    proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
        .await
        .unwrap();
    assert_eq!(cache.backend().entry_count(), 1);
    let head = proxy_head_slice_enabled_with_control(&cache, true, None, &url, &headers, None)
        .await
        .unwrap();
    assert_eq!(head.headers()["etag"], "\"v2\"");
    assert_eq!(cache.backend().entry_count(), 0);
}

#[tokio::test]
async fn a_200_instead_of_a_range_is_not_saved_as_prefetched_data() {
    let server = MockServer::start().await;
    let (sent, mut observed) = tokio::sync::mpsc::unbounded_channel();
    Mock::given(method("GET"))
        .respond_with(move |req: &Request| {
            let (lo, hi) = parse_range(req);
            if lo == 0 {
                ResponseTemplate::new(206)
                    .insert_header("Content-Range", format!("bytes {lo}-{hi}/{MIB}"))
                    .insert_header("ETag", "\"v1\"")
                    .set_body_bytes(vec![1; hi - lo + 1])
            } else {
                let _ = sent.send((lo, hi));
                ResponseTemplate::new(200).set_body_bytes(vec![2; MIB])
            }
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/test.mp4");
    let headers = HashMap::new();
    for range in [FIRST_HALF, SECOND_HALF] {
        proxy_slice(&cache, Some(range), &url, &headers)
            .await
            .unwrap();
    }
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(3), observed.recv())
            .await
            .unwrap(),
        Some((BLOCK, 3 * BLOCK - 1))
    );
    let foreground = proxy_slice(&cache, Some("bytes=131072-196607"), &url, &headers)
        .await
        .unwrap();
    assert_eq!(foreground.status(), StatusCode::OK);
    assert_eq!(foreground.headers()["x-cache-status"], "BYPASS");
    assert!(!foreground.headers().contains_key("content-range"));
    assert_eq!(
        foreground.into_body().collect().await.unwrap().to_bytes(),
        vec![2; MIB]
    );
    assert_eq!(requests(&server).await.len(), 3);
    assert_eq!(cache.backend().entry_count(), 1);
}

#[tokio::test]
async fn last_modified_without_etag_allows_prefetch_and_checked_seeks() {
    for outcome in ["stable", "missing", "changed", "resized"] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(move |req: &Request| {
                let (lo, hi) = parse_range(req);
                // A date does not authorize a resumed If-Range read.
                assert!(!req.headers.contains_key("if-range"));
                let at_seek = lo == MIB;
                let size = 2 * MIB + usize::from(at_seek && outcome == "resized");
                let response = ResponseTemplate::new(206)
                    .insert_header("Content-Range", format!("bytes {lo}-{hi}/{size}"))
                    .set_body_bytes(vec![0x55; hi - lo + 1]);
                match (at_seek, outcome) {
                    (true, "missing") => response,
                    (true, "changed") => {
                        response.insert_header("Last-Modified", "Wed, 09 Jul 2025 12:34:57 GMT")
                    }
                    _ => response.insert_header("Last-Modified", MODIFIED),
                }
            })
            .mount(&server)
            .await;
        let url = mock_public_url(&server, "/p/folder/video.mp4?sign=example");
        let cache = slice_cache_for_mock(config(), &server);
        let headers = HashMap::new();
        for range in [FIRST_HALF, SECOND_HALF] {
            proxy_slice(&cache, Some(range), &url, &headers)
                .await
                .unwrap();
        }
        tokio::time::timeout(Duration::from_secs(3), async {
            while cache.backend().entry_count() < 3 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        let result = proxy_slice(&cache, Some("bytes=1048576-1572863"), &url, &headers).await;
        if outcome == "stable" {
            let response = result.unwrap();
            assert_eq!(response.headers()["last-modified"], MODIFIED);
            assert_eq!(
                response.into_body().collect().await.unwrap().to_bytes(),
                vec![0x55; MIB / 2]
            );
        } else {
            assert!(result.is_err(), "{outcome}");
            assert_eq!(cache.backend().entry_count(), 0, "{outcome}");
            assert!(
                cache.get_resource_meta(&url, &headers).is_none(),
                "{outcome}"
            );
        }
        assert_eq!(
            requests(&server).await,
            vec![
                (0, BLOCK - 1),
                (BLOCK, 3 * BLOCK - 1),
                (MIB, MIB + MIB / 2 - 1)
            ]
        );
    }
}

#[tokio::test]
async fn sequential_64k_reads_coalesce_without_duplicate_origin_bytes() {
    let total = 4 * MIB;
    let (server, cache, url, data) = origin(total).await;
    let headers = HashMap::new();
    let read_all = async |source: &str| {
        for start in (0..total).step_by(BLOCK / 2) {
            let end = start + BLOCK / 2;
            let range = format!("bytes={start}-{}", end - 1);
            let response = proxy_slice(&cache, Some(&range), source, &headers)
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
            assert_eq!(
                response.into_body().collect().await.unwrap().to_bytes(),
                &data[start..end]
            );
            // Give cache workers a chance to dispatch, just as a network
            // round trip would between two client requests.
            tokio::task::yield_now().await;
        }
    };
    read_all(&url).await;
    let ranges = requests(&server).await;
    let mut next = 0;
    for &(start, end) in &ranges {
        assert_eq!(start, next);
        assert!(end - start < MIB);
        next = end + 1;
    }
    assert_eq!(next, total);
    // Same origin, content and 128 KiB cache, without OpenList read-ahead.
    read_all(&mock_public_url(&server, "/other/video.mp4")).await;
    let baseline = requests(&server).await.len() - ranges.len();
    assert_eq!(baseline, total / BLOCK);
    assert!(ranges.len() <= baseline / 2, "{ranges:?}");
    eprintln!(
        "4 MiB as 64 consecutive 64 KiB reads: {baseline} origin requests vs {}",
        ranges.len()
    );
}

#[tokio::test]
async fn weak_etag_and_denied_reads_never_populate_the_next_slices() {
    for weak in [false, true] {
        let server = MockServer::start().await;
        let (sent, mut observed) = tokio::sync::mpsc::unbounded_channel();
        Mock::given(method("GET"))
            .respond_with(move |req: &Request| {
                let (lo, hi) = parse_range(req);
                if lo > 0 {
                    let _ = sent.send((lo, hi));
                    return ResponseTemplate::new(403);
                }
                ResponseTemplate::new(206)
                    .insert_header("Content-Range", format!("bytes {lo}-{hi}/{MIB}"))
                    .insert_header("ETag", if weak { "W/\"v1\"" } else { "\"v1\"" })
                    .set_body_bytes(vec![0; hi - lo + 1])
            })
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(config(), &server);
        let url = mock_public_url(&server, "/p/test.m4v");
        let headers = HashMap::new();
        for range in [FIRST_HALF, SECOND_HALF] {
            proxy_slice(&cache, Some(range), &url, &headers)
                .await
                .unwrap();
        }
        if !weak {
            let fill = tokio::time::timeout(Duration::from_secs(2), observed.recv())
                .await
                .unwrap();
            assert_eq!(fill, Some((BLOCK, 3 * BLOCK - 1)));
        }
        let response = proxy_slice(&cache, Some("bytes=131072-196607"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        assert_eq!(observed.recv().await, Some((BLOCK, 2 * BLOCK - 1)));
        assert_eq!(requests(&server).await.len(), if weak { 2 } else { 3 });
        assert_eq!(cache.backend().entry_count(), 1);
    }
}

#[tokio::test]
async fn bounded_seek_checks_version_and_rejections_before_commit() {
    for denied in [false, true] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(move |req: &Request| {
                let (lo, hi) = parse_range(req);
                if lo >= 2 * MIB && denied {
                    return ResponseTemplate::new(429);
                }
                ResponseTemplate::new(206)
                    .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 4 * MIB))
                    .insert_header(
                        "ETag",
                        if lo >= 2 * MIB {
                            "\"changed\""
                        } else {
                            "\"v1\""
                        },
                    )
                    .set_body_bytes(vec![0; hi - lo + 1])
            })
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(config(), &server);
        let url = mock_public_url(&server, "/p/test.mp4");
        let headers = HashMap::new();
        proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
            .await
            .unwrap();
        let result = proxy_slice(&cache, Some("bytes=1048576-3145727"), &url, &headers).await;
        if denied {
            assert_eq!(result.unwrap().status(), StatusCode::TOO_MANY_REQUESTS);
        } else {
            assert!(result.is_err());
            assert_eq!(cache.backend().entry_count(), 0);
        }
        assert_eq!(
            requests(&server).await,
            vec![(0, BLOCK - 1), (MIB, 2 * MIB - 1), (2 * MIB, 3 * MIB - 1)]
        );
    }
}

#[tokio::test]
async fn bounded_seek_merges_probe_and_retains_full_resource_extent() {
    let (server, cache, url, data) = origin(4 * MIB + 13).await;
    let headers = HashMap::new();
    proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
        .await
        .unwrap();
    let start = 2 * MIB + 37;
    let end = start + 4 * BLOCK - 1;
    let range = format!("bytes={start}-{end}");
    for status in ["MISS", "HIT"] {
        let response = proxy_slice(&cache, Some(&range), &url, &headers)
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(response.headers()["x-cache-status"], status);
        assert_eq!(
            response.headers()["content-range"],
            format!("bytes {start}-{end}/{}", data.len())
        );
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            &data[start..=end]
        );
    }
    assert_eq!(
        requests(&server).await,
        vec![(0, BLOCK - 1), (2 * MIB, 2 * MIB + 5 * BLOCK - 1)]
    );
}

#[tokio::test]
async fn adjacent_small_requests_share_next_fill_and_cancel_unread_tail() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (started, ready) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let mut started = Some(started);
        for (lo, hi) in [(0, BLOCK - 1), (BLOCK, 3 * BLOCK - 1)] {
            let (mut connection, _) = listener.accept().await.unwrap();
            let request = read_test_http_request(&mut connection).await;
            assert!(String::from_utf8_lossy(&request).contains(&format!("bytes={lo}-{hi}")));
            connection.write_all(format!(
                "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {lo}-{hi}/{MIB}\r\nETag: \"v1\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                hi-lo+1,
            ).as_bytes()).await.unwrap();
            connection
                .write_all(&vec![if lo == 0 { 1 } else { 2 }; BLOCK])
                .await
                .unwrap();
            if lo > 0 {
                started.take().unwrap().send(()).unwrap();
                let mut byte = [0];
                tokio::select! {
                    _ = listener.accept() => panic!("duplicate fetch while prefetch is active"),
                    closed = connection.read(&mut byte) => assert!(!matches!(closed, Ok(n) if n > 0)),
                }
            }
        }
    });
    let cache = cache_for_listener_with_config(
        address,
        SliceCacheConfig {
            range_fetch_concurrency: 1,
            ..config()
        },
    );
    let url = format!("http://cdn.example.com:{}/p/video.mp4", address.port());
    let control = synctv_common::ExecutionControl::default();
    let headers = HashMap::new();
    tokio::time::timeout(Duration::from_secs(4), async {
        for range in [FIRST_HALF, SECOND_HALF] {
            let response = proxy_slice_with_control_and_timeout(
                &cache,
                Some(range),
                &url,
                &headers,
                Some(&control),
                None,
            )
            .await
            .unwrap();
            assert_eq!(
                response.into_body().collect().await.unwrap().to_bytes(),
                vec![1; BLOCK / 2]
            );
        }
        ready.await.unwrap();
        // The awaited first 128 KiB must be reusable before the remainder
        // arrives. A second independent request must not wait for the tail.
        let response = proxy_slice(&cache, Some("bytes=131072-196607"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(response.headers()["x-cache-status"], "HIT");
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            vec![2; BLOCK / 2]
        );
        control.cancel();
        server.await.unwrap();
        cache.cleanup_stale_locks();
        assert_eq!(cache.lock_count(), 0);
        assert_eq!(cache.backend().entry_count(), 2);
    })
    .await
    .expect("prefetch must be cancellable and release full slices immediately");
}

#[tokio::test]
async fn no_speculation_for_probes_unrelated_sources_or_different_scopes() {
    let (server, cache, url, _) = origin(2 * MIB).await;
    let headers = HashMap::new();
    let other = HashMap::from([("X-Source".to_owned(), "other".to_owned())]);
    let unrelated = mock_public_url(&server, "/other/video.mp4");
    let mkv = mock_public_url(&server, "/p/video.mkv");
    for (source, range, scope) in [
        (&url, "bytes=0-0", &headers),
        (&url, FIRST_HALF, &headers),
        (&url, FIRST_HALF, &headers),
        (&url, SECOND_HALF, &other),
        (&url, "bytes=262144-327679", &headers),
        (&unrelated, FIRST_HALF, &headers),
        (&unrelated, SECOND_HALF, &headers),
        (&mkv, FIRST_HALF, &headers),
        (&mkv, SECOND_HALF, &headers),
    ] {
        proxy_slice(&cache, Some(range), source, scope)
            .await
            .unwrap();
    }
    tokio::task::yield_now().await;
    let ranges = requests(&server).await;
    assert_eq!(ranges.len(), 5);
    assert!(ranges.iter().all(|(lo, hi)| hi - lo + 1 == BLOCK));
}

#[tokio::test]
async fn consecutive_small_reads_stop_speculation_at_eof() {
    let (server, cache, url, data) = origin(3 * BLOCK - 1).await;
    let headers = HashMap::new();
    for range in [FIRST_HALF, SECOND_HALF] {
        proxy_slice(&cache, Some(range), &url, &headers)
            .await
            .unwrap();
    }
    tokio::time::timeout(Duration::from_secs(3), async {
        while cache.backend().entry_count() < 3 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let tail = proxy_slice(&cache, Some("bytes=131072-"), &url, &headers)
        .await
        .unwrap();
    assert_eq!(tail.headers()["x-cache-status"], "HIT");
    assert_eq!(
        tail.into_body().collect().await.unwrap().to_bytes(),
        &data[BLOCK..]
    );
    assert_eq!(
        requests(&server).await,
        vec![(0, BLOCK - 1), (BLOCK, 3 * BLOCK - 1)]
    );
}
