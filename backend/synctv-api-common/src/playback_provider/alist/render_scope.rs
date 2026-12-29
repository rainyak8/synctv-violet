//! Cross-viewer reuse is restricted to an independently authorized byte
//! probe of the same file in the same room and playback generation.
use std::sync::{Arc, LazyLock};

use sha2::{Digest, Sha256};
use synctv_core::models::media::{
    AlistPlaybackLocator, AlistPlaybackMediaLocator, PlaybackAlistMedia, PlaybackMediaProvider,
};
use synctv_core::provider::{
    AlistProvider, ProviderStore, ProviderStoreExt, VersionedPlayback, VersionedPlaybackContext,
};

use super::{AlistPlaybackProviderDeps, GetAlistFileStreamRequest};

pub(super) async fn lookup(
    deps: &AlistPlaybackProviderDeps<'_>,
    req: &GetAlistFileStreamRequest,
    store: &Arc<dyn ProviderStore>,
) -> Option<String> {
    if req.head
        || req.url_index != 0
        || req.range.as_deref() != Some("bytes=0-0")
        || !matches!(
            req.mode_name.as_str(),
            "direct" | AlistProvider::WEB_MKV_HLS_MODE
        )
    {
        return None;
    }
    // The transfer is still authorized by file_stream_action. A stale or
    // missing mapping can never promote a request to a reusable result.
    let mapping = store
        .get::<VersionedPlayback>(&format!("v:{}", req.version))
        .await
        .ok()??;
    let context = mapping.playback_context.as_ref()?;
    if mapping.is_expired()
        || mapping.version != req.version
        || deps.runtime.public_id_codec.decode_room_id(&req.rid).ok()? != context.room_id
    {
        return None;
    }
    // The provider resolves the special MKV input against this exact
    // direct-mode file. Never include alternative sources or transcoded URLs.
    let file = mapping
        .result
        .playback_infos
        .get("direct")?
        .medias
        .first()?;
    let PlaybackMediaProvider::Alist(PlaybackAlistMedia::Direct {
        locator,
        resource: AlistPlaybackMediaLocator::File,
        ..
    }) = &file.provider
    else {
        return None;
    };
    partition(context, locator, &req.mode_name)
}

fn partition(
    context: &VersionedPlaybackContext,
    locator: &AlistPlaybackLocator,
    mode: &str,
) -> Option<String> {
    if locator.server_id.is_empty()
        || locator.path.is_empty()
        || locator.credential_revision.is_empty()
        || locator
            .password
            .as_ref()
            .is_some_and(|password| !password.is_empty())
    {
        return None;
    }
    // An opaque, process-local name, independent of the viewer's signed
    // URL. Neither drive paths nor stable media identifiers leave the API.
    static NAMESPACE: LazyLock<[u8; 32]> = LazyLock::new(rand::random);
    let identity = serde_json::to_vec(&(
        context.room_id,
        context.playback_generation,
        context.resource_owner_id,
        mode,
        &locator.provider_instance_name,
        &locator.server_id,
        &locator.path,
        locator.credential_owner_id,
        &locator.credential_revision,
    ))
    .ok()?;
    let mut hash = Sha256::new();
    hash.update(*NAMESPACE);
    hash.update(identity);
    Some(hex::encode(hash.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use synctv_core::models::{RoomId, UserId};

    #[test]
    fn scope_follows_the_source_and_playback_not_pause_state() {
        let mut context = VersionedPlaybackContext {
            room_id: RoomId::new(),
            playback_generation: 9,
            is_playing: true,
            resource_owner_id: Some(UserId::new()),
        };
        let mut locator = AlistPlaybackLocator {
            server_id: "drive".into(),
            path: "/library/movie.mkv".into(),
            password: None,
            credential_owner_id: UserId::new(),
            credential_revision: "v1".into(),
            provider_instance_name: None,
        };
        let scope = |ctx: &VersionedPlaybackContext, source: &AlistPlaybackLocator| {
            partition(ctx, source, AlistProvider::WEB_MKV_HLS_MODE)
        };
        let key = scope(&context, &locator);
        assert_eq!(key.as_deref().map(str::len), Some(64));
        context.is_playing = false;
        assert_eq!(key, scope(&context, &locator));
        assert_ne!(key, partition(&context, &locator, "direct"));
        assert_ne!(
            key,
            scope(
                &VersionedPlaybackContext {
                    room_id: RoomId::new(),
                    ..context
                },
                &locator
            )
        );
        assert_ne!(
            key,
            scope(
                &VersionedPlaybackContext {
                    playback_generation: 10,
                    ..context
                },
                &locator
            )
        );
        assert_ne!(
            key,
            scope(
                &VersionedPlaybackContext {
                    resource_owner_id: None,
                    ..context
                },
                &locator
            )
        );
        for other in [
            AlistPlaybackLocator {
                path: "/library/other.mkv".into(),
                ..locator.clone()
            },
            AlistPlaybackLocator {
                server_id: "other".into(),
                ..locator.clone()
            },
            AlistPlaybackLocator {
                provider_instance_name: Some("other".into()),
                ..locator.clone()
            },
            AlistPlaybackLocator {
                credential_revision: "v2".into(),
                ..locator.clone()
            },
            AlistPlaybackLocator {
                credential_owner_id: UserId::new(),
                ..locator.clone()
            },
        ] {
            assert_ne!(key, scope(&context, &other));
        }
        locator.password = Some("fixture".into());
        assert_eq!(scope(&context, &locator), None);
        locator.password = None;
        locator.credential_revision.clear();
        assert_eq!(scope(&context, &locator), None);
    }
}
