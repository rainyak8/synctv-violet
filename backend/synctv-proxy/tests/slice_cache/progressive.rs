use super::*;

#[path = "progressive/bounded_stream.rs"]
mod bounded_stream;
#[path = "progressive/opening.rs"]
mod opening;
#[path = "progressive/read_ahead.rs"]
mod read_ahead;

const BLOCK: usize = 128 * 1024;
const MIB: usize = 8 * BLOCK;

fn cache_for_listener(address: std::net::SocketAddr) -> SliceCache {
    cache_for_listener_with_config(address, config())
}

fn cache_for_listener_with_config(
    address: std::net::SocketAddr,
    cfg: SliceCacheConfig,
) -> SliceCache {
    let client = reqwest::Client::builder()
        .no_proxy()
        .resolve("cdn.example.com", address)
        .build()
        .unwrap();
    SliceCache::new_with_client_and_ssrf_guard(
        cfg,
        client,
        synctv_common::ssrf::SsrfGuard::builder()
            .extra_allowed_host("cdn.example.com".to_string())
            .build(),
    )
    .unwrap()
}

fn parse_range(request: &Request) -> (usize, usize) {
    let value = request.headers["range"]
        .to_str()
        .unwrap()
        .strip_prefix("bytes=")
        .unwrap();
    let (lo, hi) = value.split_once('-').unwrap();
    (lo.parse().unwrap(), hi.parse().unwrap())
}

fn fixture(total: usize) -> Vec<u8> {
    (0..total)
        .map(|i| u8::try_from((i / BLOCK * 17 + i) % 251).unwrap())
        .collect()
}

fn config() -> SliceCacheConfig {
    SliceCacheConfig {
        slice_size: BLOCK,
        ..Default::default()
    }
}

async fn origin(total: usize) -> (MockServer, SliceCache, String, Arc<Vec<u8>>) {
    let server = MockServer::start().await;
    let file = Arc::new(fixture(total));
    let data = file.clone();
    Mock::given(method("GET"))
        .respond_with(move |req: &Request| {
            let (lo, hi) = parse_range(req);
            let hi = hi.min(total - 1);
            ResponseTemplate::new(206)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{total}"))
                .insert_header("ETag", "\"file-v1\"")
                .set_body_bytes(data[lo..=hi].to_vec())
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/folder/video.MP4?sign=example");
    (server, cache, url, file)
}

async fn requests(server: &MockServer) -> Vec<(usize, usize)> {
    let mut ranges: Vec<_> = server
        .received_requests()
        .await
        .unwrap()
        .iter()
        .map(parse_range)
        .collect();
    ranges.sort_unstable();
    ranges
}

#[tokio::test]
async fn merged_ranges_are_single_flight_and_reusable_after_seeks() {
    let (server, cache, url, data) = origin(5 * MIB).await;
    let headers = HashMap::new();
    let load = || proxy_slice(&cache, Some("bytes=0-4194303"), &url, &headers);
    let (a, b) = tokio::join!(load(), load());
    for response in [a, b] {
        let response = response.unwrap();
        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            response.headers()["content-range"],
            "bytes 0-4194303/5242880"
        );
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            &data[..4 * MIB]
        );
    }
    let expected = vec![
        (0, MIB - 1),
        (MIB, 2 * MIB - 1),
        (2 * MIB, 3 * MIB - 1),
        (3 * MIB, 4 * MIB - 1),
    ];
    assert_eq!(requests(&server).await, expected);
    let back = proxy_slice(&cache, Some("bytes=305027-1789231"), &url, &headers)
        .await
        .unwrap();
    assert_eq!(back.headers()["X-Cache-Status"], "HIT");
    assert_eq!(
        back.into_body().collect().await.unwrap().to_bytes(),
        &data[305_027..=1_789_231]
    );
    assert_eq!(requests(&server).await, expected);
}

#[tokio::test]
async fn windows_stop_at_cached_holes_and_handle_short_final_slices() {
    let total = MIB + BLOCK + 87;
    let (server, cache, url, data) = origin(total).await;
    let headers = HashMap::new();
    cache
        .get_or_fetch_slice(&url, &headers, 4, total as u64)
        .await
        .unwrap();
    let response = proxy_slice(&cache, None, &url, &headers).await.unwrap();
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        response.into_body().collect().await.unwrap().to_bytes(),
        data.as_slice()
    );
    assert_eq!(
        requests(&server).await,
        vec![
            (0, BLOCK - 1),
            (BLOCK, 4 * BLOCK - 1),
            (4 * BLOCK, 5 * BLOCK - 1),
            (5 * BLOCK, MIB - 1),
            (MIB, MIB + 2 * BLOCK - 1)
        ]
    );
}

#[tokio::test]
async fn open_ended_reads_preserve_seek_offset_and_eof() {
    let total = 9 * MIB + 888;
    let (server, cache, url, data) = origin(total).await;
    let response = proxy_slice(&cache, Some("bytes=145000-"), &url, &HashMap::new())
        .await
        .unwrap();
    assert_eq!(
        response.headers()["content-length"],
        (total - 145_000).to_string()
    );
    assert_eq!(
        response.into_body().collect().await.unwrap().to_bytes(),
        &data[145_000..]
    );
    let ranges = requests(&server).await;
    assert_eq!(ranges.len(), 11);
    assert_eq!(ranges[0], (BLOCK, 2 * BLOCK - 1));
    assert_eq!(ranges[1], (2 * BLOCK, MIB - 1));
}

#[tokio::test]
async fn only_nonzero_open_ended_mp4_and_m4v_seeks_stream_before_tail_validation() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(|req: &Request| {
            let (lo, hi) = parse_range(req);
            if lo != 0 {
                return ResponseTemplate::new(403);
            }
            ResponseTemplate::new(206)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{MIB}"))
                .insert_header("ETag", "\"v1\"")
                .set_body_bytes(vec![0x33; BLOCK])
        })
        .mount(&server)
        .await;
    let headers = HashMap::new();
    for path in ["/p/video.mp4", "/p/video.m4V"] {
        let url = mock_public_url(&server, path);
        let cache = slice_cache_for_mock(config(), &server);
        let seek = proxy_slice(&cache, Some("bytes=37-"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(seek.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(seek.headers()["content-range"], "bytes 37-1048575/1048576");
        let mut body = seek.into_body();
        let first = body.frame().await.unwrap().unwrap().into_data().unwrap();
        assert_eq!(first.len(), BLOCK - 37);
        assert!(body.frame().await.unwrap().is_err());

        // The same byte span as an explicit or suffix request must still
        // surface the rejection before a partial response is committed.
        for range in ["bytes=0-", "bytes=37-1048575", "bytes=-1048539"] {
            let response = proxy_slice(&cache, Some(range), &url, &headers)
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::FORBIDDEN);
        }
    }
}

#[tokio::test]
async fn openlist_video_ranges_use_warmed_metadata_but_no_extra_seek_probe() {
    let total = 4 * MIB + 73;
    let headers = HashMap::new();
    let aligned = 2 * MIB + BLOCK;
    let seek = aligned + 37;
    let range = format!("bytes={seek}-");
    for ext in ["mp4", "M4V", "WeBm", "mov", "AVI", "flv", "wmv"] {
        let (server, cache, _, data) = origin(total).await;
        let url = mock_public_url(&server, &format!("/p/collection/movie.{ext}?sign=test"));
        let probe = proxy_slice(&cache, Some("bytes=0-1048575"), &url, &headers)
            .await
            .unwrap();
        assert_eq!(
            probe.into_body().collect().await.unwrap().to_bytes(),
            &data[..MIB]
        );
        for status in ["MISS", "HIT"] {
            let response = proxy_slice(&cache, Some(&range), &url, &headers)
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
            assert_eq!(response.headers()["x-cache-status"], status);
            assert_eq!(response.headers()["etag"], "\"file-v1\"");
            assert_eq!(
                response.headers()["content-range"],
                format!("bytes {seek}-{}/{total}", total - 1)
            );
            assert_eq!(
                response.into_body().collect().await.unwrap().to_bytes(),
                &data[seek..]
            );
            let mut expected = match ext {
                "mp4" | "M4V" => vec![(0, MIB - 1)],
                _ => vec![(0, BLOCK - 1), (BLOCK, MIB - 1)],
            };
            expected.extend([
                (aligned, aligned + MIB - 1),
                (aligned + MIB, 4 * MIB + BLOCK - 1),
            ]);
            assert_eq!(requests(&server).await, expected, "{ext}");
        }
    }
}

#[tokio::test]
async fn first_seek_window_preserves_upstream_errors_without_fan_out() {
    for failure in ["denied", "limited", "etag", "extent", "weak"] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(move |req: &Request| {
                let (lo, hi) = parse_range(req);
                if lo > 0 {
                    match failure {
                        "denied" | "weak" => return ResponseTemplate::new(403),
                        "limited" => return ResponseTemplate::new(429),
                        _ => {}
                    }
                }
                let tag = match failure {
                    "weak" => "W/\"v1\"",
                    "etag" if lo > 0 => "\"changed\"",
                    _ => "\"v1\"",
                };
                let start = lo + usize::from(failure == "extent" && lo > 0);
                ResponseTemplate::new(206)
                    .insert_header("Content-Range", format!("bytes {start}-{hi}/{}", 5 * MIB))
                    .insert_header("ETag", tag)
                    .set_body_bytes(vec![0x11; hi - lo + 1])
            })
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(config(), &server);
        let url = mock_public_url(&server, "/p/movie.webm");
        let headers = HashMap::new();
        proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
            .await
            .unwrap();
        let seek = proxy_slice(&cache, Some("bytes=1048576-"), &url, &headers).await;
        match failure {
            "denied" | "weak" => assert_eq!(seek.unwrap().status(), StatusCode::FORBIDDEN),
            "limited" => assert_eq!(seek.unwrap().status(), StatusCode::TOO_MANY_REQUESTS),
            "etag" => assert!(error_chain_contains(&seek.unwrap_err(), "ETag mismatch")),
            _ => assert!(error_chain_contains(
                &seek.unwrap_err(),
                "Content-Range mismatch"
            )),
        }
        let width = if failure == "weak" { BLOCK } else { MIB };
        assert_eq!(
            requests(&server).await,
            vec![(0, BLOCK - 1), (MIB, MIB + width - 1)]
        );
        cache.cleanup_stale_locks();
        assert_eq!(cache.lock_count(), 0);
    }
}

#[tokio::test]
async fn bounded_mkv_reads_merge_two_mib_and_reuse_unaligned_seeks() {
    let (server, cache, _, data) = origin(4 * MIB).await;
    let url = mock_public_url(&server, "/p/folder/movie.MkV?sign=example");
    let headers = HashMap::new();
    let mut expected = vec![(0, BLOCK - 1), (BLOCK, MIB - 1), (MIB, 2 * MIB - 1)];
    for (start, end) in [(0, 2 * MIB), (BLOCK + 7, 2 * MIB - 47), (MIB + 11, 3 * MIB)] {
        let range = format!("bytes={start}-{}", end - 1);
        let response = proxy_slice(&cache, Some(&range), &url, &headers)
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(
            response.headers()["content-range"],
            format!("bytes {start}-{}/{}", end - 1, data.len())
        );
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            &data[start..end]
        );
        if end == 3 * MIB {
            expected.push((2 * MIB, 3 * MIB - 1));
        }
        assert_eq!(requests(&server).await, expected);
    }
}

#[tokio::test]
async fn mkv_downloads_and_unrelated_sources_keep_individual_slices() {
    let (server, cache, _, data) = origin(2 * MIB).await;
    let headers = HashMap::new();
    for (path, request) in [
        ("/p/full.mkv", None),
        ("/p/full.webm", None),
        ("/p/full.mov", None),
        ("/p/list.m3u8?name=movie.mov", Some("bytes=0-2097151")),
        ("/p/audio.mp3", Some("bytes=0-2097151")),
        ("/other/movie.avi", Some("bytes=0-2097151")),
        ("/p/open.mkv", Some("bytes=0-")),
        ("/p/suffix.mkv", Some("bytes=-2097152")),
        ("/ordinary/movie.mkv", Some("bytes=0-2097151")),
        ("/p/movie.bin?name=movie.mkv", Some("bytes=0-2097151")),
    ] {
        let url = mock_public_url(&server, path);
        if path == "/p/suffix.mkv" {
            // Learn the size so the suffix uses the slice cache.
            proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
                .await
                .unwrap();
        }
        let response = proxy_slice(&cache, request, &url, &headers).await.unwrap();
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            data.as_slice()
        );
    }
    let ranges = requests(&server).await;
    assert_eq!(ranges.len(), 10 * 2 * MIB / BLOCK);
    assert!(ranges.iter().all(|(lo, hi)| hi - lo + 1 == BLOCK));
}

#[tokio::test]
async fn mkv_range_above_precommit_budget_stays_on_lazy_slices() {
    let (server, cache, _, data) = origin(8 * MIB + BLOCK).await;
    let url = mock_public_url(&server, "/p/movie.mkv");
    let response = proxy_slice(&cache, Some("bytes=0-8388608"), &url, &HashMap::new())
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(
        response.into_body().collect().await.unwrap().to_bytes(),
        &data[..=8 * MIB]
    );
    let ranges = requests(&server).await;
    assert_eq!(ranges.len(), data.len() / BLOCK);
    assert!(ranges.iter().all(|(lo, hi)| hi - lo + 1 == BLOCK));
}

#[tokio::test]
async fn bounded_mkv_caps_fan_out_and_respects_a_lower_limit() {
    for (path, bytes, configured, expected) in [
        ("/p/tail.mkv", 7 * BLOCK, 4, 2),
        ("/p/tail.mkv", 7 * BLOCK, 1, 1),
        ("/p/cluster.mkv", 2 * MIB, 4, 2),
        ("/p/cluster.mkv", 2 * MIB, 1, 1),
        ("/other/movie.mkv", 7 * BLOCK, 4, 4),
    ] {
        let server = MockServer::start().await;
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        Mock::given(method("GET"))
            .respond_with(move |req: &Request| {
                let (lo, hi) = parse_range(req);
                if lo > 0 {
                    tx.send((lo, hi)).unwrap();
                    return ResponseTemplate::new(503).set_delay(Duration::from_secs(10));
                }
                ResponseTemplate::new(206)
                    .insert_header("Content-Range", format!("bytes 0-{hi}/{bytes}"))
                    .set_body_bytes(vec![0; BLOCK])
            })
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(
            SliceCacheConfig {
                range_fetch_concurrency: configured,
                ..config()
            },
            &server,
        );
        let url = mock_public_url(&server, path);
        let headers = HashMap::new();
        let range = format!("bytes=0-{}", bytes - 1);
        // Keep every request after the first unanswered, then abandon the seek.
        tokio::select! {
            _ = proxy_slice(&cache, Some(&range), &url, &headers) => panic!("premature response"),
            () = async {
                for _ in 0..expected {
                    let (lo, hi) = tokio::time::timeout(Duration::from_secs(3), rx.recv()).await.unwrap().unwrap();
                    assert!(hi - lo < if bytes < MIB { BLOCK } else { MIB });
                }
                assert!(tokio::time::timeout(Duration::from_millis(100), rx.recv()).await.is_err());
            } => {}
        }
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                cache.cleanup_stale_locks();
                if cache.lock_count() == 0 {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("dropping a bounded seek must release all locks");
    }
}

#[tokio::test]
async fn other_media_do_not_merge_cache_blocks() {
    let (server, cache, _, _) = origin(MIB).await;
    for path in [
        "/p/folder/video.mkv?sign=.mp4",
        "/other/video.mp4",
        "/p/small.mov",
        "/p/small.webm",
    ] {
        let url = mock_public_url(&server, path);
        let response = proxy_slice(&cache, Some("bytes=0-524287"), &url, &HashMap::new())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
    }
    let ranges = requests(&server).await;
    assert_eq!(ranges.len(), 16);
    assert!(ranges.iter().all(|(lo, hi)| hi - lo + 1 == BLOCK));
}

#[tokio::test]
async fn merged_ranges_keep_validation_and_precommit_errors() {
    for (path, range) in [
        ("/p/video.mp4", "bytes=0-"),
        ("/p/video.MOV", "bytes=0-"),
        ("/p/video.webm", "bytes=0-1048575"),
        ("/p/video.mkv", "bytes=0-1048575"),
    ] {
        verify_precommit_errors(path, range).await;
    }
}

async fn verify_precommit_errors(path: &str, range: &str) {
    for error in ["forbidden", "bad-range", "changed"] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(move |request: &Request| {
                let (lo, hi) = parse_range(request);
                if lo > 0 && error == "forbidden" {
                    return ResponseTemplate::new(403).set_body_string("denied");
                }
                let reported_start = if lo > 0 && error == "bad-range" {
                    lo + 1
                } else {
                    lo
                };
                let etag = if lo > 0 && error == "changed" {
                    "\"new\""
                } else {
                    "\"old\""
                };
                ResponseTemplate::new(206)
                    .insert_header(
                        "Content-Range",
                        format!("bytes {reported_start}-{hi}/{MIB}"),
                    )
                    .insert_header("ETag", etag)
                    .set_body_bytes(vec![0; hi - lo + 1])
            })
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(config(), &server);
        let url = mock_public_url(&server, path);
        let result = proxy_slice(&cache, Some(range), &url, &HashMap::new()).await;
        assert_eq!(
            requests(&server).await,
            vec![(0, BLOCK - 1), (BLOCK, MIB - 1)]
        );
        if error == "forbidden" {
            assert_eq!(result.unwrap().status(), StatusCode::FORBIDDEN);
        } else {
            let err = result.unwrap_err();
            assert!(error_chain_contains(
                &err,
                if error == "changed" {
                    "ETag mismatch"
                } else {
                    "Content-Range mismatch"
                }
            ));
        }
        assert_eq!(cache.backend().entry_count(), u64::from(error != "changed"));
    }
}

#[tokio::test]
async fn first_seek_window_releases_validated_bytes_and_cancels_on_drop() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        for (lo, hi) in [(0, BLOCK - 1), (MIB, 2 * MIB - 1)] {
            let (mut connection, _) = listener.accept().await.unwrap();
            let req = read_test_http_request(&mut connection).await;
            assert!(String::from_utf8_lossy(&req).contains(&format!("bytes={lo}-{hi}")));
            connection.write_all(format!(
                "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {lo}-{hi}/{}\r\nETag: \"v1\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                12*MIB, hi-lo+1,
            ).as_bytes()).await.unwrap();
            connection.write_all(&vec![0x22; BLOCK]).await.unwrap();
            if lo > 0 {
                // Hold the first window open. With a limit of one there
                // must be no second in-flight range, even for a long stream.
                let mut byte = [0];
                tokio::select! {
                    _ = listener.accept() => panic!("exceeded configured concurrency"),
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
    let headers = HashMap::new();
    tokio::time::timeout(Duration::from_secs(5), async {
        proxy_slice(&cache, Some("bytes=0-0"), &url, &headers)
            .await
            .unwrap();
        let mut body = proxy_slice(&cache, Some("bytes=1048613-"), &url, &headers)
            .await
            .unwrap()
            .into_body();
        let first = body.frame().await.unwrap().unwrap().into_data().unwrap();
        assert_eq!(first.len(), BLOCK - 37);
        assert!(
            tokio::time::timeout(Duration::from_millis(100), body.frame())
                .await
                .is_err()
        );
        drop(body);
        server.await.unwrap();
        assert_eq!(cache.backend().entry_count(), 2);
        cache.cleanup_stale_locks();
        assert_eq!(cache.lock_count(), 0);
    })
    .await
    .expect("do not buffer the entire first window before delivering the seek");
}

#[tokio::test]
async fn dropping_a_seek_stops_the_unfinished_window_and_keeps_completed_bytes() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        for (lo, hi) in [(0, BLOCK - 1), (BLOCK, MIB - 1)] {
            let (mut connection, _) = listener.accept().await.unwrap();
            let req = read_test_http_request(&mut connection).await;
            assert!(String::from_utf8_lossy(&req).contains(&format!("bytes={lo}-{hi}")));
            connection.write_all(format!(
                "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {lo}-{hi}/{MIB}\r\nETag: \"v1\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                hi-lo+1,
            ).as_bytes()).await.unwrap();
            connection.write_all(&vec![0x22; BLOCK]).await.unwrap();
            if lo > 0 {
                // Stall after one complete sub-slice until the client abandons the body.
                let mut byte = [0];
                let closed = connection.read(&mut byte).await;
                assert!(!matches!(closed, Ok(n) if n > 0));
            }
        }
    });
    let cache = cache_for_listener(address);
    let url = format!("http://cdn.example.com:{}/p/video.mp4", address.port());
    let headers = HashMap::new();
    tokio::time::timeout(Duration::from_secs(5), async {
        let mut body = proxy_slice(&cache, None, &url, &headers)
            .await
            .unwrap()
            .into_body();
        for _ in 0..2 {
            assert_eq!(
                body.frame()
                    .await
                    .unwrap()
                    .unwrap()
                    .into_data()
                    .unwrap()
                    .len(),
                BLOCK
            );
        }
        drop(body);
        server.await.unwrap();
        let (_, status) = cache
            .get_or_fetch_slice(&url, &headers, 1, MIB as u64)
            .await
            .unwrap();
        assert_eq!(status, CacheStatus::Hit);
        assert_eq!(cache.backend().entry_count(), 2);
        cache.cleanup_stale_locks();
        assert_eq!(cache.lock_count(), 0);
    })
    .await
    .expect("return a full sub-slice before the rest of the window and cancel the stalled tail");
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Failure {
    Disconnect,
    SeekDisconnect,
    Stall,
    WeakValidator,
    Changed,
    Resized,
    IfRangeMiss,
    Forbidden,
    RateLimited,
    DisconnectTwice,
}

async fn interrupted_window(failure: Failure) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let cache = cache_for_listener(address);
    let url = format!("http://cdn.example.com:{}/p/movie.mp4", address.port());
    let (done, mut finished) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let mut count = 0;
        loop {
            let (mut connection, _) = tokio::select! {
                _ = &mut finished => break,
                result = listener.accept() => result.unwrap(),
            };
            let request = read_test_http_request(&mut connection).await;
            let request = String::from_utf8_lossy(&request).to_ascii_lowercase();
            let fresh = count == 3 && matches!(failure, Failure::IfRangeMiss | Failure::Resized);
            let lo = if fresh { 0 } else { count * BLOCK };
            let hi = if lo == 0 { BLOCK - 1 } else { MIB - 1 };
            assert!(request.contains(&format!("bytes={lo}-{hi}")), "{request}");
            assert_eq!(request.contains("if-range: \"v1\""), count == 2);
            count += 1;
            assert!(count <= 3 || fresh, "retried a second time");
            if count == 3 {
                let rejection = match failure {
                    Failure::Forbidden => Some("403 Forbidden"),
                    Failure::RateLimited => Some("429 Too Many Requests"),
                    Failure::IfRangeMiss => Some("200 OK\r\nETag: \"v2\""),
                    _ => None,
                };
                if let Some(status) = rejection {
                    let len = if failure == Failure::IfRangeMiss {
                        MIB
                    } else {
                        0
                    };
                    connection.write_all(format!(
                        "HTTP/1.1 {status}\r\nContent-Length: {len}\r\nConnection: close\r\n\r\n"
                    ).as_bytes()).await.unwrap();
                    continue;
                }
            }
            let etag = match failure {
                Failure::WeakValidator => "W/\"v1\"",
                Failure::Changed | Failure::Resized | Failure::IfRangeMiss if count >= 3 => {
                    "\"v2\""
                }
                _ => "\"v1\"",
            };
            let total = if failure == Failure::Resized && count >= 3 {
                MIB * 2
            } else {
                MIB
            };
            connection.write_all(format!(
                "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {lo}-{hi}/{total}\r\nETag: {etag}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                hi-lo+1,
            ).as_bytes()).await.unwrap();
            if count == 3 && matches!(failure, Failure::Changed | Failure::Resized) {
                continue;
            }
            if count == 2 || (count == 3 && failure == Failure::DisconnectTwice) {
                // One good block and a partial block that must not be spliced.
                connection.write_all(&vec![0x22; BLOCK]).await.unwrap();
                connection.write_all(&[0xee; 13]).await.unwrap();
                if failure == Failure::Stall {
                    let mut byte = [0];
                    assert!(!matches!(connection.read(&mut byte).await, Ok(n) if n > 0));
                }
            } else {
                let value = if fresh { 0x44 } else { 0x33 };
                connection
                    .write_all(&vec![value; hi - lo + 1])
                    .await
                    .unwrap();
            }
        }
        count
    });
    let headers = HashMap::new();
    if matches!(
        failure,
        Failure::Stall | Failure::Disconnect | Failure::SeekDisconnect
    ) {
        let range = (failure == Failure::SeekDisconnect).then_some("bytes=37-");
        let mut body = proxy_slice(&cache, range, &url, &headers)
            .await
            .unwrap()
            .into_body();
        for i in 0..8 {
            let block = body.frame().await.unwrap().unwrap().into_data().unwrap();
            let skipped = if range.is_some() && i == 0 { 37 } else { 0 };
            assert_eq!(block.len(), BLOCK - skipped);
            assert!(block.iter().all(|&b| b == if i == 1 { 0x22 } else { 0x33 }));
            if i == 1 && failure == Failure::Stall {
                // Advance only while the reader is waiting on the stalled tail.
                tokio::time::pause();
                tokio::time::advance(Duration::from_secs(9)).await;
                tokio::time::resume();
            }
        }
        assert!(body.frame().await.is_none());
        assert_eq!(cache.backend().entry_count(), 8);
    } else {
        let result = proxy_slice(&cache, Some("bytes=0-"), &url, &headers).await;
        match failure {
            Failure::Forbidden => {
                assert_eq!(result.unwrap().status(), StatusCode::FORBIDDEN);
                assert_eq!(cache.backend().entry_count(), 2);
            }
            Failure::RateLimited => {
                assert_eq!(result.unwrap().status(), StatusCode::TOO_MANY_REQUESTS);
                assert_eq!(cache.backend().entry_count(), 2);
            }
            Failure::Changed | Failure::Resized | Failure::IfRangeMiss => {
                assert!(error_chain_contains(&result.unwrap_err(), "ETag mismatch"));
                assert_eq!(cache.backend().entry_count(), 0);
                if failure != Failure::Changed {
                    let fresh = proxy_slice(&cache, Some("bytes=0-12"), &url, &headers)
                        .await
                        .unwrap();
                    assert_eq!(fresh.headers()["X-Cache-Status"], "MISS");
                    assert_eq!(fresh.headers()["etag"], "\"v2\"");
                    assert_eq!(
                        fresh.into_body().collect().await.unwrap().to_bytes(),
                        &[0x44; 13][..]
                    );
                }
            }
            _ => {
                assert!(result.is_err());
                assert_eq!(cache.backend().entry_count(), 2);
            }
        }
    }
    done.send(()).unwrap();
    let count = server.await.unwrap();
    assert_eq!(
        count,
        match failure {
            Failure::WeakValidator => 2,
            Failure::IfRangeMiss | Failure::Resized => 4,
            _ => 3,
        }
    );
    cache.cleanup_stale_locks();
    assert_eq!(cache.lock_count(), 0);
}

#[tokio::test]
async fn merged_window_resumes_once_from_first_incomplete_block_only_on_strong_match() {
    for failure in [
        Failure::Stall,
        Failure::Disconnect,
        Failure::SeekDisconnect,
        Failure::WeakValidator,
        Failure::Changed,
        Failure::IfRangeMiss,
        Failure::Resized,
        Failure::Forbidden,
        Failure::RateLimited,
        Failure::DisconnectTwice,
    ] {
        tokio::time::timeout(Duration::from_secs(15), interrupted_window(failure))
            .await
            .unwrap_or_else(|_| panic!("hung on {failure:?}"));
    }
}
