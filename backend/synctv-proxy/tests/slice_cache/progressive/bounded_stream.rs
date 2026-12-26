use super::*;
use synctv_common::ExecutionControl;
use synctv_proxy::slice_cache::{
    SliceCacheProxyMethod, SliceCacheProxyRequest, SliceCacheProxyStrategy,
};
use tokio::{
    io::{AsyncReadExt as _, AsyncWriteExt as _},
    net::{TcpListener, TcpStream},
    time::timeout,
};

const SECOND: &str = "bytes=1048576-2097151";
const FIRST: &str = "bytes=0-1048575";
const PAIRED: &str =
    "ETag: 0123456789abcdef0123456789abcdef\r\nLast-Modified: Wed, 09 Jul 2025 12:34:56 GMT\r\n";
const STRONG: &str = "ETag: \"v1\"\r\n";
const LIMIT: Duration = Duration::from_secs(5);

async fn load(
    cache: &SliceCache,
    url: &str,
    range: &str,
    headers: &HashMap<String, String>,
    control: Option<&ExecutionControl>,
) -> anyhow::Result<axum::response::Response> {
    cache
        .proxy_bounded_stream(SliceCacheProxyRequest {
            method: SliceCacheProxyMethod::Get,
            strategy: SliceCacheProxyStrategy::Slice {
                range_probe_fallback: None,
            },
            cache_enabled: true,
            url,
            provider_headers: headers,
            range_header: Some(range),
            request_control: control,
            upstream_header_timeout: Some(LIMIT),
        })
        .await
}

async fn cold() -> (TcpListener, SliceCache, String) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let url = format!("http://cdn.example.com:{}/p/file.mp4", addr.port());
    (listener, cache_for_listener(addr), url)
}

async fn accept(listener: &TcpListener, range: &str) -> (TcpStream, String) {
    let (mut connection, _) = listener.accept().await.unwrap();
    let request = String::from_utf8(read_test_http_request(&mut connection).await)
        .unwrap()
        .to_ascii_lowercase();
    assert!(
        request.contains(&format!("range: {range}\r\n")),
        "{request}"
    );
    (connection, request)
}

async fn part(conn: &mut TcpStream, start: usize, len: usize, stamp: &str, n: usize, value: u8) {
    let header = format!(
        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{}/{}\r\nContent-Length: {len}\r\n{stamp}Connection: close\r\n\r\n",
        start + len - 1,
        3 * MIB
    );
    conn.write_all(header.as_bytes()).await.unwrap();
    conn.write_all(&vec![value; n]).await.unwrap();
}

#[tokio::test]
async fn validated_206_streams_the_first_complete_slice_and_shares_the_tail() {
    for stamp in [STRONG, PAIRED] {
        let (listener, cache, url) = cold().await;
        let (release, ready) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut conn, _) = accept(&listener, SECOND).await;
            part(&mut conn, MIB, MIB, stamp, BLOCK, 1).await;
            ready.await.unwrap();
            conn.write_all(&vec![2; MIB - BLOCK]).await.unwrap();
        });
        timeout(LIMIT, async {
            let headers = HashMap::new();
            let response = load(&cache, &url, "bytes=1114112-2097151", &headers, None)
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::PARTIAL_CONTENT);
            assert_eq!(
                response.headers()["content-range"],
                "bytes 1114112-2097151/3145728"
            );
            assert_eq!(response.headers()["content-length"], "983040");
            let mut body = response.into_body();
            let first = body.frame().await.unwrap().unwrap().into_data().unwrap();
            assert_eq!(first, vec![1; BLOCK / 2]);
            let follower = load(&cache, &url, SECOND, &headers, None);
            tokio::pin!(follower);
            assert!(
                timeout(Duration::from_millis(40), &mut follower)
                    .await
                    .is_err()
            );
            release.send(()).unwrap();
            let rest = body.collect().await.unwrap().to_bytes();
            assert_eq!(rest, vec![2; MIB - BLOCK]);
            for hit in [
                follower.await,
                load(&cache, &url, SECOND, &headers, None).await,
            ] {
                let hit = hit.unwrap();
                assert_eq!(hit.headers()["x-cache-status"], "HIT");
                let data = hit.into_body().collect().await.unwrap().to_bytes();
                assert_eq!(&data[..BLOCK], vec![1; BLOCK]);
                assert_eq!(&data[BLOCK..], &rest[..]);
            }
            server.await.unwrap();
        })
        .await
        .unwrap();
    }
}

#[tokio::test]
async fn ordinary_clients_uncertain_validators_and_unaligned_tails_wait_for_the_body() {
    for (ordinary, stamp, range) in [
        (true, PAIRED, FIRST),
        (false, STRONG, "bytes=0-1048574"),
        (false, "", FIRST),
        (false, "ETag: W/\"v1\"\r\n", FIRST),
        (
            false,
            "Last-Modified: Wed, 09 Jul 2025 12:34:56 GMT\r\n",
            FIRST,
        ),
        (false, "ETag: 0123456789abcdef0123456789abcdef\r\n", FIRST),
        (
            false,
            "ETag: \"v1\"\r\nContent-Encoding: unusual\r\n",
            FIRST,
        ),
        (false, "ETag: \"v1\"\r\nETag: \"v2\"\r\n", FIRST),
    ] {
        let (listener, cache, url) = cold().await;
        let (release, ready) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut conn, _) = accept(&listener, FIRST).await;
            part(&mut conn, 0, MIB, stamp, BLOCK, 7).await;
            ready.await.unwrap();
            conn.write_all(&vec![7; MIB - BLOCK]).await.unwrap();
        });
        timeout(LIMIT, async {
            let headers = HashMap::new();
            let future = async {
                if ordinary {
                    proxy_slice(&cache, Some(range), &url, &headers).await
                } else {
                    load(&cache, &url, range, &headers, None).await
                }
            };
            tokio::pin!(future);
            let cached = async {
                while cache.backend().entry_count() == 0 {
                    tokio::task::yield_now().await;
                }
            };
            tokio::select! { _=&mut future => panic!("premature response: {stamp}"), ()=cached=>() }
            assert!(
                timeout(Duration::from_millis(40), &mut future)
                    .await
                    .is_err()
            );
            release.send(()).unwrap();
            let response = future.await.unwrap();
            assert_eq!(
                response
                    .into_body()
                    .collect()
                    .await
                    .unwrap()
                    .to_bytes()
                    .len(),
                if range == FIRST { MIB } else { MIB - 1 }
            );
            server.await.unwrap();
        })
        .await
        .unwrap();
    }
}

#[tokio::test]
async fn missing_length_requires_a_complete_body_before_commit() {
    let (listener, cache, url) = cold().await;
    let server = tokio::spawn(async move {
        let (mut conn, _) = accept(&listener, FIRST).await;
        let header = format!(
            "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-1048575/3145728\r\n{PAIRED}Connection: close\r\n\r\n"
        );
        conn.write_all(header.as_bytes()).await.unwrap();
        conn.write_all(&vec![7; BLOCK * 2]).await.unwrap();
    });
    assert!(
        timeout(LIMIT, load(&cache, &url, FIRST, &HashMap::new(), None))
            .await
            .unwrap()
            .is_err()
    );
    assert_eq!(cache.backend().entry_count(), 0);
    server.await.unwrap();
}

#[tokio::test]
async fn a_truncated_paired_body_errors_and_only_the_completed_slice_is_reusable() {
    let (listener, cache, url) = cold().await;
    let server = tokio::spawn(async move {
        let (mut conn, _) = accept(&listener, FIRST).await;
        part(&mut conn, 0, MIB, PAIRED, BLOCK + 38, 1).await;
        drop(conn);
        let (mut conn, retry) = accept(&listener, "bytes=131072-1048575").await;
        assert!(!retry.contains("if-range"));
        part(&mut conn, BLOCK, MIB - BLOCK, PAIRED, MIB - BLOCK, 2).await;
    });
    timeout(LIMIT, async {
        let headers = HashMap::new();
        let response = load(&cache, &url, FIRST, &headers, None).await.unwrap();
        assert_eq!(response.headers()["content-length"], "1048576");
        let mut body = response.into_body();
        let first = body.frame().await.unwrap().unwrap().into_data().unwrap();
        assert_eq!(first, vec![1; BLOCK]);
        assert!(body.collect().await.is_err());
        assert_eq!(cache.backend().entry_count(), 1);
        let tail = load(&cache, &url, "bytes=131072-1048575", &headers, None)
            .await
            .unwrap();
        assert_eq!(
            tail.into_body().collect().await.unwrap().to_bytes(),
            vec![2; MIB - BLOCK]
        );
        let replay = load(&cache, &url, FIRST, &headers, None).await.unwrap();
        assert_eq!(replay.headers()["x-cache-status"], "HIT");
        let replay = replay.into_body().collect().await.unwrap().to_bytes();
        assert_eq!(&replay[..BLOCK], &first[..]);
        assert_eq!(&replay[BLOCK..], vec![2; MIB - BLOCK]);
        server.await.unwrap();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn cache_and_early_delivery_never_cross_provider_scopes() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(|req: &Request| {
            if req
                .headers
                .get("x-account")
                .is_none_or(|scope| scope != "member")
            {
                return ResponseTemplate::new(403).set_body_bytes("denied");
            }
            let (lo, hi) = parse_range(req);
            ResponseTemplate::new(206)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 2 * MIB))
                .insert_header("ETag", "\"v1\"")
                .set_body_bytes(vec![3; hi - lo + 1])
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/file.mp4");
    let member = HashMap::from([("X-Account".to_owned(), "member".to_owned())]);
    let other = HashMap::from([("X-Account".to_owned(), "other".to_owned())]);
    let response = load(&cache, &url, FIRST, &member, None).await.unwrap();
    assert_eq!(
        response.into_body().collect().await.unwrap().to_bytes(),
        vec![3; MIB]
    );
    for scope in [&other, &HashMap::new()] {
        let denied = load(&cache, &url, FIRST, scope, None).await.unwrap();
        assert_eq!(denied.status(), StatusCode::FORBIDDEN);
        assert_eq!(
            denied.into_body().collect().await.unwrap().to_bytes(),
            &b"denied"[..]
        );
    }
    let replay = load(&cache, &url, FIRST, &member, None).await.unwrap();
    assert_eq!(replay.headers()["x-cache-status"], "HIT");
    assert_eq!(
        replay.into_body().collect().await.unwrap().to_bytes(),
        vec![3; MIB]
    );
    assert_eq!(requests(&server).await.len(), 3);
}

#[tokio::test]
async fn a_cache_hole_cannot_commit_a_partial_range_before_a_later_denial() {
    // Only the middle slice is primed. The first merged miss succeeds
    // but it does not cover the full range, so the denial must still win.
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(|req: &Request| {
            let (lo, hi) = parse_range(req);
            if lo >= MIB + 4 * BLOCK {
                return ResponseTemplate::new(403).set_body_bytes("expired");
            }
            ResponseTemplate::new(206)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 3 * MIB))
                .insert_header("ETag", "\"v1\"")
                .set_body_bytes(vec![1; hi - lo + 1])
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/file.mp4");
    let headers = HashMap::new();
    let middle = load(&cache, &url, "bytes=1441792-1441792", &headers, None)
        .await
        .unwrap();
    assert_eq!(
        middle.into_body().collect().await.unwrap().to_bytes(),
        vec![1]
    );
    let denied = load(&cache, &url, SECOND, &headers, None).await.unwrap();
    assert_eq!(denied.status(), StatusCode::FORBIDDEN);
    assert_eq!(
        denied.into_body().collect().await.unwrap().to_bytes(),
        &b"expired"[..]
    );
    assert_eq!(
        requests(&server).await,
        [
            (MIB, MIB + 3 * BLOCK - 1),
            (MIB + 3 * BLOCK, MIB + 4 * BLOCK - 1),
            (MIB + 4 * BLOCK, 2 * MIB - 1)
        ]
    );
}

#[tokio::test]
async fn an_ignored_or_rejected_range_never_generates_a_synthetic_206() {
    for code in [200, 401, 403, 416, 429] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(code).set_body_bytes("upstream"))
            .mount(&server)
            .await;
        let cache = slice_cache_for_mock(config(), &server);
        let url = mock_public_url(&server, "/p/file.mp4");
        let response = load(&cache, &url, FIRST, &HashMap::new(), None)
            .await
            .unwrap();
        assert_eq!(response.status().as_u16(), code);
        assert_eq!(
            response.into_body().collect().await.unwrap().to_bytes(),
            &b"upstream"[..]
        );
        assert_eq!(requests(&server).await, [(0, MIB - 1)]);
        assert_eq!(cache.backend().entry_count(), 0);
    }
}

#[tokio::test]
async fn a_multiple_window_request_waits_for_all_responses() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(|req: &Request| {
            let (lo, hi) = parse_range(req);
            if lo >= MIB {
                return ResponseTemplate::new(429);
            }
            ResponseTemplate::new(206)
                .insert_header("Content-Range", format!("bytes {lo}-{hi}/{}", 3 * MIB))
                .insert_header("ETag", "\"v1\"")
                .set_body_bytes(vec![1; hi - lo + 1])
        })
        .mount(&server)
        .await;
    let cache = slice_cache_for_mock(config(), &server);
    let url = mock_public_url(&server, "/p/file.mp4");
    let response = load(&cache, &url, "bytes=0-2097151", &HashMap::new(), None)
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(requests(&server).await, [(0, MIB - 1), (MIB, 2 * MIB - 1)]);
}

#[tokio::test]
async fn a_strong_validator_allows_one_resume_but_cannot_splice_a_new_version() {
    for changed in [false, true] {
        let (listener, cache, url) = cold().await;
        let server = tokio::spawn(async move {
            let (mut conn, _) = accept(&listener, FIRST).await;
            part(&mut conn, 0, MIB, STRONG, BLOCK + 38, 1).await;
            drop(conn);
            let (mut conn, retry) = accept(&listener, "bytes=131072-1048575").await;
            assert!(retry.contains("if-range: \"v1\""));
            let stamp = if changed { "ETag: \"v2\"\r\n" } else { STRONG };
            // The client can close the connection after reading the new header.
            part(
                &mut conn,
                BLOCK,
                MIB - BLOCK,
                stamp,
                if changed { 0 } else { MIB - BLOCK },
                2,
            )
            .await;
        });
        timeout(LIMIT, async {
            let headers = HashMap::new();
            let response = load(&cache, &url, FIRST, &headers, None).await.unwrap();
            let mut body = response.into_body();
            assert_eq!(
                body.frame().await.unwrap().unwrap().into_data().unwrap(),
                vec![1; BLOCK]
            );
            let tail = body.collect().await;
            if changed {
                assert!(tail.is_err());
                assert_eq!(cache.backend().entry_count(), 0);
            } else {
                assert_eq!(tail.unwrap().to_bytes(), vec![2; MIB - BLOCK]);
                assert_eq!(cache.backend().entry_count(), 8);
            }
            server.await.unwrap();
        })
        .await
        .unwrap();
    }
}

#[tokio::test]
async fn concurrent_new_version_terminates_the_old_stream_without_evicting_the_replacement() {
    let (listener, cache, url) = cold().await;
    let (release, ready) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut old, _) = accept(&listener, FIRST).await;
        part(&mut old, 0, MIB, PAIRED, BLOCK, 1).await;
        let newer = "ETag: 0123456789abcdef0123456789abcdef\r\nLast-Modified: Wed, 09 Jul 2025 12:34:58 GMT\r\n";
        let (mut conn, _) = accept(&listener, SECOND).await;
        part(&mut conn, MIB, MIB, newer, 0, 2).await;
        drop(conn);
        let (mut conn, _) = accept(&listener, SECOND).await;
        part(&mut conn, MIB, MIB, newer, MIB, 2).await;
        ready.await.unwrap();
        let _ = old.write_all(&vec![1; BLOCK]).await;
    });
    timeout(LIMIT, async {
        let headers = HashMap::new();
        let response = load(&cache, &url, FIRST, &headers, None).await.unwrap();
        let mut body = response.into_body();
        assert_eq!(
            body.frame().await.unwrap().unwrap().into_data().unwrap(),
            vec![1; BLOCK]
        );
        assert!(load(&cache, &url, SECOND, &headers, None).await.is_err());
        let new = load(&cache, &url, SECOND, &headers, None).await.unwrap();
        assert_eq!(
            new.into_body().collect().await.unwrap().to_bytes(),
            vec![2; MIB]
        );
        release.send(()).unwrap();
        assert!(body.collect().await.is_err());
        let again = load(&cache, &url, SECOND, &headers, None).await.unwrap();
        assert_eq!(again.headers()["x-cache-status"], "HIT");
        assert_eq!(
            again.into_body().collect().await.unwrap().to_bytes(),
            vec![2; MIB]
        );
        assert_eq!(cache.backend().entry_count(), 8);
        server.await.unwrap();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn dropping_the_body_or_cancelling_its_control_frees_pending_locks() {
    for cancel in [true, false] {
        let (listener, cache, url) = cold().await;
        let server = tokio::spawn(async move {
            let (mut conn, _) = accept(&listener, FIRST).await;
            part(&mut conn, 0, MIB, PAIRED, BLOCK, 1).await;
            let mut byte = [0u8; 1];
            assert!(!matches!(conn.read(&mut byte).await,Ok(n) if n>0));
            let (mut conn, _) = accept(&listener, "bytes=131072-1048575").await;
            part(&mut conn, BLOCK, MIB - BLOCK, PAIRED, MIB - BLOCK, 2).await;
        });
        timeout(LIMIT, async {
            let headers = HashMap::new();
            let control = ExecutionControl::default();
            let response = load(&cache, &url, FIRST, &headers, Some(&control))
                .await
                .unwrap();
            let mut body = response.into_body();
            assert_eq!(
                body.frame().await.unwrap().unwrap().into_data().unwrap(),
                vec![1; BLOCK]
            );
            if cancel {
                control.cancel();
                assert!(body.collect().await.is_err());
            } else {
                drop(body);
            }
            loop {
                cache.cleanup_stale_locks();
                if cache.lock_count() == 0 {
                    break;
                }
                tokio::task::yield_now().await;
            }
            assert_eq!(cache.backend().entry_count(), 1);
            let remaining = load(&cache, &url, "bytes=131072-1048575", &headers, None)
                .await
                .unwrap();
            assert_eq!(
                remaining.into_body().collect().await.unwrap().to_bytes(),
                vec![2; MIB - BLOCK]
            );
            server.await.unwrap();
        })
        .await
        .unwrap();
    }
}
