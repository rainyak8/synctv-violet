//! Read the stopped room's cursor without changing playback, issuing a client
//! playback URL, or searching backward for a more permissive library item.
use super::{AlistPlaybackProviderDeps, AlistStillScope};
use crate::impls::ApiError;
use synctv_core::{
    models::{
        MediaSourceConfig, PlaybackHistoryEntry, PlaylistSourceConfig, ProviderTarget, RoomId,
        RoomPermission, RoomPlaybackState, SourceProvider, UserId,
    },
    provider::AlistProvider,
    repository::PlaybackHistoryRepository,
};

fn denied() -> ApiError {
    ApiError::Authorization("Still unavailable".into())
}

fn stopped_at(state: &RoomPlaybackState, cursor: i64) -> bool {
    cursor > 0
        && state.history_cursor_id == Some(cursor)
        && !state.is_playing
        && state.playing_media_id.is_none()
        && state.playing_playlist_id.is_none()
        && state.target.is_none()
}

fn same_selection(state: &RoomPlaybackState, entry: &PlaybackHistoryEntry) -> bool {
    entry.id > 0
        && state.history_cursor_id == Some(entry.id)
        && entry.room_id == state.room_id
        && entry.media_id == state.playing_media_id
        && entry.playlist_id == state.playing_playlist_id
        && entry.target == state.target
}

// A new signed grant can resolve the replacement file of a paused media ID.
// Its cursor still belongs to the old file. Check the original selection
// time, since a later pause or seek also updates the playback state.
pub(super) async fn current_selection(
    deps: &AlistPlaybackProviderDeps<'_>,
    state: &RoomPlaybackState,
) -> Result<PlaybackHistoryEntry, ApiError> {
    let rooms = &deps.runtime.playback_transport_services.room_service;
    PlaybackHistoryRepository::new(rooms.pool().clone())
        .cursor_entry(&state.room_id)
        .await?
        .filter(|entry| same_selection(state, entry))
        .ok_or_else(denied)
}

fn restore(
    mut state: RoomPlaybackState,
    entry: &PlaybackHistoryEntry,
    cursor: i64,
) -> Option<RoomPlaybackState> {
    if !stopped_at(&state, cursor)
        || entry.id != cursor
        || entry.room_id != state.room_id
        || !entry.position_seconds.is_finite()
        || entry.position_seconds <= 0.0
        || !matches!(
            (entry.media_id, entry.playlist_id, &entry.target),
            (Some(_), _, None) | (None, Some(_), Some(ProviderTarget::Alist(_)))
        )
    {
        return None;
    }
    state.playing_media_id = entry.media_id;
    state.playing_playlist_id = entry.playlist_id;
    state.target.clone_from(&entry.target);
    state.position = entry.position_seconds;
    Some(state)
}

pub(super) async fn authorize_room(
    deps: &AlistPlaybackProviderDeps<'_>,
    viewer: UserId,
    room_id: RoomId,
    scope: AlistStillScope,
) -> Result<(), ApiError> {
    let rooms = &deps.runtime.playback_transport_services.room_service;
    let room = rooms.get_room(&room_id).await?;
    if !room.is_active()
        || room.is_banned()
        || (scope == AlistStillScope::PublicCard
            && (!room.is_public
                || rooms.get_room_settings(&room_id).await?.require_approval.0
                || rooms.is_room_password_enabled(&room_id).await?))
        || deps
            .runtime
            .user_service
            .is_blocking(&viewer, &room.created_by)
            .await?
    {
        return Err(denied());
    }
    rooms
        .check_permission(&room_id, &viewer, RoomPermission::BROWSE_LIBRARY)
        .await?;
    Ok(())
}

pub(crate) async fn selected_history(
    deps: &AlistPlaybackProviderDeps<'_>,
    viewer: UserId,
    room_id: RoomId,
    scope: AlistStillScope,
    cursor: i64,
) -> Result<RoomPlaybackState, ApiError> {
    deps.runtime
        .validate_fresh_access(&room_id, &viewer)
        .await?;
    authorize_room(deps, viewer, room_id, scope).await?;
    let rooms = &deps.runtime.playback_transport_services.room_service;
    rooms
        .check_permission(&room_id, &viewer, RoomPermission::VIEW_PLAYBACK_HISTORY)
        .await?;
    let state = rooms.get_playback_state(&room_id).await?;
    if !stopped_at(&state, cursor) {
        return Err(denied());
    }
    let entry = PlaybackHistoryRepository::new(rooms.pool().clone())
        .cursor_entry(&room_id)
        .await?
        .ok_or_else(denied)?;
    let selected = restore(state, &entry, cursor).ok_or_else(denied)?;
    // A library ID survives source replacement. Decline any edited item
    // until that exact item has a new playback record.
    let mut parent = None;
    if let Some(id) = entry.media_id {
        let item = rooms
            .media_service()
            .get_room_media(&room_id, &id)
            .await?
            .ok_or_else(denied)?;
        rooms.ensure_client_usable_media(&item).await?;
        if item.updated_at > entry.created_at
            || item.source_provider != SourceProvider::Alist
            || !matches!(item.source_config, MediaSourceConfig::Alist(_))
            || entry.playlist_id.is_some() && entry.playlist_id != item.playlist_id
        {
            return Err(denied());
        }
        parent = item.playlist_id;
    }
    if let Some(id) = parent.or(entry.playlist_id) {
        let list = rooms
            .playlist_service()
            .get_room_playlist(&room_id, &id)
            .await?
            .ok_or_else(denied)?;
        rooms.ensure_client_usable_playlist(&list).await?;
        if !list.is_accessible_to(Some(viewer)) || list.is_dynamic() != entry.media_id.is_none() {
            return Err(denied());
        }
        if list.is_dynamic() {
            let Some(PlaylistSourceConfig::Alist(source)) = &list.source_config else {
                return Err(denied());
            };
            if list.updated_at > entry.created_at
                || list.source_provider != Some(SourceProvider::Alist)
                || AlistProvider::is_shared_server(&source.server_id)
            {
                return Err(denied());
            }
        }
    }
    Ok(selected)
}

#[cfg(test)]
mod tests {
    use super::*;
    use synctv_core::models::MediaId;

    #[test]
    fn only_the_exact_stopped_cursor_with_real_progress_can_be_restored() {
        let room = RoomId::expect_positive(1);
        let mut state = RoomPlaybackState::new(room);
        state.history_cursor_id = Some(17);
        state.playback_generation = 73;
        let mut entry = PlaybackHistoryEntry {
            id: 17,
            room_id: room,
            sequence: 2,
            media_id: Some(MediaId::expect_positive(21)),
            playlist_id: None,
            target: None,
            position_seconds: 53.25,
            selected_by_user_id: None,
            media_name: None,
            playlist_name: None,
            source_provider: None,
            provider_instance_name: None,
            created_at: state.updated_at,
            updated_at: state.updated_at,
        };
        let restored = restore(state.clone(), &entry, 17).expect("authorized cursor");
        assert_eq!(restored.position, 53.25);
        assert_eq!(restored.playing_media_id, entry.media_id);
        assert_eq!(restored.playback_generation, 73);
        assert!(!restored.is_playing);
        assert!(same_selection(&restored, &entry));
        assert!(!same_selection(&state, &entry));
        entry.media_id = Some(MediaId::expect_positive(22));
        assert!(!same_selection(&restored, &entry));
        entry.media_id = restored.playing_media_id;
        assert!(restore(state.clone(), &entry, 16).is_none());
        state.playing_media_id = Some(MediaId::expect_positive(22));
        assert!(restore(state.clone(), &entry, 17).is_none());
        state.playing_media_id = None;
        state.is_playing = true;
        assert!(restore(state.clone(), &entry, 17).is_none());
        state.is_playing = false;
        entry.room_id = RoomId::expect_positive(2);
        assert!(restore(state.clone(), &entry, 17).is_none());
        entry.room_id = room;
        entry.id = 16;
        assert!(restore(state.clone(), &entry, 17).is_none());
        entry.id = 17;
        for position in [0.0, -1.0, f64::INFINITY, f64::NAN] {
            entry.position_seconds = position;
            assert!(restore(state.clone(), &entry, 17).is_none());
        }
    }
}
