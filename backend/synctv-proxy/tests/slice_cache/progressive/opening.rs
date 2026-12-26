use super::*;

const BARE: &str = "0123456789abcdef0123456789abcdef";
const DATE: &str = "Wed, 09 Jul 2025 12:34:56 GMT";

#[tokio::test]
async fn unversioned_first_window_cannot_be_combined_with_a_new_origin_stamp() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let server = MockServer::start().await;
    let first = AtomicBool::new(true);
    Mock::given(method("GET"))
        .respond_with(move |req: &Request| {
            let (lo, hi) = parse_range(req);
            let response = ResponseTemplate::new(206)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 2 * MIB));
            if first.swap(false, Ordering::SeqCst) {
                return response.set_body_bytes(vec![1; hi - lo + 1]);
            }
            response
                .insert_header("ETag", BARE)
                .insert_header("Last-Modified", DATE)
                .set_body_bytes(vec![2; hi - lo + 1])
                .set_delay(Duration::from_millis(30))
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/file.mp4");
    let headers = HashMap::new();
    let mixed = proxy_slice(&cache, Some("bytes=0-2097151"), &url, &headers).await;
    assert!(
        mixed.is_err(),
        "an untagged window cannot acquire a later tag"
    );
    assert_eq!(cache.backend().entry_count(), 0);
    let fresh = proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
        .await
        .unwrap();
    assert_eq!(fresh.headers()["x-cache-status"], "MISS");
    assert_eq!(
        fresh.into_body().collect().await.unwrap().to_bytes(),
        &[2][..]
    );
}

#[tokio::test]
async fn a_new_head_extent_or_timestamp_cannot_relabel_old_unquoted_slices() {
    for (length, date) in [(MIB + 1, DATE), (MIB, "Wed, 09 Jul 2025 12:34:59 GMT")] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(
                ResponseTemplate::new(206)
                    .insert_header("ETag", BARE)
                    .insert_header("Last-Modified", DATE)
                    .insert_header("Content-Range", format!("bytes 0-{}/{MIB}", BLOCK - 1))
                    .set_body_bytes(vec![7; BLOCK]),
            )
            .mount(&server)
            .await;
        Mock::given(method("HEAD"))
            .respond_with(
                ResponseTemplate::new(200)
                    .insert_header("ETag", BARE)
                    .insert_header("Last-Modified", date)
                    .insert_header("Content-Length", length.to_string()),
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
        let url = mock_public_url(&server, "/p/file.mp4");
        let headers = HashMap::new();
        proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(cache.backend().entry_count(), 1);
        proxy_head_slice_enabled_with_control(&cache, true, None, &url, &headers, None)
            .await
            .unwrap();
        assert_eq!(cache.backend().entry_count(), 0);
    }
}

#[tokio::test]
async fn an_expired_paired_stamp_requires_an_actual_range_instead_of_a_conditional_hit() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(|req: &Request| {
            if req.headers.contains_key("if-none-match")
                || req.headers.contains_key("if-modified-since")
            {
                return ResponseTemplate::new(304);
            }
            ResponseTemplate::new(206)
                .insert_header("ETag", BARE)
                .insert_header("Last-Modified", DATE)
                .insert_header("Content-Range", format!("bytes 0-{}/{MIB}", BLOCK - 1))
                .set_body_bytes(vec![7; BLOCK])
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(
        SliceCacheConfig {
            segment_ttl: Duration::ZERO,
            stale_while_revalidate: true,
            ..config()
        },
        &server,
    );
    let url = mock_public_url(&server, "/p/file.mp4");
    let headers = HashMap::new();
    for status in ["MISS", "EXPIRED"] {
        let response = proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(response.headers()["x-cache-status"], status);
    }
    assert_eq!(requests(&server).await.len(), 2);
}

#[tokio::test]
async fn expired_paired_windows_refresh_once_and_cannot_hide_a_denial() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let server = MockServer::start().await;
    let hits = AtomicUsize::new(0);
    Mock::given(method("GET"))
        .respond_with(move |req: &Request| {
            let (lo, hi) = parse_range(req);
            if hits.fetch_add(1, Ordering::SeqCst) >= 2 {
                return ResponseTemplate::new(403);
            }
            ResponseTemplate::new(206)
                .insert_header("ETag", BARE)
                .insert_header("Last-Modified", DATE)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 3 * MIB))
                .set_body_bytes(vec![7; hi - lo + 1])
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(
        SliceCacheConfig {
            segment_ttl: Duration::ZERO,
            stale_while_revalidate: true,
            ..config()
        },
        &server,
    );
    let url = mock_public_url(&server, "/p/file.mp4");
    let headers = HashMap::new();
    for status in [206, 206, 403] {
        let response = proxy_slice(&cache, Some("bytes=1048576-2097151"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(response.status().as_u16(), status);
    }
    assert_eq!(requests(&server).await, [(MIB, 2 * MIB - 1); 3]);
}

#[tokio::test]
async fn simultaneous_first_windows_share_one_version_or_reject_late_bytes() {
    use tokio::io::AsyncWriteExt;
    for delayed_body in [false, true] {
        for different in [false, true] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let cache = cache_for_listener(address);
            let url = format!("http://cdn.example.com:{}/p/video.mp4", address.port());
            let (started, ready) = tokio::sync::oneshot::channel();
            let (release, resume) = tokio::sync::oneshot::channel();
            let server = tokio::spawn(async move {
                let reply = |lo, date, value| {
                    let mut bytes = format!(
                        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {lo}-{}/{}\r\nETag: {BARE}\r\nLast-Modified: {date}\r\nContent-Length: {MIB}\r\nConnection: close\r\n\r\n",
                        lo + MIB - 1, 2 * MIB
                    ).into_bytes();
                    bytes.resize(bytes.len() + MIB, value);
                    bytes
                };
                let (mut old, _) = listener.accept().await.unwrap();
                let _ = read_test_http_request(&mut old).await;
                let mut delayed = reply(
                    0,
                    if different {
                        "Wed, 09 Jul 2025 12:34:53 GMT"
                    } else {
                        DATE
                    },
                    1,
                );
                if delayed_body {
                    let rest = delayed.split_off(delayed.len() - MIB + 1);
                    old.write_all(&delayed).await.unwrap();
                    delayed = rest;
                }
                started.send(()).unwrap();
                let (mut current, _) = listener.accept().await.unwrap();
                let _ = read_test_http_request(&mut current).await;
                current.write_all(&reply(MIB, DATE, 2)).await.unwrap();
                resume.await.unwrap();
                let _ = old.write_all(&delayed).await;
            });
            tokio::time::timeout(Duration::from_secs(5), async {
                let headers = HashMap::new();
                let first = proxy_slice(&cache, Some("bytes=0-1048575"), &url, &headers);
                let newer = || proxy_slice(&cache, Some("bytes=1048576-2097151"), &url, &headers);
                let refresh = async {
                    ready.await.unwrap();
                    newer().await.unwrap();
                    release.send(()).unwrap();
                };
                let (delayed, ()) = tokio::join!(first, refresh);
                assert_eq!(delayed.is_err(), different);
                let cached = newer().await.unwrap();
                assert_eq!(cached.headers()["x-cache-status"], "HIT");
                assert_eq!(cached.headers()["last-modified"], DATE);
                assert_eq!(
                    cached.into_body().collect().await.unwrap().to_bytes(),
                    vec![2; MIB]
                );
                assert_eq!(
                    cache.backend().entry_count(),
                    if different { 8 } else { 16 }
                );
                server.await.unwrap();
            })
            .await
            .unwrap();
        }
    }
}

#[tokio::test]
async fn first_bounded_window_can_establish_the_length_and_clip_at_eof() {
    for total in [37, BLOCK, BLOCK + 1, MIB - 1, MIB, MIB + 1] {
        let (server, cache, url, data) = origin(total).await;
        let headers = HashMap::new();
        let load = || proxy_slice(&cache, Some("bytes=13-1048575"), &url, &headers);
        let (first, second) = tokio::join!(load(), load());
        let limit = total.min(MIB);
        for response in [first, second, load().await] {
            let response = response.unwrap();
            assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
            assert_eq!(
                response.headers()["content-range"],
                format!("bytes 13-{}/{total}", limit - 1)
            );
            assert_eq!(
                response.into_body().collect().await.unwrap().to_bytes(),
                &data[13..limit]
            );
        }
        assert_eq!(requests(&server).await, [(0, MIB - 1)]);
        assert_eq!(cache.backend().entry_count(), limit.div_ceil(BLOCK) as u64);
        cache.cleanup_stale_locks();
        assert_eq!(cache.lock_count(), 0);
    }
}

#[tokio::test]
async fn initial_window_preserves_range_ignorance_and_rejections_and_does_not_warm() {
    for status in [200, 403, 416, 429, 503] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(status).set_body_string("upstream"))
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(config(), &server);
        let headers = HashMap::new();
        let url = mock_public_url(&server, "/p/video.mp4");
        let response = proxy_slice(&cache, Some("bytes=1048576-2097151"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(response.status().as_u16(), status);
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            "upstream"
        );
        assert!(cache.get_resource_meta(&url, &headers).is_none());
        assert_eq!(cache.backend().entry_count(), 0);
        assert_eq!(requests(&server).await, [(MIB, 2 * MIB - 1)]);
    }
}

#[tokio::test]
async fn an_unpolled_stream_does_not_hold_a_filled_slice_lock() {
    let (server, cache, url, data) = origin(12 * MIB).await;
    let headers = HashMap::new();
    let idle = proxy_slice(&cache, Some("bytes=0-"), &url, &headers)
        .await
        .unwrap();
    let fast = tokio::time::timeout(
        Duration::from_secs(5),
        proxy_slice(&cache, Some("bytes=0-1048575"), &url, &headers),
    )
    .await
    .expect("the waiting reader must finish without polling the original body")
    .unwrap();
    assert_eq!(fast.headers()["x-cache-status"], "HIT");
    assert_eq!(
        fast.into_body().collect().await.unwrap().to_bytes(),
        &data[..MIB]
    );
    assert_eq!(requests(&server).await, [(0, BLOCK - 1), (BLOCK, MIB - 1)]);
    drop(idle);
}

#[tokio::test]
async fn an_interrupted_first_window_can_resume_only_a_published_strong_version() {
    use tokio::io::AsyncWriteExt;
    for (tag, published, resume) in [
        ("\"v1\"", true, true),
        ("\"v1\"", false, false),
        (BARE, true, false),
        ("W/\"v1\"", true, false),
    ] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let cache = cache_for_listener(address);
        let url = format!("http://cdn.example.com:{}/p/video.mp4", address.port());
        let (done, finished) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            for lo in [0, BLOCK] {
                let (mut connection, _) = listener.accept().await.unwrap();
                let request = read_test_http_request(&mut connection).await;
                let request = String::from_utf8_lossy(&request).to_ascii_lowercase();
                assert!(request.contains(&format!("bytes={lo}-{}", MIB - 1)));
                assert_eq!(request.contains("if-range: \"v1\""), lo != 0);
                connection.write_all(format!(
                    "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {lo}-{}/{MIB}\r\nETag: {tag}\r\nLast-Modified: {DATE}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    MIB - 1, MIB - lo,
                ).as_bytes()).await.unwrap();
                if lo == 0 {
                    if published {
                        connection.write_all(&vec![1; BLOCK]).await.unwrap();
                    }
                    connection.write_all(&[99; 17]).await.unwrap();
                } else {
                    connection.write_all(&vec![2; MIB - lo]).await.unwrap();
                }
                if !resume {
                    break;
                }
            }
            tokio::select! {
                _ = finished => {}
                _ = listener.accept() => panic!("unsafe or repeated resume"),
            }
        });
        let headers = HashMap::new();
        let result = tokio::time::timeout(
            Duration::from_secs(5),
            proxy_slice(&cache, Some("bytes=0-1048575"), &url, &headers),
        )
        .await
        .unwrap();
        done.send(()).unwrap();
        server.await.unwrap();
        if resume {
            let body = result
                .unwrap()
                .into_body()
                .collect()
                .await
                .unwrap()
                .to_bytes();
            assert_eq!(&body[..BLOCK], vec![1; BLOCK]);
            assert_eq!(&body[BLOCK..], vec![2; MIB - BLOCK]);
        } else {
            assert!(result.is_err());
            assert_eq!(cache.backend().entry_count(), u64::from(published));
            assert_eq!(cache.get_resource_meta(&url, &headers).is_some(), published);
        }
    }
}

#[tokio::test]
async fn unquoted_openlist_stamp_pins_both_headers_and_length_for_an_actual_seek() {
    for outcome in ["stable", "tag", "date", "missing", "length", "unknown"] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(move |req: &Request| {
                let (lo, hi) = parse_range(req);
                assert!(!req.headers.contains_key("if-range"));
                let at_seek = lo > 0;
                let total = if at_seek && outcome == "unknown" {
                    "*".to_owned()
                } else {
                    (4 * MIB + usize::from(at_seek && outcome == "length")).to_string()
                };
                let tag = if at_seek && outcome == "tag" {
                    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                } else {
                    BARE
                };
                let response = ResponseTemplate::new(206)
                    .insert_header("Content-Range", format!("bytes {lo}-{hi}/{total}"))
                    .insert_header("ETag", tag)
                    .set_body_bytes(vec![7; hi - lo + 1]);
                match (at_seek, outcome) {
                    (true, "missing") => response,
                    (true, "date") => {
                        response.insert_header("Last-Modified", "Wed, 09 Jul 2025 12:34:57 GMT")
                    }
                    _ => response.insert_header("Last-Modified", DATE),
                }
            })
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(config(), &server);
        let url = mock_public_url(&server, "/p/video.mp4");
        let headers = HashMap::new();
        for probe in ["bytes=0-65535", "bytes=65536-131071"] {
            proxy_slice(&cache, Some(probe), &url, &headers)
                .await
                .unwrap();
        }
        let result = proxy_slice(&cache, Some("bytes=1048576-2097151"), &url, &headers).await;
        if outcome == "stable" {
            let response = result.unwrap();
            assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
            assert_eq!(response.headers()["etag"], BARE);
            assert_eq!(response.headers()["last-modified"], DATE);
            assert_eq!(
                response.into_body().collect().await.unwrap().to_bytes(),
                vec![7; MIB]
            );
        } else {
            assert!(result.is_err(), "{outcome}");
            // A wildcard extent is not proof of replacement. Reject the
            // response and retain only the previously verified first slice.
            assert_eq!(
                cache.backend().entry_count(),
                u64::from(outcome == "unknown"),
                "{outcome}"
            );
        }
        assert_eq!(
            requests(&server).await,
            [(0, BLOCK - 1), (MIB, 2 * MIB - 1)]
        );
    }
}

#[tokio::test]
async fn paired_open_seek_uses_absolute_windows_and_shares_slices_across_readers() {
    let server = MockServer::start().await;
    let total = 4 * MIB + 71;
    let data = Arc::new(fixture(total));
    let origin = data.clone();
    Mock::given(method("GET"))
        .respond_with(move |req: &Request| {
            let (lo, hi) = parse_range(req);
            let hi = hi.min(total - 1);
            ResponseTemplate::new(206)
                .insert_header("ETag", BARE)
                .insert_header("Last-Modified", DATE)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{total}"))
                .set_body_bytes(origin[lo..=hi].to_vec())
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/file.mp4");
    let headers = HashMap::new();
    proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
        .await
        .unwrap();
    let first = MIB + 4 * BLOCK;
    let start = first + BLOCK / 2;
    let range = format!("bytes={start}-");
    let seek = || async {
        let response = proxy_slice(&cache, Some(&range), &url, &headers)
            .await
            .unwrap();
        assert_eq!(
            response.headers()["content-range"],
            format!("bytes {start}-{}/{total}", total - 1)
        );
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            &data[start..]
        );
    };
    tokio::join!(seek(), seek());
    assert_eq!(
        requests(&server).await,
        [
            (0, BLOCK - 1),
            (first, 2 * MIB - 1),
            (2 * MIB, 3 * MIB - 1),
            (3 * MIB, 4 * MIB - 1),
            (4 * MIB, 4 * MIB + BLOCK - 1)
        ]
    );
}

#[tokio::test]
async fn a_paired_seek_near_a_boundary_starts_one_full_window_and_honors_denial() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(|req: &Request| {
            let (lo, hi) = parse_range(req);
            assert!(!req.headers.contains_key("if-range"));
            if lo != 0 {
                return ResponseTemplate::new(403);
            }
            ResponseTemplate::new(206)
                .insert_header("ETag", BARE)
                .insert_header("Last-Modified", DATE)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 4 * MIB))
                .set_body_bytes(vec![7; hi - lo + 1])
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/file.mp4");
    let headers = HashMap::new();
    proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
        .await
        .unwrap();
    let first = 2 * MIB - BLOCK;
    let range = format!("bytes={}-", first + BLOCK / 2);
    let denied = proxy_slice(&cache, Some(&range), &url, &headers)
        .await
        .unwrap();
    assert_eq!(denied.status(), StatusCode::FORBIDDEN);
    assert_eq!(
        requests(&server).await,
        [(0, BLOCK - 1), (first, first + MIB - 1)]
    );
    assert_eq!(cache.backend().entry_count(), 1);
}

#[tokio::test]
async fn malformed_and_incomplete_stamps_do_not_authorize_a_merged_seek() {
    for (path, tag, date) in [
        ("/p/video.mp4", BARE, None),
        ("/p/video.mp4", BARE, Some("not a date")),
        ("/p/video.mp4", BARE, Some("Foo, 09 Jul 2025 12:34:56 GMT")),
        ("/p/video.mp4", BARE, Some("Wed, 09 Jul 2025 32:34:56 GMT")),
        ("/p/video.mp4", "W/\"tag\"", Some(DATE)),
        (
            "/p/video.mp4",
            "0123456789abcdef0123456789abcdeg",
            Some(DATE),
        ),
        ("/p/video.mp4", "short", Some(DATE)),
        ("/p/video.mkv", BARE, Some(DATE)),
        ("/other/video.mp4", BARE, Some(DATE)),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(move |req: &Request| {
                let (lo, hi) = parse_range(req);
                if lo > 0 {
                    return ResponseTemplate::new(403);
                }
                let response = ResponseTemplate::new(206)
                    .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 4 * MIB))
                    .insert_header("ETag", tag)
                    .set_body_bytes(vec![7; hi - lo + 1]);
                if let Some(date) = date {
                    response.insert_header("Last-Modified", date)
                } else {
                    response
                }
            })
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(config(), &server);
        let url = mock_public_url(&server, path);
        let headers = HashMap::new();
        proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
            .await
            .unwrap();
        let response = proxy_slice(&cache, Some("bytes=1048576-2097151"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        assert_eq!(
            requests(&server).await,
            [(0, BLOCK - 1), (MIB, MIB + BLOCK - 1)]
        );
    }
}
