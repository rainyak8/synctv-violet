use futures::StreamExt;
use synctv_core::provider::{AlistFileStreamRequest, ExecutionControl, ProviderStore};
use synctv_core::service::AlistPlaybackProviderService;
use synctv_proto::playback_provider::alist::{
    AlistFileStreamResponse, AlistHlsResourceKind, AlistSubtitleResponse, AlistThumbnailResponse,
    AlistTranscodedHlsManifestResponse, AlistTranscodedHlsResourceResponse,
    GetAlistFileStreamRequest, GetAlistSubtitleRequest, GetAlistThumbnailRequest,
    GetAlistTranscodedHlsManifestRequest, GetAlistTranscodedHlsResourceRequest,
};

use super::common::{
    HasPlaybackProviderAccessFields, HlsRewriteSigning, PlaybackProviderAccessRequest,
    PlaybackProviderApiRuntime, PlaybackTransportExecutorDeps, ProxyRead, forward_playback_action,
    playback_provider_route_base, playback_transport_action_to_chunk_stream,
    verify_playback_provider_access_with_deps,
};
use crate::impls::ApiError;

mod render_scope;
pub(crate) mod still_history;

const PROVIDER: &str = synctv_core::provider::AlistProvider::NAME;

pub struct AlistPlaybackProviderDeps<'a> {
    pub playback_provider_service: &'a AlistPlaybackProviderService,
    pub runtime: PlaybackProviderApiRuntime<'a>,
    pub request_control: Option<&'a ExecutionControl>,
}

pub type AlistFileStreamResponseStream = std::pin::Pin<
    Box<dyn futures::Stream<Item = Result<AlistFileStreamResponse, ApiError>> + Send + 'static>,
>;
pub type AlistTranscodedHlsManifestResponseStream = std::pin::Pin<
    Box<
        dyn futures::Stream<Item = Result<AlistTranscodedHlsManifestResponse, ApiError>>
            + Send
            + 'static,
    >,
>;
pub type AlistTranscodedHlsResourceResponseStream = std::pin::Pin<
    Box<
        dyn futures::Stream<Item = Result<AlistTranscodedHlsResourceResponse, ApiError>>
            + Send
            + 'static,
    >,
>;
pub type AlistSubtitleResponseStream = std::pin::Pin<
    Box<dyn futures::Stream<Item = Result<AlistSubtitleResponse, ApiError>> + Send + 'static>,
>;
pub type AlistThumbnailResponseStream = std::pin::Pin<
    Box<dyn futures::Stream<Item = Result<AlistThumbnailResponse, ApiError>> + Send + 'static>,
>;

async fn execute_alist_action_with_auth_retry<F, Fut>(
    deps: &AlistPlaybackProviderDeps<'_>,
    store: std::sync::Arc<dyn synctv_core::provider::ProviderStore>,
    version: &str,
    executor_deps: PlaybackTransportExecutorDeps<'_>,
    read: ProxyRead,
    mut action: F,
) -> Result<super::common::PlaybackProviderChunkStream, ApiError>
where
    F: FnMut(std::sync::Arc<dyn synctv_core::provider::ProviderStore>) -> Fut,
    Fut: std::future::Future<
            Output = Result<synctv_core::provider::PlaybackTransportAction, ApiError>,
        >,
{
    retry_alist_upstream_auth(
        || {
            let action = action(store.clone());
            async move {
                let action = action.await?;
                forward_playback_action(executor_deps, action, read).await
            }
        },
        || {
            let store = store.clone();
            async move {
                deps.playback_provider_service
                    .invalidate_playback_access(version, store, deps.request_control)
                    .await
                    .map_err(ApiError::from)
            }
        },
    )
    .await
}

async fn retry_alist_upstream_auth<E, EFut, I, IFut>(
    mut execute: E,
    mut invalidate: I,
) -> Result<super::common::PlaybackProviderChunkStream, ApiError>
where
    E: FnMut() -> EFut,
    EFut:
        std::future::Future<Output = Result<super::common::PlaybackProviderChunkStream, ApiError>>,
    I: FnMut() -> IFut,
    IFut: std::future::Future<Output = Result<(), ApiError>>,
{
    for attempt in 0..2 {
        match execute().await {
            Ok(mut stream) => {
                let first = stream.next().await;
                let upstream_auth_failure = matches!(
                    first,
                    Some(Ok(ref chunk)) if matches!(chunk.status, 401 | 403)
                );
                if upstream_auth_failure && attempt == 0 {
                    invalidate().await?;
                    continue;
                }
                return Ok(match first {
                    Some(first) => {
                        Box::pin(futures::stream::once(async move { first }).chain(stream))
                    }
                    None => stream,
                });
            }
            Err(ApiError::Authentication(_)) if attempt == 0 => {
                invalidate().await?;
            }
            Err(error) => return Err(error),
        }
    }
    Err(ApiError::Authentication(
        "Alist rejected the refreshed playback resource".to_string(),
    ))
}

async fn verify_alist_file_access(
    deps: &AlistPlaybackProviderDeps<'_>,
    req: &GetAlistFileStreamRequest,
) -> Result<std::sync::Arc<dyn ProviderStore>, ApiError> {
    crate::impls::validate_proto_request(req)?;
    let (store, _) = verify_alist_access(
        deps,
        PlaybackProviderAccessRequest {
            version: &req.version,
            resource: format!("files/{}/{}", req.mode_name, req.url_index),
            signature: &req.sig,
            user_id: &req.uid,
            room_id: &req.rid,
            expires_at: req.exp,
            target_url: None,
        },
    )
    .await?;
    Ok(store)
}

/// Both surfaces require a signed-in room member. Discovery cards additionally
/// require the room to be public and unrestricted, even during a shared fill.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AlistStillScope {
    Member,
    PublicCard,
}

pub struct AlistStillGrant {
    pub key: [u8; 32],
    pub played_seconds: f64,
    pub matroska: bool,
}

/// Internal only. Do not serialize or log the temporary file grant.
pub struct StoppedAlistStill {
    pub signed_file: String,
    pub target: Option<String>,
    pub cursor: i64,
    pub name: String,
}

// The room writes a history cursor on selection, even before playback begins.
// Require saved progress as well for a paused item. This never selects a
// previous entry: the caller still verifies the current resource and viewer.
fn still_matches_playback(state: &synctv_core::models::RoomPlaybackState, generation: i64) -> bool {
    state.playback_generation == generation
        && (state.is_playing
            || (state.history_cursor_id.is_some_and(|id| id > 0)
                && state.position.is_finite()
                && state.position > 0.0))
}

/// A still is a representation of the current file. Re-authorize the signed
/// file and its library item even when no video bytes need to be fetched.
pub async fn authorize_alist_still(
    deps: AlistPlaybackProviderDeps<'_>,
    req: &GetAlistFileStreamRequest,
    viewer: synctv_core::models::UserId,
    expected_target: Option<&str>,
    scope: AlistStillScope,
    stopped_cursor: Option<i64>,
) -> Result<AlistStillGrant, ApiError> {
    use sha2::{Digest, Sha256};
    use synctv_core::models::{
        MediaSourceConfig, PlaylistSourceConfig, ProviderTarget, SourceProvider,
        media::{AlistPlaybackMediaLocator, PlaybackAlistMedia, PlaybackMediaProvider},
    };
    use synctv_core::provider::{ProviderStoreExt, VersionedPlayback};

    let denied = || ApiError::Authorization("Still unavailable".into());
    let store = verify_alist_file_access(&deps, req).await?;
    let mapping = store
        .get::<VersionedPlayback>(&format!("v:{}", req.version))
        .await
        .map_err(|_| denied())?
        .ok_or_else(denied)?;
    if mapping.is_expired() {
        return Err(denied());
    }
    let context = mapping.playback_context.ok_or_else(denied)?;
    let codec = deps.runtime.public_id_codec;
    // Guest playback grants are signed for the room owner. The account
    // making this request must independently authenticate as the signer.
    if codec.decode_user_id(&req.uid).map_err(|_| denied())? != viewer {
        return Err(denied());
    }
    let room_id = codec.decode_room_id(&req.rid).map_err(|_| denied())?;
    let services = deps.runtime.playback_transport_services;
    let rooms = &services.room_service;
    if room_id != context.room_id {
        return Err(denied());
    }
    let state = if let Some(cursor) = stopped_cursor {
        still_history::selected_history(&deps, viewer, room_id, scope, cursor).await?
    } else {
        still_history::authorize_room(&deps, viewer, room_id, scope).await?;
        rooms.get_playback_state(&room_id).await?
    };
    if !still_matches_playback(&state, context.playback_generation) {
        return Err(denied());
    }
    let selected_at = if stopped_cursor.is_none() && state.history_cursor_id.is_some() {
        Some(
            still_history::current_selection(&deps, &state)
                .await?
                .created_at,
        )
    } else {
        None // A stopped cursor already checks its source in selected_history.
    };
    let file = mapping
        .result
        .playback_infos
        .get("direct")
        .and_then(|info| info.medias.first())
        .ok_or_else(denied)?;
    let PlaybackMediaProvider::Alist(PlaybackAlistMedia::Direct {
        locator,
        resource: AlistPlaybackMediaLocator::File,
        ..
    }) = &file.provider
    else {
        return Err(denied());
    };
    let target_hash = state.target_hash()?;
    let (version, owner, instance) = match (
        state.playing_media_id,
        state.playing_playlist_id,
        &state.target,
        expected_target,
    ) {
        (Some(id), _, None, None) => {
            let item = rooms
                .media_service()
                .get_room_media(&room_id, &id)
                .await?
                .ok_or_else(denied)?;
            rooms.ensure_client_usable_media(&item).await?;
            if let Some(parent) = item.playlist_id {
                let playlist = rooms
                    .playlist_service()
                    .get_room_playlist(&room_id, &parent)
                    .await?
                    .ok_or_else(denied)?;
                rooms.ensure_client_usable_playlist(&playlist).await?;
                if playlist.is_dynamic() || !playlist.is_accessible_to(Some(viewer)) {
                    return Err(denied());
                }
            }
            let MediaSourceConfig::Alist(source) = &item.source_config else {
                return Err(denied());
            };
            if selected_at.is_some_and(|date| item.updated_at > date)
                || source.server_id != locator.server_id
                || source.path != locator.path
                || source.password != locator.password
            {
                return Err(denied());
            }
            (item.version, item.creator_id, item.provider_instance_name)
        }
        (None, Some(id), Some(ProviderTarget::Alist(target)), Some(hash))
            if hash == target_hash =>
        {
            let playlist = rooms
                .playlist_service()
                .get_room_playlist(&room_id, &id)
                .await?
                .ok_or_else(denied)?;
            rooms.ensure_client_usable_playlist(&playlist).await?;
            let Some(PlaylistSourceConfig::Alist(source)) = &playlist.source_config else {
                return Err(denied());
            };
            // The playlist detail API exposes metadata even to members who
            // cannot browse the contents. Check the actual browse policy.
            if selected_at.is_some_and(|date| playlist.updated_at > date)
                || !playlist.is_accessible_to(Some(viewer))
                || playlist.source_provider != Some(SourceProvider::Alist)
                || !matches_dynamic_file(source, &target.relative_path, locator)
            {
                return Err(denied());
            }
            (
                playlist.version,
                playlist.creator_id,
                playlist.provider_instance_name,
            )
        }
        _ => return Err(denied()),
    };
    if owner != context.resource_owner_id {
        return Err(denied());
    }
    let shared = synctv_core::provider::AlistProvider::is_shared_server(&locator.server_id);
    if !shared {
        if owner != Some(locator.credential_owner_id) {
            return Err(denied());
        }
        let binding = services
            .provider_access_service
            .alist_binding(
                locator.credential_owner_id,
                &locator.server_id,
                synctv_core::models::normalize_provider_instance_name(instance.as_deref()),
                deps.request_control,
            )
            .await
            .map_err(|_| denied())?;
        if binding.server_id != locator.server_id
            || binding.credential_revision != locator.credential_revision
            || binding.provider_instance_name != locator.provider_instance_name
        {
            return Err(denied());
        }
    }
    if shared || req.mode_name == synctv_core::provider::AlistProvider::WEB_MKV_HLS_MODE {
        // Recheck compatibility and shared-binding scopes even on hits.
        deps.playback_provider_service
            .file_stream_action(
                &req.version,
                &req.mode_name,
                req.url_index as usize,
                req.range.as_deref(),
                store,
                deps.request_control,
            )
            .await
            .map_err(|_| denied())?;
    }
    // Playback versions and signatures rotate on every snapshot. Store only
    // an opaque key. A stop advances the generation, but leaves the same
    // playback cursor. Reuse its pixels only after revalidating all access.
    let identity = serde_json::to_vec(&(
        room_id,
        viewer,
        state.history_cursor_id,
        state
            .history_cursor_id
            .is_none()
            .then_some(context.playback_generation),
        state.playing_media_id,
        state.playing_playlist_id,
        target_hash,
        version,
        &locator.server_id,
        &locator.path,
        locator.credential_owner_id,
        &locator.credential_revision,
        &file.p2p_swarm_id,
    ))
    .map_err(|_| denied())?;
    Ok(AlistStillGrant {
        key: Sha256::digest(identity).into(),
        played_seconds: state.computed_position(),
        matroska: locator.path.rsplit_once('.').is_some_and(|(_, ext)| {
            ext.eq_ignore_ascii_case("mkv") || ext.eq_ignore_ascii_case("webm")
        }),
    })
}

fn matches_dynamic_file(
    source: &synctv_core::models::AlistPlaylistSourceConfig,
    relative: &str,
    locator: &synctv_core::models::media::AlistPlaybackLocator,
) -> bool {
    // Same convention as AlistProvider::resolve_item. Compare the existing
    // server-side locator only; never resolve a client-provided path.
    !synctv_core::provider::AlistProvider::is_shared_server(&source.server_id)
        && source.server_id == locator.server_id
        && source.password == locator.password
        && relative.starts_with('/')
        && synctv_core::validation::validate_path_for_traversal(relative).is_ok()
        && locator.path.strip_prefix(source.path.trim_end_matches('/')) == Some(relative)
}

pub async fn get_alist_browser_direct_link(
    deps: AlistPlaybackProviderDeps<'_>,
    req: GetAlistFileStreamRequest,
) -> Result<Option<(String, String)>, ApiError> {
    let store = verify_alist_file_access(&deps, &req).await?;
    // Only resolution is optional. Keep signature, room and generation failures
    // intact, and never return an upstream error containing a private URL.
    Ok(deps
        .playback_provider_service
        .browser_direct_link(
            AlistFileStreamRequest {
                version: &req.version,
                mode_name: &req.mode_name,
                url_index: req.url_index as usize,
                range_header: req.range.as_deref(),
            },
            store,
            deps.request_control,
        )
        .await
        .unwrap_or_default())
}

pub async fn get_alist_file_stream(
    deps: AlistPlaybackProviderDeps<'_>,
    req: GetAlistFileStreamRequest,
) -> Result<AlistFileStreamResponseStream, ApiError> {
    get_alist_file_stream_with_window(deps, req, false).await
}

/// Only the signed HTTP file reader can opt into partial delivery. The choice
/// is local to the proxy and must never be forwarded as a provider header.
pub async fn get_alist_file_stream_with_window(
    deps: AlistPlaybackProviderDeps<'_>,
    req: GetAlistFileStreamRequest,
    stream_window: bool,
) -> Result<AlistFileStreamResponseStream, ApiError> {
    open_alist_file_stream(deps, req, stream_window, false)
        .await
        .map(|(stream, _)| stream)
}

/// A render scope partitions derived video output. It never grants access to
/// media and is useful only in conjunction with fresh source validators.
pub async fn open_alist_file_stream(
    deps: AlistPlaybackProviderDeps<'_>,
    req: GetAlistFileStreamRequest,
    stream_window: bool,
    render_probe: bool,
) -> Result<(AlistFileStreamResponseStream, Option<String>), ApiError> {
    let store = verify_alist_file_access(&deps, &req).await?;
    let scope = if render_probe {
        render_scope::lookup(&deps, &req, &store).await
    } else {
        None
    };
    let read = if stream_window && !req.head && req.mode_name == "direct" && req.url_index == 0 {
        ProxyRead::StreamingWindow
    } else {
        ProxyRead::normal(req.head)
    };
    let stream = Box::pin(execute_alist_action_with_auth_retry(
        &deps,
        store,
        &req.version,
        deps.chunk_deps(),
        read,
        |store| async {
            deps.playback_provider_service
                .file_stream_action(
                    &req.version,
                    &req.mode_name,
                    req.url_index as usize,
                    req.range.as_deref(),
                    store,
                    deps.request_control,
                )
                .await
                .map_err(ApiError::from)
        },
    ))
    .await?;
    Ok((
        Box::pin(
            stream.map(|chunk| chunk.map(|chunk| AlistFileStreamResponse { chunk: Some(chunk) })),
        ),
        scope,
    ))
}

pub async fn get_alist_transcoded_hls_manifest(
    deps: AlistPlaybackProviderDeps<'_>,
    req: GetAlistTranscodedHlsManifestRequest,
) -> Result<AlistTranscodedHlsManifestResponseStream, ApiError> {
    crate::impls::validate_proto_request(&req)?;
    let (store, claims) = verify_alist_access(
        &deps,
        PlaybackProviderAccessRequest {
            version: &req.version,
            resource: format!(
                "transcoded-hls-manifests/{}/{}",
                req.mode_name, req.url_index
            ),
            signature: &req.sig,
            user_id: &req.uid,
            room_id: &req.rid,
            expires_at: req.exp,
            target_url: None,
        },
    )
    .await?;
    let segment_base = format!(
        "{}/{}/{}",
        playback_provider_route_base(&req.rid, "alist", &req.version, "transcoded-hls-resources"),
        urlencoding::encode(&req.mode_name),
        req.url_index
    );
    let resource = format!(
        "transcoded-hls-resources/{}/{}/*",
        req.mode_name, req.url_index
    );
    let stream = Box::pin(execute_alist_action_with_auth_retry(
        &deps,
        store,
        &req.version,
        deps.chunk_deps_with_hls(&segment_base, &claims, &resource),
        ProxyRead::Get,
        |store| async {
            deps.playback_provider_service
                .transcoded_hls_manifest_action(
                    &req.version,
                    &req.mode_name,
                    req.url_index as usize,
                    store,
                    deps.request_control,
                )
                .await
                .map_err(ApiError::from)
        },
    ))
    .await?;
    Ok(Box::pin(stream.map(|chunk| {
        chunk.map(|chunk| AlistTranscodedHlsManifestResponse { chunk: Some(chunk) })
    })))
}

pub async fn get_alist_transcoded_hls_resource(
    deps: AlistPlaybackProviderDeps<'_>,
    req: GetAlistTranscodedHlsResourceRequest,
) -> Result<AlistTranscodedHlsResourceResponseStream, ApiError> {
    crate::impls::validate_proto_request(&req)?;
    let kind = alist_hls_resource_kind(req.resource_kind)?;
    let kind_name = alist_hls_resource_kind_name(kind);
    let head = req.head;
    let (store, claims) = verify_alist_access(
        &deps,
        PlaybackProviderAccessRequest {
            version: &req.version,
            resource: format!(
                "transcoded-hls-resources/{}/{}/{kind_name}",
                req.mode_name, req.media_index
            ),
            signature: &req.sig,
            user_id: &req.uid,
            room_id: &req.rid,
            expires_at: req.exp,
            target_url: Some(&req.target_url),
        },
    )
    .await?;
    let segment_base = (kind == AlistHlsResourceKind::Manifest).then(|| {
        format!(
            "{}/{}/{}",
            playback_provider_route_base(
                &req.rid,
                "alist",
                &req.version,
                "transcoded-hls-resources"
            ),
            urlencoding::encode(&req.mode_name),
            req.media_index
        )
    });
    let resource = (kind == AlistHlsResourceKind::Manifest).then(|| {
        format!(
            "transcoded-hls-resources/{}/{}/*",
            req.mode_name, req.media_index
        )
    });
    let executor_deps = match (&segment_base, &resource) {
        (Some(segment_base), Some(resource)) => {
            deps.chunk_deps_with_hls(segment_base, &claims, resource)
        }
        _ => deps.chunk_deps(),
    };
    let stream = Box::pin(execute_alist_action_with_auth_retry(
        &deps,
        store,
        &req.version,
        executor_deps,
        ProxyRead::normal(head),
        |store| async {
            deps.playback_provider_service
                .transcoded_hls_resource_action(
                    synctv_core::provider::AlistHlsResourceRequest {
                        version: &req.version,
                        mode_name: &req.mode_name,
                        media_index: req.media_index as usize,
                        target_url: &req.target_url,
                        is_manifest: kind == AlistHlsResourceKind::Manifest,
                        range_header: req.range.as_deref(),
                    },
                    store,
                    deps.request_control,
                )
                .await
                .map_err(ApiError::from)
        },
    ))
    .await?;
    Ok(Box::pin(stream.map(|chunk| {
        chunk.map(|chunk| AlistTranscodedHlsResourceResponse { chunk: Some(chunk) })
    })))
}

fn alist_hls_resource_kind(value: i32) -> Result<AlistHlsResourceKind, ApiError> {
    let kind = AlistHlsResourceKind::try_from(value)
        .map_err(|_| ApiError::InvalidInput("Invalid Alist HLS resource kind".to_string()))?;
    match kind {
        AlistHlsResourceKind::Media | AlistHlsResourceKind::Manifest => Ok(kind),
        AlistHlsResourceKind::Unspecified => Err(ApiError::InvalidInput(
            "Alist HLS resource kind is required".to_string(),
        )),
    }
}

const fn alist_hls_resource_kind_name(kind: AlistHlsResourceKind) -> &'static str {
    match kind {
        AlistHlsResourceKind::Media => "media",
        AlistHlsResourceKind::Manifest => "manifest",
        AlistHlsResourceKind::Unspecified => "unspecified",
    }
}

pub async fn get_alist_subtitle(
    deps: AlistPlaybackProviderDeps<'_>,
    req: GetAlistSubtitleRequest,
) -> Result<AlistSubtitleResponseStream, ApiError> {
    crate::impls::validate_proto_request(&req)?;
    let (store, _) = verify_alist_access(
        &deps,
        PlaybackProviderAccessRequest {
            version: &req.version,
            resource: format!("subtitles/{}/{}", req.mode_name, req.subtitle_index),
            signature: &req.sig,
            user_id: &req.uid,
            room_id: &req.rid,
            expires_at: req.exp,
            target_url: None,
        },
    )
    .await?;
    let stream = Box::pin(execute_alist_action_with_auth_retry(
        &deps,
        store,
        &req.version,
        deps.chunk_deps(),
        ProxyRead::Get,
        |store| async {
            deps.playback_provider_service
                .subtitle_action(
                    &req.version,
                    &req.mode_name,
                    req.subtitle_index as usize,
                    store,
                    deps.request_control,
                )
                .await
                .map_err(ApiError::from)
        },
    ))
    .await?;
    Ok(Box::pin(stream.map(|chunk| {
        chunk.map(|chunk| AlistSubtitleResponse { chunk: Some(chunk) })
    })))
}

pub async fn get_alist_thumbnail(
    deps: AlistPlaybackProviderDeps<'_>,
    req: GetAlistThumbnailRequest,
) -> Result<AlistThumbnailResponseStream, ApiError> {
    crate::impls::validate_proto_request(&req)?;
    let (store, _) = verify_alist_access(
        &deps,
        PlaybackProviderAccessRequest {
            version: &req.version,
            resource: "thumbnail".to_string(),
            signature: &req.sig,
            user_id: &req.uid,
            room_id: &req.rid,
            expires_at: req.exp,
            target_url: None,
        },
    )
    .await?;
    let action = deps
        .playback_provider_service
        .thumbnail_action(&req.version, store, deps.request_control)
        .await
        .map_err(ApiError::from)?;
    let stream =
        playback_transport_action_to_chunk_stream(deps.chunk_deps(), action, false).await?;
    Ok(Box::pin(stream.map(|chunk| {
        chunk.map(|chunk| AlistThumbnailResponse { chunk: Some(chunk) })
    })))
}

async fn verify_alist_access(
    deps: &AlistPlaybackProviderDeps<'_>,
    request: PlaybackProviderAccessRequest<'_>,
) -> Result<
    (
        std::sync::Arc<dyn synctv_core::provider::ProviderStore>,
        crate::proxy_signature::ProxyUrlClaims,
    ),
    ApiError,
> {
    verify_playback_provider_access_with_deps(&deps.access_deps(), PROVIDER, request).await
}

crate::impl_has_playback_provider_access_fields!(AlistPlaybackProviderDeps<'a>);

impl<'a> AlistPlaybackProviderDeps<'a> {
    fn chunk_deps(&self) -> PlaybackTransportExecutorDeps<'a> {
        PlaybackTransportExecutorDeps {
            proxy_signing_key: self.runtime.proxy_signing_key,
            proxy_http_client: self.runtime.proxy_http_client,
            ssrf_guard: self.runtime.ssrf_guard,
            proxy_slice_cache: self.runtime.proxy_slice_cache,
            request_control: self.request_control,
            hls_rewrite: None,
        }
    }

    fn chunk_deps_with_hls(
        &self,
        segment_base: &'a str,
        claims: &'a crate::proxy_signature::ProxyUrlClaims,
        resource: &'a str,
    ) -> PlaybackTransportExecutorDeps<'a> {
        PlaybackTransportExecutorDeps {
            hls_rewrite: Some(HlsRewriteSigning {
                segment_base,
                claims,
                resource,
            }),
            ..self.chunk_deps()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use synctv_proto::playback_provider::common::StreamChunk;
    use wiremock::matchers::{method, path};
    use wiremock::{Mock, MockServer, Request, Respond, ResponseTemplate};

    #[test]
    fn still_accepts_current_playback_or_paused_progress_in_the_same_generation() {
        use synctv_core::models::{RoomId, RoomPlaybackState};

        let mut state = RoomPlaybackState::new(RoomId::expect_positive(1));
        state.playback_generation = 42;
        state.is_playing = true;
        assert!(still_matches_playback(&state, 42));
        assert!(!still_matches_playback(&state, 41));

        state.is_playing = false;
        state.history_cursor_id = Some(17);
        for position in [0.0, -1.0, f64::INFINITY, f64::NAN] {
            state.position = position;
            assert!(!still_matches_playback(&state, 42));
        }
        state.position = 37.25;
        assert!(still_matches_playback(&state, 42));
        assert!(!still_matches_playback(&state, 41));
        for cursor in [None, Some(0), Some(-1)] {
            state.history_cursor_id = cursor;
            assert!(!still_matches_playback(&state, 42));
        }
    }

    #[test]
    fn still_requires_the_exact_dynamic_file_in_its_own_binding() {
        use synctv_core::models::{AlistPlaylistSourceConfig, UserId, media::AlistPlaybackLocator};
        let mut source = AlistPlaylistSourceConfig {
            server_id: "server-a".into(),
            path: "/series/".into(),
            password: None,
            proxy_mode: synctv_core::models::PlaybackProxyMode::Only,
        };
        let mut locator = AlistPlaybackLocator {
            server_id: source.server_id.clone(),
            path: "/series/第二季/01.mkv".into(),
            password: None,
            credential_owner_id: UserId::expect_positive(1),
            credential_revision: "r1".into(),
            provider_instance_name: None,
        };
        let path = "/第二季/01.mkv";
        assert!(matches_dynamic_file(&source, path, &locator));
        assert!(!matches_dynamic_file(&source, "/第二季/02.mkv", &locator));
        source.path = "/serie".into();
        assert!(!matches_dynamic_file(&source, "s/第二季/01.mkv", &locator));
        source.path = "/".into();
        assert!(matches_dynamic_file(&source, &locator.path, &locator));
        locator.path = "/../01.mkv".into();
        assert!(!matches_dynamic_file(&source, &locator.path, &locator));
        locator.path = path.into();
        locator.server_id = "other".into();
        assert!(!matches_dynamic_file(&source, path, &locator));
        locator.server_id = "violet-baidu-room_1".into();
        source.server_id.clone_from(&locator.server_id);
        assert!(!matches_dynamic_file(&source, path, &locator));
    }

    fn status_stream(status: u32) -> super::super::common::PlaybackProviderChunkStream {
        Box::pin(futures::stream::once(async move {
            Ok(StreamChunk {
                status,
                ..Default::default()
            })
        }))
    }

    #[derive(Clone)]
    struct AuthThenSuccess {
        requests: Arc<AtomicUsize>,
    }

    impl Respond for AuthThenSuccess {
        fn respond(&self, _request: &Request) -> ResponseTemplate {
            if self.requests.fetch_add(1, Ordering::SeqCst) == 0 {
                ResponseTemplate::new(403)
            } else {
                ResponseTemplate::new(200).insert_header("Content-Length", "0")
            }
        }
    }

    #[tokio::test]
    async fn upstream_auth_status_invalidates_and_retries_once() -> anyhow::Result<()> {
        let executions = AtomicUsize::new(0);
        let invalidations = AtomicUsize::new(0);
        let mut stream = retry_alist_upstream_auth(
            || async {
                let attempt = executions.fetch_add(1, Ordering::SeqCst);
                Ok(status_stream(if attempt == 0 { 403 } else { 200 }))
            },
            || async {
                invalidations.fetch_add(1, Ordering::SeqCst);
                Ok(())
            },
        )
        .await
        .map_err(|error| anyhow::anyhow!("{error:?}"))?;

        let first = stream
            .next()
            .await
            .ok_or_else(|| anyhow::anyhow!("retried stream should contain metadata"))?
            .map_err(|error| anyhow::anyhow!("{error:?}"))?;
        assert_eq!(first.status, 200);
        assert_eq!(executions.load(Ordering::SeqCst), 2);
        assert_eq!(invalidations.load(Ordering::SeqCst), 1);
        Ok(())
    }

    #[tokio::test]
    async fn upstream_manifest_auth_error_invalidates_and_retries_once() -> anyhow::Result<()> {
        let executions = AtomicUsize::new(0);
        let invalidations = AtomicUsize::new(0);
        let mut stream = retry_alist_upstream_auth(
            || async {
                let attempt = executions.fetch_add(1, Ordering::SeqCst);
                if attempt == 0 {
                    Err(ApiError::Authentication(
                        "Remote M3U8 returned status 401 Unauthorized".to_string(),
                    ))
                } else {
                    Ok(status_stream(200))
                }
            },
            || async {
                invalidations.fetch_add(1, Ordering::SeqCst);
                Ok(())
            },
        )
        .await
        .map_err(|error| anyhow::anyhow!("{error:?}"))?;

        assert_eq!(
            stream
                .next()
                .await
                .ok_or_else(|| anyhow::anyhow!("retried stream should contain metadata"))?
                .map_err(|error| anyhow::anyhow!("{error:?}"))?
                .status,
            200
        );
        assert_eq!(executions.load(Ordering::SeqCst), 2);
        assert_eq!(invalidations.load(Ordering::SeqCst), 1);
        Ok(())
    }

    #[tokio::test]
    async fn head_transport_keeps_head_semantics_across_auth_retry() -> anyhow::Result<()> {
        let mock_server = MockServer::start().await;
        let requests = Arc::new(AtomicUsize::new(0));
        Mock::given(method("HEAD"))
            .and(path("/movie.mp4"))
            .respond_with(AuthThenSuccess {
                requests: requests.clone(),
            })
            .expect(2)
            .mount(&mock_server)
            .await;
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .resolve("cdn.example.com", *mock_server.address())
            .build()?;
        let ssrf_guard = synctv_common::ssrf::SsrfGuard::builder()
            .extra_allowed_host("cdn.example.com".to_string())
            .build();
        let slice_cache = synctv_proxy::slice_cache::SliceCache::new_with_client_and_ssrf_guard(
            synctv_proxy::slice_cache::SliceCacheConfig::default(),
            client.clone(),
            ssrf_guard.clone(),
        )?;
        let signing_key = crate::proxy_signature::ProxySigningKey::try_derive_from(
            b"alist-head-auth-retry-test-key",
        )?;
        let executor_deps = PlaybackTransportExecutorDeps {
            proxy_signing_key: &signing_key,
            proxy_http_client: &client,
            ssrf_guard: &ssrf_guard,
            proxy_slice_cache: &slice_cache,
            request_control: None,
            hls_rewrite: None,
        };
        let invalidations = AtomicUsize::new(0);
        let url = format!(
            "http://cdn.example.com:{}/movie.mp4",
            mock_server.address().port()
        );
        let mut stream = retry_alist_upstream_auth(
            || {
                let action = synctv_core::provider::PlaybackTransportAction::FetchAndForward {
                    url: url.clone(),
                    headers: HashMap::new(),
                    range_header: None,
                    proxy_strategy:
                        synctv_core::provider::PlaybackResourceProxyStrategy::SliceCache,
                };
                async move {
                    playback_transport_action_to_chunk_stream(executor_deps, action, true).await
                }
            },
            || async {
                invalidations.fetch_add(1, Ordering::SeqCst);
                Ok(())
            },
        )
        .await
        .map_err(|error| anyhow::anyhow!("{error:?}"))?;

        assert_eq!(
            stream
                .next()
                .await
                .ok_or_else(|| anyhow::anyhow!("HEAD response should contain metadata"))?
                .map_err(|error| anyhow::anyhow!("{error:?}"))?
                .status,
            200
        );
        assert_eq!(requests.load(Ordering::SeqCst), 2);
        assert_eq!(invalidations.load(Ordering::SeqCst), 1);
        Ok(())
    }
}
