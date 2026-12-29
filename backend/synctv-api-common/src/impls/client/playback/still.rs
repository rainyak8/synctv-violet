use super::{ApiError, ClientApiImpl, PlaybackBuildActor, UserId};
use crate::playback_provider::alist::{
    AlistPlaybackProviderDeps, AlistStillScope, StoppedAlistStill, still_history,
};

impl ClientApiImpl {
    /// Build a fresh grant for the authoritative stopped cursor, using the
    /// normal provider and viewer. The HTTP endpoint may only return a JPEG.
    pub async fn stopped_alist_still(
        &self,
        deps: AlistPlaybackProviderDeps<'_>,
        viewer: UserId,
        room_id: &str,
        cursor: &str,
        scope: AlistStillScope,
    ) -> Result<StoppedAlistStill, ApiError> {
        let denied = || ApiError::Authorization("Still unavailable".into());
        let room_id = self.parse_room_id(room_id).map_err(|_| denied())?;
        let cursor = self
            .public_id_codec
            .decode_playback_history_entry_id(cursor)
            .map_err(|_| denied())?;
        let selected =
            still_history::selected_history(&deps, viewer, room_id, scope, cursor).await?;
        let playback = self
            .build_playback_from_state(
                PlaybackBuildActor::user(&viewer),
                &viewer,
                &room_id,
                &selected,
                None,
                deps.request_control,
            )
            .await?;
        let signed_file = playback
            .playback_infos
            .get("proxy_direct")
            .and_then(|info| info.medias.first())
            .map(|file| file.url.clone())
            .ok_or_else(denied)?;
        Ok(StoppedAlistStill {
            signed_file,
            target: selected
                .target
                .as_ref()
                .map(|_| selected.target_hash())
                .transpose()?,
            cursor,
            name: playback.name,
        })
    }
}
