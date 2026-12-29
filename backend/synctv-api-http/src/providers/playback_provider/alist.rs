use axum::{
    Json,
    extract::{Path, RawQuery, State},
    http::{HeaderMap, HeaderValue, Method, StatusCode, header},
    response::{IntoResponse, Response},
};
use futures::FutureExt;
use synctv_api_common::impls::EndpointRateLimitCategory;
use synctv_core::provider::AlistProvider;
use synctv_proto::playback_provider::alist::{
    AlistFileStreamResponse, AlistHlsResourceKind, AlistSubtitleResponse, AlistThumbnailResponse,
    AlistTranscodedHlsManifestResponse, AlistTranscodedHlsResourceResponse,
    GetAlistFileStreamRequest, GetAlistSubtitleRequest, GetAlistThumbnailRequest,
    GetAlistTranscodedHlsManifestRequest, GetAlistTranscodedHlsResourceRequest,
};

use crate::http::{AppResult, AppState, middleware::RequestMetadata};
use crate::providers::playback_provider::transport::{
    PlaybackProviderHttpResponse, query, range_header, signed_query_fields, stream_http_response,
    stream_http_response_with_metadata, target_url,
};

mod mp4_index;
mod still;
mod still_decoder;
mod still_keyframe;
mod still_mkv;
mod still_mp4;
mod still_scene;

/// Only a thumbnail of the authenticated viewer's last played item. The
/// caller supplies the observed history cursor, never a file or provider URL.
pub async fn get_stopped_alist_still(
    Path((room_id, cursor)): Path<(String, String)>,
    State(state): State<AppState>,
    request_meta: RequestMetadata,
    headers: HeaderMap,
    method: Method,
    RawQuery(query): RawQuery,
) -> Response {
    if method != Method::GET || query.is_some() {
        return still::bad_request();
    }
    still::respond_stopped(state, request_meta, headers, room_id, cursor).await
}

#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AlistIndexedPath {
    pub room_id: String,
    pub version: String,
    pub mode_name: String,
    pub url_index: u32,
}

#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AlistHlsResourcePath {
    pub room_id: String,
    pub version: String,
    pub mode_name: String,
    pub media_index: u32,
    pub resource_kind: String,
}

#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AlistSubtitlePath {
    pub room_id: String,
    pub version: String,
    pub mode_name: String,
    pub subtitle_index: u32,
}

impl PlaybackProviderHttpResponse for AlistFileStreamResponse {
    fn chunk(self) -> Option<synctv_proto::playback_provider::common::StreamChunk> {
        self.chunk
    }
}

impl PlaybackProviderHttpResponse for AlistTranscodedHlsManifestResponse {
    fn chunk(self) -> Option<synctv_proto::playback_provider::common::StreamChunk> {
        self.chunk
    }
}

impl PlaybackProviderHttpResponse for AlistTranscodedHlsResourceResponse {
    fn chunk(self) -> Option<synctv_proto::playback_provider::common::StreamChunk> {
        self.chunk
    }
}

impl PlaybackProviderHttpResponse for AlistSubtitleResponse {
    fn chunk(self) -> Option<synctv_proto::playback_provider::common::StreamChunk> {
        self.chunk
    }
}

impl PlaybackProviderHttpResponse for AlistThumbnailResponse {
    fn chunk(self) -> Option<synctv_proto::playback_provider::common::StreamChunk> {
        self.chunk
    }
}

#[cfg_attr(
    feature = "openapi",
    utoipa::path(
        get,
        path = "/api/playback-providers/{roomId}/alist/{version}/files/{modeName}/{urlIndex}",
        tag = "Alist Playback Provider",
        params(
            ("roomId" = String, Path),
            ("version" = String, Path),
            ("modeName" = String, Path),
            ("urlIndex" = u32, Path),
            ("X-Violet-Direct" = Option<String>, Header, description = "Set to 1 with Range bytes=0-0 to request a temporary browser playback URL"),
            ("X-Violet-Index" = Option<String>, Header, description = "Set to gzip or gzip-delta4 with Range bytes=0- to accept an MP4 prefix as application/gzip with X-Violet-Index-Range, X-Violet-Index-Validator, X-Violet-Index-Stamp and, when present on the source, X-Violet-Index-Last-Modified"),
            ("X-Violet-Index-Blocks" = Option<String>, Header, description = "With gzip-delta4, refs-v1 also accepts delta4-refs-v1 blocks that refer to earlier bytes of the same prefix. Check X-Violet-Index-Filter before decoding."),
            ("X-Violet-Still" = Option<String>, Header, description = "With account bearer auth and Range bytes=0-0, use 1/check for member cards or public/public-check for discovery cards. Match X-Violet-Frame on successful revalidation."),
            ("X-Violet-Target" = Option<String>, Header, description = "Current targetHash, required only for a dynamic AList still"),
            ("Range" = Option<String>, Header),
            ("sig" = String, Query),
            ("uid" = String, Query),
            ("exp" = i64, Query)
        ),
        responses(
            (status = 200, description = "Alist file stream, browser playback JSON or requested JPEG"),
            (status = 204, description = "Cached frame revalidated, or no browser playback URL or still available"),
            (status = 409, description = "No cached frame for the current grant"),
            (status = 503, description = "Temporarily unavailable, including busy still decoder slots"),
            (status = 403, description = "Still access denied"),
            (status = 401, description = "Authentication required", body = crate::openapi::GoogleRpcStatusSchema),
            (status = 404, description = "Playback provider resource not found", body = crate::openapi::GoogleRpcStatusSchema)
        )
    )
)]
pub fn get_alist_file_stream(
    Path(path): Path<AlistIndexedPath>,
    State(state): State<AppState>,
    request_meta: RequestMetadata,
    headers: HeaderMap,
    raw_query: RawQuery,
) -> impl futures::Future<Output = AppResult<axum::response::Response>> + Send + 'static {
    alist_file_stream(
        path,
        state,
        request_meta,
        headers,
        query(raw_query),
        Method::GET,
    )
}

#[cfg_attr(
    feature = "openapi",
    utoipa::path(
        head,
        path = "/api/playback-providers/{roomId}/alist/{version}/files/{modeName}/{urlIndex}",
        tag = "Alist Playback Provider",
        params(
            ("roomId" = String, Path),
            ("version" = String, Path),
            ("modeName" = String, Path),
            ("urlIndex" = u32, Path),
            ("sig" = String, Query),
            ("uid" = String, Query),
            ("exp" = i64, Query)
        ),
        responses(
            (status = 200, description = "Alist file stream metadata"),
            (status = 401, description = "Authentication required", body = crate::openapi::GoogleRpcStatusSchema),
            (status = 404, description = "Playback provider resource not found", body = crate::openapi::GoogleRpcStatusSchema)
        )
    )
)]
pub fn head_alist_file_stream(
    Path(path): Path<AlistIndexedPath>,
    State(state): State<AppState>,
    request_meta: RequestMetadata,
    headers: HeaderMap,
    raw_query: RawQuery,
) -> impl futures::Future<Output = AppResult<axum::response::Response>> + Send + 'static {
    alist_file_stream(
        path,
        state,
        request_meta,
        headers,
        query(raw_query),
        Method::HEAD,
    )
}

fn browser_direct_probe(headers: &HeaderMap, req: &GetAlistFileStreamRequest) -> bool {
    byte_probe(headers, req, "x-violet-direct")
}

const RENDER_SCOPE: &str = "x-violet-render-scope";

fn byte_probe(headers: &HeaderMap, req: &GetAlistFileStreamRequest, flag: &'static str) -> bool {
    !req.head
        && req.url_index == 0
        && matches!(
            req.mode_name.as_str(),
            "direct" | AlistProvider::WEB_MKV_HLS_MODE
        )
        && headers.get_all(flag).iter().eq(["1"])
        && headers.get_all(header::RANGE).iter().eq(["bytes=0-0"])
}

fn attach_render_scope(response: &mut Response, scope: Option<String>) {
    let Some(scope) = scope else { return };
    if response.status() != StatusCode::PARTIAL_CONTENT
        || !response.headers().contains_key(header::ETAG)
        || !response.headers().contains_key(header::LAST_MODIFIED)
        || !response
            .headers()
            .get(header::CONTENT_RANGE)
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.strip_prefix("bytes 0-0/"))
            .and_then(|total| total.parse::<u64>().ok())
            .is_some_and(|total| total > 0)
    {
        return;
    }
    if let Ok(value) = HeaderValue::from_str(&scope) {
        response.headers_mut().insert(RENDER_SCOPE, value);
        response.headers_mut().insert(
            header::CACHE_CONTROL,
            HeaderValue::from_static("private, no-store"),
        );
    }
}

// Early response headers require a client that can recover a missing tail.
// Keep ordinary players, probes and all other modes on the default path.
fn streaming_window(headers: &HeaderMap, req: &GetAlistFileStreamRequest) -> bool {
    let Some(range) = req.range.as_deref() else {
        return false;
    };
    if req.head
        || req.mode_name != "direct"
        || req.url_index != 0
        || [
            "x-violet-direct",
            "x-violet-still",
            "x-violet-index",
            "x-violet-index-blocks",
        ]
        .iter()
        .any(|&name| headers.contains_key(name))
        || !headers.get_all("x-violet-window").iter().eq(["stream"])
        || !headers.get_all(header::RANGE).iter().eq([range])
    {
        return false;
    }
    let Some((first, last)) = range.strip_prefix("bytes=").and_then(|s| s.split_once('-')) else {
        return false;
    };
    let (Ok(start), Ok(end)) = (first.parse::<u64>(), last.parse::<u64>()) else {
        return false;
    };
    !first.starts_with('+') && !last.starts_with('+') && end >= start && end - start < 1024 * 1024
}

fn vary_direct(mut response: Response) -> Response {
    response
        .headers_mut()
        .append(header::VARY, HeaderValue::from_static("X-Violet-Direct"));
    response
        .headers_mut()
        .append(header::VARY, HeaderValue::from_static("X-Violet-Still"));
    response
        .headers_mut()
        .append(header::VARY, HeaderValue::from_static("X-Violet-Index"));
    response.headers_mut().append(
        header::VARY,
        HeaderValue::from_static("X-Violet-Index-Blocks"),
    );
    response
        .headers_mut()
        .append(header::VARY, HeaderValue::from_static("X-Violet-Window"));
    response.headers_mut().append(
        header::VARY,
        HeaderValue::from_static("X-Violet-Render-Scope"),
    );
    response
}

fn browser_direct_response(candidate: Option<(String, String)>) -> Response {
    let mut response = match candidate {
        Some((url, format)) => {
            Json(serde_json::json!({ "url": url, "format": format })).into_response()
        }
        None => StatusCode::NO_CONTENT.into_response(),
    };
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    vary_direct(response)
}

async fn alist_file_stream(
    path: AlistIndexedPath,
    state: AppState,
    request_meta: RequestMetadata,
    headers: HeaderMap,
    query_string: String,
    method: Method,
) -> AppResult<axum::response::Response> {
    let (sig, uid, rid, exp) = signed_query_fields(&query_string, &path.room_id)
        .map_err(crate::http::error::map_api_error)?;
    let req = GetAlistFileStreamRequest {
        version: path.version,
        mode_name: path.mode_name,
        url_index: path.url_index,
        sig,
        uid,
        rid,
        exp,
        range: range_header(&headers).map_err(crate::http::error::map_api_error)?,
        head: method == Method::HEAD,
    };
    if headers.contains_key("x-violet-still") {
        return Ok(still::respond(state, request_meta, headers, req).await);
    }
    if browser_direct_probe(&headers, &req) {
        let executor = state.shared_api_runtime.request_executor.clone();
        let candidate = executor
            .execute_public_with_control(
                &request_meta.0,
                EndpointRateLimitCategory::Streaming,
                move |control| async move {
                    synctv_api_common::playback_provider::alist::get_alist_browser_direct_link(
                        alist_deps(&state, Some(&control)),
                        req,
                    )
                    .await
                },
            )
            .await
            .map_err(crate::http::error::map_api_error)?;
        return Ok(browser_direct_response(candidate));
    }
    let accept_index = mp4_index::requested(&headers, &req);
    let window = streaming_window(&headers, &req);
    let render_probe = byte_probe(&headers, &req, RENDER_SCOPE);
    let state_for_stream = state.clone();
    let (mut response, scope) =
        stream_http_response_with_metadata::<AlistFileStreamResponse, _, _>(
            state,
            request_meta,
            method,
            move |request_control| {
                let state = state_for_stream;
                async move {
                    synctv_api_common::playback_provider::alist::open_alist_file_stream(
                        alist_deps(&state, Some(&request_control)),
                        req,
                        window,
                        render_probe,
                    )
                    .await
                }
                .boxed()
            },
        )
        .await?;
    attach_render_scope(&mut response, scope);
    Ok(vary_direct(if let Some(encoding) = accept_index {
        mp4_index::negotiate(response, encoding).await
    } else {
        response
    }))
}

#[cfg_attr(
    feature = "openapi",
    utoipa::path(
        get,
        path = "/api/playback-providers/{roomId}/alist/{version}/transcoded-hls-manifests/{modeName}/{urlIndex}",
        tag = "Alist Playback Provider",
        params(
            ("roomId" = String, Path),
            ("version" = String, Path),
            ("modeName" = String, Path),
            ("urlIndex" = u32, Path),
            ("sig" = String, Query),
            ("uid" = String, Query),
            ("exp" = i64, Query)
        ),
        responses(
            (status = 200, description = "Alist transcoded HLS manifest"),
            (status = 401, description = "Authentication required", body = crate::openapi::GoogleRpcStatusSchema),
            (status = 404, description = "Playback provider resource not found", body = crate::openapi::GoogleRpcStatusSchema)
        )
    )
)]
pub async fn get_alist_transcoded_hls_manifest(
    Path(path): Path<AlistIndexedPath>,
    State(state): State<AppState>,
    request_meta: RequestMetadata,
    raw_query: RawQuery,
) -> AppResult<axum::response::Response> {
    let query_string = query(raw_query);
    let (sig, uid, rid, exp) = signed_query_fields(&query_string, &path.room_id)
        .map_err(crate::http::error::map_api_error)?;
    let req = GetAlistTranscodedHlsManifestRequest {
        version: path.version,
        mode_name: path.mode_name,
        url_index: path.url_index,
        sig,
        uid,
        rid,
        exp,
    };
    let state_for_stream = state.clone();
    stream_http_response::<AlistTranscodedHlsManifestResponse, _>(
        state,
        request_meta,
        Method::GET,
        move |request_control| {
            let state = state_for_stream;
            async move {
                synctv_api_common::playback_provider::alist::get_alist_transcoded_hls_manifest(
                    alist_deps(&state, Some(&request_control)),
                    req,
                )
                .await
            }
            .boxed()
        },
    )
    .await
}

#[cfg_attr(
    feature = "openapi",
    utoipa::path(
        get,
        path = "/api/playback-providers/{roomId}/alist/{version}/transcoded-hls-resources/{modeName}/{mediaIndex}/{resourceKind}",
        tag = "Alist Playback Provider",
        params(
            ("roomId" = String, Path),
            ("version" = String, Path), ("modeName" = String, Path), ("mediaIndex" = u32, Path), ("resourceKind" = String, Path),
            ("targetUrl" = String, Query),
            ("sig" = String, Query),
            ("uid" = String, Query),
            ("exp" = i64, Query)
        ),
        responses(
            (status = 200, description = "Alist transcoded HLS resource"),
            (status = 400, description = "Invalid targetUrl", body = crate::openapi::GoogleRpcStatusSchema),
            (status = 401, description = "Authentication required", body = crate::openapi::GoogleRpcStatusSchema)
        )
    )
)]
pub fn get_alist_transcoded_hls_resource(
    Path(path): Path<AlistHlsResourcePath>,
    State(state): State<AppState>,
    request_meta: RequestMetadata,
    headers: HeaderMap,
    raw_query: RawQuery,
) -> impl futures::Future<Output = AppResult<axum::response::Response>> + Send + 'static {
    alist_transcoded_hls_resource(
        path,
        state,
        request_meta,
        headers,
        query(raw_query),
        Method::GET,
    )
}

#[cfg_attr(
    feature = "openapi",
    utoipa::path(
        head,
        path = "/api/playback-providers/{roomId}/alist/{version}/transcoded-hls-resources/{modeName}/{mediaIndex}/{resourceKind}",
        tag = "Alist Playback Provider",
        params(
            ("roomId" = String, Path),
            ("version" = String, Path), ("modeName" = String, Path), ("mediaIndex" = u32, Path), ("resourceKind" = String, Path),
            ("targetUrl" = String, Query),
            ("sig" = String, Query),
            ("uid" = String, Query),
            ("exp" = i64, Query)
        ),
        responses(
            (status = 200, description = "Alist transcoded HLS resource metadata"),
            (status = 400, description = "Invalid targetUrl", body = crate::openapi::GoogleRpcStatusSchema),
            (status = 401, description = "Authentication required", body = crate::openapi::GoogleRpcStatusSchema)
        )
    )
)]
pub fn head_alist_transcoded_hls_resource(
    Path(path): Path<AlistHlsResourcePath>,
    State(state): State<AppState>,
    request_meta: RequestMetadata,
    headers: HeaderMap,
    raw_query: RawQuery,
) -> impl futures::Future<Output = AppResult<axum::response::Response>> + Send + 'static {
    alist_transcoded_hls_resource(
        path,
        state,
        request_meta,
        headers,
        query(raw_query),
        Method::HEAD,
    )
}

async fn alist_transcoded_hls_resource(
    path: AlistHlsResourcePath,
    state: AppState,
    request_meta: RequestMetadata,
    headers: HeaderMap,
    query_string: String,
    method: Method,
) -> AppResult<axum::response::Response> {
    let (sig, uid, rid, exp) = signed_query_fields(&query_string, &path.room_id)
        .map_err(crate::http::error::map_api_error)?;
    let req = GetAlistTranscodedHlsResourceRequest {
        version: path.version,
        target_url: target_url(&query_string).map_err(crate::http::error::map_api_error)?,
        sig,
        uid,
        rid,
        exp,
        range: range_header(&headers).map_err(crate::http::error::map_api_error)?,
        head: method == Method::HEAD,
        mode_name: path.mode_name,
        media_index: path.media_index,
        resource_kind: alist_hls_resource_kind(&path.resource_kind)?,
    };
    let state_for_stream = state.clone();
    stream_http_response::<AlistTranscodedHlsResourceResponse, _>(
        state,
        request_meta,
        method,
        move |request_control| {
            let state = state_for_stream;
            async move {
                synctv_api_common::playback_provider::alist::get_alist_transcoded_hls_resource(
                    alist_deps(&state, Some(&request_control)),
                    req,
                )
                .await
            }
            .boxed()
        },
    )
    .await
}

#[cfg_attr(
    feature = "openapi",
    utoipa::path(
        get,
        path = "/api/playback-providers/{roomId}/alist/{version}/subtitles/{modeName}/{subtitleIndex}",
        tag = "Alist Playback Provider",
        params(
            ("roomId" = String, Path),
            ("version" = String, Path),
            ("modeName" = String, Path),
            ("subtitleIndex" = u32, Path),
            ("sig" = String, Query),
            ("uid" = String, Query),
            ("exp" = i64, Query)
        ),
        responses(
            (status = 200, description = "Alist subtitle"),
            (status = 401, description = "Authentication required", body = crate::openapi::GoogleRpcStatusSchema),
            (status = 404, description = "Playback provider resource not found", body = crate::openapi::GoogleRpcStatusSchema)
        )
    )
)]
pub async fn get_alist_subtitle(
    Path(path): Path<AlistSubtitlePath>,
    State(state): State<AppState>,
    request_meta: RequestMetadata,
    raw_query: RawQuery,
) -> AppResult<axum::response::Response> {
    let query_string = query(raw_query);
    let (sig, uid, rid, exp) = signed_query_fields(&query_string, &path.room_id)
        .map_err(crate::http::error::map_api_error)?;
    let req = GetAlistSubtitleRequest {
        version: path.version,
        mode_name: path.mode_name,
        subtitle_index: path.subtitle_index,
        sig,
        uid,
        rid,
        exp,
    };
    let state_for_stream = state.clone();
    stream_http_response::<AlistSubtitleResponse, _>(
        state,
        request_meta,
        Method::GET,
        move |request_control| {
            let state = state_for_stream;
            async move {
                synctv_api_common::playback_provider::alist::get_alist_subtitle(
                    alist_deps(&state, Some(&request_control)),
                    req,
                )
                .await
            }
            .boxed()
        },
    )
    .await
}

#[cfg_attr(
    feature = "openapi",
    utoipa::path(
        get,
        path = "/api/playback-providers/{roomId}/alist/{version}/thumbnail",
        tag = "Alist Playback Provider",
        params(
            ("roomId" = String, Path),
            ("version" = String, Path),
            ("sig" = String, Query),
            ("uid" = String, Query),
            ("exp" = i64, Query)
        ),
        responses(
            (status = 200, description = "Alist thumbnail"),
            (status = 401, description = "Authentication required", body = crate::openapi::GoogleRpcStatusSchema),
            (status = 404, description = "Playback provider resource not found", body = crate::openapi::GoogleRpcStatusSchema)
        )
    )
)]
pub async fn get_alist_thumbnail(
    Path((room_id, version)): Path<(String, String)>,
    State(state): State<AppState>,
    request_meta: RequestMetadata,
    raw_query: RawQuery,
) -> AppResult<axum::response::Response> {
    let query_string = query(raw_query);
    let (sig, uid, rid, exp) =
        signed_query_fields(&query_string, &room_id).map_err(crate::http::error::map_api_error)?;
    let req = GetAlistThumbnailRequest {
        version,
        sig,
        uid,
        rid,
        exp,
    };
    let state_for_stream = state.clone();
    stream_http_response::<AlistThumbnailResponse, _>(
        state,
        request_meta,
        Method::GET,
        move |request_control| {
            let state = state_for_stream;
            async move {
                synctv_api_common::playback_provider::alist::get_alist_thumbnail(
                    alist_deps(&state, Some(&request_control)),
                    req,
                )
                .await
            }
            .boxed()
        },
    )
    .await
}

fn alist_hls_resource_kind(value: &str) -> AppResult<i32> {
    match value {
        "media" => Ok(AlistHlsResourceKind::Media as i32),
        "manifest" => Ok(AlistHlsResourceKind::Manifest as i32),
        _ => Err(crate::http::error::map_api_error(
            synctv_api_common::impls::ApiError::InvalidInput(
                "Invalid Alist HLS resource kind".to_string(),
            ),
        )),
    }
}

fn alist_deps<'a>(
    state: &'a AppState,
    request_control: Option<&'a synctv_core::provider::ExecutionControl>,
) -> synctv_api_common::playback_provider::alist::AlistPlaybackProviderDeps<'a> {
    synctv_api_common::playback_provider::alist::AlistPlaybackProviderDeps {
        playback_provider_service: &state.shared_api_runtime.alist_playback_provider_service,
        runtime: super::playback_provider_api_runtime(state),
        request_control,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn direct_probe_requires_opt_in_and_exact_file_range() {
        let mut headers = HeaderMap::new();
        let mut req = GetAlistFileStreamRequest {
            mode_name: "direct".into(),
            ..Default::default()
        };
        headers.insert(header::RANGE, HeaderValue::from_static("bytes=0-0"));
        assert!(!browser_direct_probe(&headers, &req));
        headers.insert("x-violet-direct", HeaderValue::from_static("1"));
        assert!(browser_direct_probe(&headers, &req));
        req.mode_name = "violet_mkv".into();
        assert!(browser_direct_probe(&headers, &req));
        req.head = true;
        assert!(!browser_direct_probe(&headers, &req));
        req.head = false;
        req.url_index = 1;
        assert!(!browser_direct_probe(&headers, &req));
        req.url_index = 0;
        req.mode_name = "transcoded".into();
        assert!(!browser_direct_probe(&headers, &req));
        req.mode_name = "direct".into();
        headers.append(header::RANGE, HeaderValue::from_static("bytes=0-"));
        assert!(!browser_direct_probe(&headers, &req));
        headers.remove(header::RANGE);
        assert!(!browser_direct_probe(&headers, &req));
    }

    #[test]
    fn render_scope_requires_an_explicit_probe_and_validated_byte() {
        let req = GetAlistFileStreamRequest {
            mode_name: "violet_mkv".into(),
            ..Default::default()
        };
        let mut headers = HeaderMap::new();
        headers.insert(header::RANGE, HeaderValue::from_static("bytes=0-0"));
        assert!(!byte_probe(&headers, &req, RENDER_SCOPE));
        headers.insert(RENDER_SCOPE, HeaderValue::from_static("1"));
        assert!(byte_probe(&headers, &req, RENDER_SCOPE));
        assert!(!browser_direct_probe(&headers, &req));
        headers.append(RENDER_SCOPE, HeaderValue::from_static("1"));
        assert!(!byte_probe(&headers, &req, RENDER_SCOPE));
        let scope = Some("9".repeat(64));
        let mut response = StatusCode::PARTIAL_CONTENT.into_response();
        response.headers_mut().insert(
            header::CONTENT_RANGE,
            HeaderValue::from_static("bytes 0-0/55"),
        );
        attach_render_scope(&mut response, scope.clone());
        assert!(!response.headers().contains_key(RENDER_SCOPE));
        response
            .headers_mut()
            .insert(header::ETAG, HeaderValue::from_static("test"));
        response.headers_mut().insert(
            header::LAST_MODIFIED,
            HeaderValue::from_static("Wed, 21 Oct 2015 07:28:00 GMT"),
        );
        *response.status_mut() = StatusCode::FORBIDDEN;
        attach_render_scope(&mut response, scope.clone());
        assert!(!response.headers().contains_key(RENDER_SCOPE));
        *response.status_mut() = StatusCode::PARTIAL_CONTENT;
        attach_render_scope(&mut response, None);
        assert!(!response.headers().contains_key(RENDER_SCOPE));
        attach_render_scope(&mut response, scope);
        assert_eq!(response.headers()[RENDER_SCOPE], "9".repeat(64));
        assert_eq!(
            response.headers()[header::CACHE_CONTROL],
            "private, no-store"
        );
    }

    #[test]
    fn only_explicit_bounded_original_gets_can_stream_early() {
        let mut req = GetAlistFileStreamRequest {
            mode_name: "direct".into(),
            range: Some("bytes=131072-1179647".into()),
            ..Default::default()
        };
        let mut h = HeaderMap::new();
        h.insert(
            header::RANGE,
            HeaderValue::from_static("bytes=131072-1179647"),
        );
        assert!(!streaming_window(&h, &req));
        h.insert("x-violet-window", HeaderValue::from_static("stream"));
        assert!(streaming_window(&h, &req));
        for key in [
            "range",
            "x-violet-window",
            "x-violet-index",
            "x-violet-index-blocks",
            "x-violet-still",
            "x-violet-direct",
        ] {
            let mut mixed = h.clone();
            mixed.append(key, HeaderValue::from_static("stream"));
            assert!(!streaming_window(&mixed, &req));
        }
        req.head = true;
        assert!(!streaming_window(&h, &req));
        req.head = false;
        req.mode_name = "violet_mkv".into();
        assert!(!streaming_window(&h, &req));
        req.mode_name = "direct".into();
        req.url_index = 1;
        assert!(!streaming_window(&h, &req));
        req.url_index = 0;
        for value in [
            "bytes=0-",
            "bytes=1-0",
            "bytes=0-3,7-8",
            "bytes=0-1048576",
            "bytes=-2",
            "bytes=1-18446744073709551616",
        ] {
            req.range = Some(value.into());
            h.insert(header::RANGE, HeaderValue::from_static(value));
            assert!(!streaming_window(&h, &req));
        }
    }

    #[tokio::test]
    async fn direct_responses_are_private_and_distinct_from_media() -> anyhow::Result<()> {
        let url = "https://cdn.example.test/video";
        let direct = browser_direct_response(Some((url.into(), "mp4".into())));
        let empty = browser_direct_response(None);
        let media = vary_direct(StatusCode::PARTIAL_CONTENT.into_response());
        for response in [&direct, &empty, &media] {
            assert_eq!(response.headers()[header::VARY], "X-Violet-Direct");
        }
        for response in [&direct, &empty] {
            assert_eq!(
                response.headers()[header::CACHE_CONTROL],
                "private, no-store"
            );
        }
        assert_eq!(empty.status(), StatusCode::NO_CONTENT);
        assert_eq!(direct.status(), StatusCode::OK);
        assert_eq!(direct.headers()[header::CONTENT_TYPE], "application/json");
        let body = axum::body::to_bytes(direct.into_body(), 1024).await?;
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body)?,
            serde_json::json!({ "url": url, "format": "mp4" })
        );
        Ok(())
    }
}
