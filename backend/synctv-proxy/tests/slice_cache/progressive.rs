use super::*;

const BLOCK: usize = 128 * 1024;
const MIB: usize = 8 * BLOCK;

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
        (0, BLOCK - 1),
        (BLOCK, MIB - 1),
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
async fn other_media_do_not_merge_cache_blocks() {
    let (server, cache, _, _) = origin(MIB).await;
    for path in ["/p/folder/video.mkv?sign=.mp4", "/other/video.mp4"] {
        let url = mock_public_url(&server, path);
        let response = proxy_slice(&cache, Some("bytes=0-524287"), &url, &HashMap::new())
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
    }
    let ranges = requests(&server).await;
    assert_eq!(ranges.len(), 8);
    assert!(ranges.iter().all(|(lo, hi)| hi - lo + 1 == BLOCK));
}

#[tokio::test]
async fn merged_ranges_keep_validation_and_precommit_errors() {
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
        let url = mock_public_url(&server, "/p/video.mp4");
        let result = proxy_slice(&cache, Some("bytes=0-"), &url, &HashMap::new()).await;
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
    let client = reqwest::Client::builder()
        .no_proxy()
        .resolve("cdn.example.com", address)
        .build()
        .unwrap();
    let cache = SliceCache::new_with_client_and_ssrf_guard(
        config(),
        client,
        synctv_common::ssrf::SsrfGuard::builder()
            .extra_allowed_host("cdn.example.com".to_string())
            .build(),
    )
    .unwrap();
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
