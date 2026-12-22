//! Room-scoped aliases for a single administrator-selected AList binding.
//! Aliases are never credential keys. Only the selected file is persisted.

use super::{AlistAccess, AlistProvider, AlistSourceConfig, alist_directory_item_type};
use crate::models::{
    PlaybackProxyMode, ProviderCredential, RoomId, RoomRole, UserId, UserProviderCredential,
    UserRole,
};
use crate::provider::{
    ExecutionControl, ProviderAccessService, ProviderContext, ProviderError,
    credential_resolver::credential_revision,
};
use crate::repository::UserProviderCredentialRepository;
use crate::validation::validate_path_for_traversal;

const PREFIX: &str = "violet-baidu-";

pub(super) fn unavailable() -> ProviderError {
    ProviderError::InvalidConfig("Shared AList source unavailable for this room".into())
}

fn alias_room(server_id: &str) -> Result<RoomId, ProviderError> {
    // Match the deployment's plain public-ID codec, including canonical spelling.
    let value = server_id
        .strip_prefix(PREFIX)
        .and_then(|value| value.strip_prefix("room_"))
        .ok_or_else(unavailable)?;
    value
        .parse::<RoomId>()
        .ok()
        .filter(|id| id.to_string() == value)
        .ok_or_else(unavailable)
}

fn can_select(site: UserRole, room: RoomRole) -> bool {
    room != RoomRole::Guest
        && (site.is_admin_or_above() || matches!(room, RoomRole::Creator | RoomRole::Admin))
}

pub(super) struct SharedBinding {
    room_id: RoomId,
    pub(super) owner: UserId,
    pub(super) server_id: String,
    username: String,
}

impl SharedBinding {
    pub(super) fn from_alias(alias: &str) -> Result<Self, ProviderError> {
        let room_id = alias_room(alias)?;
        let owner = std::env::var("VIOLET_ALIST_SHARED_OWNER")
            .ok()
            .and_then(|value| {
                value
                    .parse::<UserId>()
                    .ok()
                    .filter(|id| id.to_string() == value)
            })
            .ok_or_else(unavailable)?;
        let server_id = std::env::var("VIOLET_ALIST_MKV_SERVER").map_err(|_| unavailable())?;
        let username = std::env::var_os("VIOLET_ALIST_SHARED_USERNAME")
            .unwrap_or_else(|| "synctv".into())
            .into_string()
            .map_err(|_| unavailable())?;
        if server_id.is_empty() || username.trim().is_empty() {
            return Err(unavailable());
        }
        Ok(Self {
            room_id,
            owner,
            server_id,
            username,
        })
    }

    pub(super) fn for_source(
        ctx: &ProviderContext<'_>,
        config: &AlistSourceConfig,
    ) -> Result<Self, ProviderError> {
        let binding = Self::from_alias(&config.server_id)?;
        if ctx.room_id != Some(binding.room_id)
            || ctx.provider_instance_name().is_some()
            || ctx.playlist_id.is_some()
            || !AlistProvider::is_shared_media_path(&config.path)
            || config.password.as_deref().is_some_and(|p| !p.is_empty())
            || !matches!(
                config.proxy_mode,
                PlaybackProxyMode::Auto | PlaybackProxyMode::Only
            )
        {
            return Err(unavailable());
        }
        Ok(binding)
    }

    // Never trust the caller's cached role, the credential owner, or a client-side
    // permission bit as authority to browse the drive or change a selection.
    async fn authorize(
        &self,
        actor: UserId,
        repo: &UserProviderCredentialRepository,
    ) -> Result<(), ProviderError> {
        let roles = sqlx::query_as::<_, (UserRole, RoomRole)>(
            "SELECT u.role, m.role
             FROM room_members m
             JOIN user_account_profiles u ON u.id = m.user_id
             JOIN rooms r ON r.id = m.room_id
             WHERE m.user_id = $1 AND m.room_id = $2
               AND u.deleted_at IS NULL AND NOT u.is_banned
               AND r.deleted_at IS NULL AND r.closed_at IS NULL
               AND NOT EXISTS (SELECT 1 FROM room_bans b WHERE b.room_id = m.room_id
                   AND b.revoked_at IS NULL AND (b.ends_at IS NULL OR b.ends_at > CURRENT_TIMESTAMP))
               AND NOT EXISTS (SELECT 1 FROM room_member_kick_cooldowns k
                   WHERE k.room_id = m.room_id AND k.user_id = m.user_id
                   AND k.ends_at > CURRENT_TIMESTAMP)",
        )
        .bind(actor)
        .bind(self.room_id)
        .fetch_optional(repo.pool())
        .await
        .map_err(|_| unavailable())?;
        if roles.is_some_and(|(site, room)| can_select(site, room)) {
            Ok(())
        } else {
            Err(unavailable())
        }
    }

    fn checked_revision(&self, record: &UserProviderCredential) -> Result<String, ProviderError> {
        let ProviderCredential::Alist { host, username, .. } = &record.credential_data else {
            return Err(unavailable());
        };
        if record.user_id != self.owner
            || record.provider != AlistProvider::NAME
            || record.server_id != self.server_id
            || record.provider_instance_name.is_some()
            || record.is_expired()
            || username != &self.username
            || AlistProvider::credential_server_id_for_instance(host, None) != self.server_id
        {
            return Err(unavailable());
        }
        Ok(credential_revision(record.id, record.updated_at))
    }

    pub(super) async fn revision(
        &self,
        repo: &UserProviderCredentialRepository,
    ) -> Result<String, ProviderError> {
        let record = repo
            .get_by_provider_and_server(self.owner, AlistProvider::NAME, &self.server_id)
            .await
            .map_err(|_| unavailable())?
            .ok_or_else(unavailable)?;
        self.checked_revision(&record)
    }

    pub(super) async fn validate_selection(
        &self,
        ctx: &ProviderContext<'_>,
    ) -> Result<(), ProviderError> {
        let repo = ctx.credential_repo.ok_or_else(unavailable)?;
        self.authorize(*ctx.user_id().ok_or_else(unavailable)?, repo)
            .await?;
        self.revision(repo).await?;
        Ok(())
    }

    // The access service caches sessions. Pin the session to the freshly read
    // credential row so changing the account on the same host cannot widen access.
    pub(super) async fn access(
        &self,
        repo: &UserProviderCredentialRepository,
        service: &dyn ProviderAccessService,
        request: Option<&ExecutionControl>,
    ) -> Result<AlistAccess, ProviderError> {
        let revision = self.revision(repo).await?;
        let access = service
            .alist_access(self.owner, &self.server_id, None, request)
            .await
            .map_err(|_| unavailable())?;
        if access.credential_revision != revision || access.provider_instance_name.is_some() {
            return Err(unavailable());
        }
        Ok(access)
    }
}

impl AlistProvider {
    pub(super) async fn recheck_shared_locator(
        &self,
        locator: &crate::models::media::AlistPlaybackLocator,
    ) -> Result<(), ProviderError> {
        if Self::is_shared_server(&locator.server_id) {
            let binding = SharedBinding::from_alias(&locator.server_id)?;
            if binding.owner != locator.credential_owner_id
                || !Self::is_shared_media_path(&locator.path)
                || binding.revision(self.credential_repo()?).await? != locator.credential_revision
            {
                return Err(unavailable());
            }
        }
        Ok(())
    }

    pub(crate) async fn authorize_shared_edit(
        actor: UserId,
        room_id: RoomId,
        alias: &str,
        repo: &UserProviderCredentialRepository,
    ) -> Result<(), ProviderError> {
        let binding = SharedBinding::from_alias(alias)?;
        if room_id != binding.room_id {
            return Err(unavailable());
        }
        binding.authorize(actor, repo).await
    }

    #[must_use]
    pub fn is_shared_server(server_id: &str) -> bool {
        server_id.starts_with(PREFIX)
    }

    #[must_use]
    pub fn is_shared_path(path: &str) -> bool {
        path == "/"
            || (path
                .strip_prefix('/')
                .is_some_and(|rest| rest.split('/').all(|part| !part.is_empty() && part != "."))
                && !path.contains('\\')
                && !path.chars().any(char::is_control)
                && validate_path_for_traversal(path).is_ok()
                && !path.split('%').skip(1).any(|escape| {
                    matches!(
                        escape.trim_start_matches("25").as_bytes(),
                        [b'2', b'e' | b'E' | b'f' | b'F', ..]
                            | [b'5', b'c' | b'C', ..]
                            | [b'0', b'0', ..]
                    )
                }))
    }

    #[must_use]
    pub fn is_shared_media_path(path: &str) -> bool {
        Self::is_shared_path(path)
            && path.rsplit_once('/').is_some_and(|(_, name)| {
                name.rsplit_once('.')
                    .is_some_and(|(stem, _)| !stem.is_empty())
                    && alist_directory_item_type(name, false).is_some()
            })
    }

    pub async fn shared_browse_access(
        &self,
        actor: UserId,
        alias: &str,
        service: &dyn ProviderAccessService,
        request: Option<&ExecutionControl>,
    ) -> Result<AlistAccess, ProviderError> {
        let binding = SharedBinding::from_alias(alias)?;
        let repo = self.credential_repo()?;
        binding.authorize(actor, repo).await?;
        binding.access(repo, service, request).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{AlistPlaylistSourceConfig, PlaylistSourceConfig};

    #[test]
    fn shared_alist_accepts_only_canonical_room_aliases() {
        assert_eq!(
            alias_room("violet-baidu-room_17").ok(),
            Some(RoomId::expect_positive(17))
        );
        for bad in [
            "",
            "room_17",
            "violet-baidu-17",
            "violet-baidu-usr_17",
            "violet-baidu-room_0",
            "violet-baidu-room_-1",
            "violet-baidu-room_+17",
            "violet-baidu-room_017",
            "violet-baidu-room_17 ",
            "violet-baidu-room_17/18",
            "violet-baidu-room_9223372036854775808",
        ] {
            assert!(alias_room(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn shared_alist_selection_requires_current_admin_or_creator_role() {
        for site in [UserRole::Root, UserRole::Admin, UserRole::User] {
            assert!(!can_select(site, RoomRole::Guest));
            assert!(can_select(site, RoomRole::Creator));
            assert!(can_select(site, RoomRole::Admin));
            assert_eq!(can_select(site, RoomRole::Member), site != UserRole::User);
        }
        assert!(
            RoomRole::Admin
                .permissions()
                .has(crate::models::RoomPermission::MANAGE_OWN_MEDIA)
        );
    }

    #[test]
    fn shared_alist_only_persists_files_below_the_virtual_root() {
        for path in ["/", "/影视", "/影视/纪录片/第 1 季"] {
            assert!(AlistProvider::is_shared_path(path));
            assert!(!AlistProvider::is_shared_media_path(path));
        }
        for path in ["/原画 #100%.MKV", "/剧集/一/第 01 集.mp4"] {
            assert!(AlistProvider::is_shared_media_path(path));
        }
        for path in [
            "",
            "film.mkv",
            "//film.mkv",
            "/./film.mkv",
            "/a/../film.mkv",
            "/a%252fmovie.mkv",
            "/%25252e/film.mkv",
            "/a\\movie.mkv",
            "/%255Cmovie.mkv",
            "/a\0movie.mkv",
            "/a\r\nmovie.mkv",
            "/file.mkv/",
        ] {
            assert!(!AlistProvider::is_shared_path(path), "{path}");
        }
        assert!(!AlistProvider::is_shared_media_path("/.mkv"));
        assert!(!AlistProvider::is_shared_media_path("/private.json"));
        let playlist = |id: &str| {
            PlaylistSourceConfig::Alist(AlistPlaylistSourceConfig {
                path: "/".to_string(),
                password: None,
                server_id: id.into(),
                proxy_mode: PlaybackProxyMode::Only,
            })
        };
        assert!(AlistSourceConfig::playlist_from_config(&playlist("violet-baidu-room_1")).is_err());
        assert!(AlistSourceConfig::playlist_from_config(&playlist("personal")).is_ok());
    }

    #[test]
    fn shared_alist_checks_owner_provider_account_and_host_even_on_rebind() {
        let host = "https://example.invalid";
        let binding = SharedBinding {
            room_id: RoomId::expect_positive(7),
            owner: UserId::expect_positive(1),
            server_id: AlistProvider::credential_server_id_for_instance(host, None),
            username: "synctv".into(),
        };
        let now = crate::SystemClock.now();
        let mut record = UserProviderCredential {
            id: 8,
            user_id: binding.owner,
            provider: AlistProvider::NAME.into(),
            server_id: binding.server_id.clone(),
            provider_instance_name: None,
            credential_data: ProviderCredential::Alist {
                host: host.into(),
                username: "synctv".into(),
                password: String::new(),
                otp_secret: None,
            },
            expires_at: None,
            created_at: now,
            updated_at: now,
        };
        assert_eq!(
            binding.checked_revision(&record).ok(),
            Some(credential_revision(8, now))
        );
        record.user_id = UserId::expect_positive(2);
        assert!(binding.checked_revision(&record).is_err());
        record.user_id = binding.owner;
        record.provider_instance_name = Some("untrusted-instance".into());
        assert!(binding.checked_revision(&record).is_err());
        record.provider_instance_name = None;
        record.expires_at = Some(now - chrono::Duration::seconds(10));
        assert!(binding.checked_revision(&record).is_err());
        record.expires_at = None;
        if let ProviderCredential::Alist { username, .. } = &mut record.credential_data {
            *username = "admin".into();
        }
        assert!(binding.checked_revision(&record).is_err());
        if let ProviderCredential::Alist { host, username, .. } = &mut record.credential_data {
            *username = "synctv".into();
            *host = "https://other.invalid".into();
        }
        assert!(binding.checked_revision(&record).is_err());
        record.credential_data = ProviderCredential::Bilibili {
            cookies: Default::default(),
        };
        assert!(binding.checked_revision(&record).is_err());
    }
}
