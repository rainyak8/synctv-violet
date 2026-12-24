//! Optional per-viewer shortcut for one OpenList media library. The signed
//! playback resource remains the source of truth and the fallback.
use super::{
    AlistFileStreamRequest, AlistMeRequest, AlistMkvHlsTarget, AlistPlaybackMediaLocator,
    AlistProvider, PlaybackAlistMedia, PlaybackMediaProvider, ProviderError,
    alist_file_for_request, alist_fs_get_request,
};
use crate::provider::{ExecutionControl, ProviderAccessService, ProviderStore, playback_transport};
use reqwest::header::{AUTHORIZATION, HeaderValue};
use std::{sync::Arc, time::Duration};
use url::Url;

struct DirectSite {
    origin: String,
    root: String,
    username: String,
}

impl DirectSite {
    fn configured() -> Option<Self> {
        // Only the operator can choose the endpoint for the privileged call.
        // Never derive it from a room, media URL, or upstream redirect.
        let origin = std::env::var("VIOLET_ALIST_DIRECT_ORIGIN").ok()?;
        let parsed = Url::parse(&origin).ok()?;
        let root = std::env::var("VIOLET_ALIST_DIRECT_ROOT").ok()?;
        if !matches!(parsed.scheme(), "http" | "https")
            || parsed.origin().ascii_serialization() != origin
            || !AlistProvider::is_shared_path(&root)
            || root == "/"
            || AlistProvider::credential_server_id_for_instance(&origin, None)
                != std::env::var("VIOLET_ALIST_MKV_SERVER").ok()?
        {
            return None;
        }
        Some(Self {
            origin,
            root,
            username: std::env::var("VIOLET_ALIST_SHARED_USERNAME")
                .unwrap_or_else(|_| "synctv".into()),
        })
    }

    // Only the exact /p path just approved by OpenList with the regular
    // account may be resolved using the optional server-only credential.
    async fn link(&self, path: &str, proxy: &str) -> Option<String> {
        let absolute = format!("{}{path}", self.root);
        if !matches_proxy(proxy, &self.origin, &absolute) {
            return None;
        }
        let token = tokio::fs::read_to_string(std::env::var_os("VIOLET_ALIST_DIRECT_TOKEN_FILE")?)
            .await
            .ok()?;
        let mut auth = HeaderValue::from_str(token.trim()).ok()?;
        auth.set_sensitive(true);
        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_millis(2200))
            .build()
            .ok()?;
        let mut result = client
            .post(format!("{}/api/fs/link", self.origin))
            .header(AUTHORIZATION, auth)
            .json(&serde_json::json!({"path": absolute}))
            .send()
            .await
            .ok()?;
        if result.status() != reqwest::StatusCode::OK {
            return None;
        }
        let mut data = Vec::new();
        while let Some(chunk) = result.chunk().await.ok()? {
            if data.len() + chunk.len() > 32768 {
                return None;
            }
            data.extend_from_slice(&chunk);
        }
        let response: serde_json::Value = serde_json::from_slice(&data).ok()?;
        if response["code"] != 200 {
            return None;
        }
        Some(response["data"]["url"].as_str()?.to_owned())
    }
}

fn matches_proxy(proxy: &str, origin: &str, absolute: &str) -> bool {
    let Ok(url) = Url::parse(proxy) else {
        return false;
    };
    url.origin().ascii_serialization() == origin
        && url.username().is_empty()
        && url.password().is_none()
        && url.fragment().is_none()
        && url.path().strip_prefix("/p/").is_some_and(|path| {
            percent_encoding::percent_decode_str(path)
                .decode_utf8()
                .is_ok_and(|decoded| absolute.strip_prefix('/') == Some(decoded.as_ref()))
        })
}

const CDN_FIELDS: &[&str] = &[
    "bkt",
    "xcode",
    "fid",
    "time",
    "sign",
    "to",
    "size",
    "sta_dx",
    "sta_cs",
    "sta_ft",
    "sta_ct",
    "sta_mt",
    "fm2",
    "ctime",
    "mtime",
    "dt3",
    "resv0",
    "resv1",
    "resv2",
    "resv3",
    "resv4",
    "vuk",
    "iv",
    "vl",
    "htype",
    "randtype",
    "tkbind_id",
    "newver",
    "newfm",
    "secfm",
    "flow_ver",
    "pkey",
    "expires",
    "rt",
    "r",
    "vbdid",
    "fin",
    "bflag",
    "rtype",
    "hps",
    "tsl",
    "csl",
    "fsl",
    "csign",
    "so",
    "ut",
    "uter",
    "serv",
    "uc",
    "ti",
    "hflag",
    "from_type",
    "adg",
    "reqlabel",
    "fpath",
    "by",
    "hasfgid",
    "ccn",
    "dp-logid",
    "dp-callid",
];

// The Baidu driver exchanges the account token for a signed CDN location.
// Never expose the initial API URL, provider headers or unrelated query fields.
fn cdn_link(raw: &str, size: u64, now: i64) -> bool {
    let Ok(url) = Url::parse(raw) else {
        return false;
    };
    if raw.len() > 8192
        || url.as_str() != raw
        || url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port().is_some()
        || url.fragment().is_some()
        || !url
            .domain()
            .is_some_and(|domain| domain.ends_with(".baidupcs.com"))
        || !url.path().strip_prefix("/file/").is_some_and(|id| {
            !id.is_empty()
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        })
    {
        return false;
    }
    let mut params = std::collections::HashMap::new();
    for (key, value) in url.query_pairs() {
        if !CDN_FIELDS.contains(&key.as_ref()) || params.insert(key, value).is_some() {
            return false;
        }
    }
    let field = |name: &str| params.get(name).map_or("", |v| v.as_ref());
    let Ok(start) = field("time").parse::<i64>() else {
        return false;
    };
    let Some(hours) = field("expires")
        .strip_suffix('h')
        .and_then(|s| s.parse::<i64>().ok())
    else {
        return false;
    };
    (1..=8).contains(&hours)
        && start <= now + 120
        && start > now + 60 - hours * 3600
        && size > 0
        && field("size").parse::<u64>() == Ok(size)
        && !field("fid").is_empty()
        && !field("sign").is_empty()
        && !field("xcode").is_empty()
}

// Existing personal playlists may have been set up with DirectPrefer.
// For these files the original URL is an internal OpenList proxy. Give
// the web player a usable signed fallback even in that case.
pub(super) fn offer_browser_route(server_id: &str, path: &str) -> bool {
    browser_format(path).is_some()
        && DirectSite::configured().is_some_and(|site| {
            server_id == AlistProvider::credential_server_id_for_instance(&site.origin, None)
        })
}

fn browser_format(path: &str) -> Option<String> {
    let ext = path.rsplit_once('.')?.1.to_ascii_lowercase();
    matches!(ext.as_str(), "mp4" | "m4v" | "webm" | "mkv").then_some(ext)
}

impl AlistProvider {
    pub async fn browser_direct_link(
        &self,
        request: AlistFileStreamRequest<'_>,
        store: Option<&Arc<dyn ProviderStore>>,
        access_service: &dyn ProviderAccessService,
        request_context: Option<&ExecutionControl>,
    ) -> Result<Option<(String, String)>, ProviderError> {
        let Some(site) = DirectSite::configured() else {
            return Ok(None);
        };
        if request.url_index != 0 || !matches!(request.mode_name, "direct" | Self::WEB_MKV_HLS_MODE)
        {
            return Ok(None);
        }
        let versioned =
            playback_transport::lookup_versioned(store, request.version, request_context).await?;
        let Some(media) =
            alist_file_for_request(&versioned.result, request, AlistMkvHlsTarget::from_env)
        else {
            return Ok(None);
        };
        let PlaybackMediaProvider::Alist(PlaybackAlistMedia::Direct {
            locator,
            resource: AlistPlaybackMediaLocator::File,
            ..
        }) = &media.provider
        else {
            return Ok(None);
        };
        // Room membership and the exact file were verified by the signed
        // playback endpoint. A personal playlist uses its creator's own
        // binding. Only shared aliases use the designated library owner.
        if locator.provider_instance_name.is_some()
            || locator.password.as_deref().is_some_and(|p| !p.is_empty())
            || !Self::is_shared_media_path(&locator.path)
            || (!Self::is_shared_server(&locator.server_id)
                && locator.server_id != Self::credential_server_id_for_instance(&site.origin, None))
        {
            return Ok(None);
        }
        let Some(format) = browser_format(&locator.path) else {
            return Ok(None);
        };
        let config = self
            .config_from_playback_locator(locator, access_service, request_context)
            .await?;
        if config.host != site.origin
            || config.credential_revision != locator.credential_revision
            || config.provider_instance_name.is_some()
        {
            return Ok(None);
        }
        let client = self.get_client_with_context(None, request_context).await?;
        let (me, file) = tokio::try_join!(
            self.me_with_context(
                AlistMeRequest {
                    host: config.host.clone(),
                    token: config.token.clone(),
                },
                None,
                request_context
            ),
            async {
                client
                    .fs_get(alist_fs_get_request(&config, config.path.clone()))
                    .await
                    .map_err(ProviderError::from)
            },
        )?;
        if me.username != site.username
            || me.base_path.trim_end_matches('/') != site.root
            || file.is_dir
            || file.provider != "BaiduNetdisk"
            || Some(file.name.as_str()) != config.path.rsplit('/').next()
        {
            return Ok(None);
        }
        let url = if cdn_link(&file.raw_url, file.size, chrono::Utc::now().timestamp()) {
            file.raw_url
        } else {
            let Some(link) = site.link(&config.path, &file.raw_url).await else {
                return Ok(None);
            };
            if !cdn_link(&link, file.size, chrono::Utc::now().timestamp()) {
                return Ok(None);
            }
            link
        };
        Ok(Some((url, format)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "https://a.baidupcs.com/file/Test123?fid=1&size=512&xcode=z&sign=s&time=1700000000&expires=8h";

    #[test]
    fn cdn_grants_accept_baidu_request_ids_without_allowing_arbitrary_fields() {
        let now = 1_700_000_100;
        let link = format!("{SAMPLE}&dp-logid=123456&dp-callid=example-123");
        assert!(cdn_link(&link, 512, now));
        assert!(!cdn_link(&format!("{link}&dp-logid=123456"), 512, now));
        assert!(!cdn_link(&format!("{link}&dp-token=secret"), 512, now));
    }

    #[test]
    fn cdn_grants_are_file_scoped_and_expire() {
        let now = 1_700_000_100;
        assert!(cdn_link(SAMPLE, 512, now));
        assert!(!cdn_link(SAMPLE, 511, now));
        assert!(!cdn_link(SAMPLE, 512, now + 8 * 3600));
        assert!(!cdn_link(SAMPLE, 512, now - 3600));
        for (from, to) in [
            ("https:", "http:"),
            ("a.baidupcs.com", "a.baidupcs.com.invalid"),
            ("a.baidupcs.com", "a.baidupcs.com:8443"),
            ("a.baidupcs.com", "user@a.baidupcs.com"),
            ("/file/", "/rest/"),
            ("Test123", "dir/sub"),
            ("expires=8h", "expires=48h"),
            ("&sign=s", ""),
            ("&xcode=z", "&xcode="),
        ] {
            assert!(!cdn_link(&SAMPLE.replace(from, to), 512, now));
        }
        for suffix in [
            "#fragment",
            "&size=512",
            "&access_token=123",
            "&%63ookie=123",
            "&refresh_token=x",
            "&BDUSS=y",
            "&authorization=x",
            "&other=x",
        ] {
            assert!(!cdn_link(&format!("{SAMPLE}{suffix}"), 512, now));
        }
    }

    #[test]
    fn require_the_same_openlist_origin_and_exact_authorized_file() {
        let origin = "http://openlist:5244";
        let expected = "/baidu/影视/series/1 #100%.mkv";
        let raw = "http://openlist:5244/p/baidu/%E5%BD%B1%E8%A7%86/series/1%20%23100%25.mkv?sign=s";
        assert!(matches_proxy(raw, origin, expected));
        assert!(!matches_proxy(raw, "http://another:5244", expected));
        for change in [
            raw.replace("series", "private"),
            raw.replace("%23", "%2523"),
            raw.replace("/p/", "/d/"),
            raw.replace("openlist", "user@openlist"),
        ] {
            assert!(!matches_proxy(&change, origin, expected));
        }
    }

    #[test]
    fn supports_other_folders_and_only_progressive_files() {
        for name in ["/电影/A.MKV", "/电影/3.webm", "/test.M4V", "/其他/001.mp4"] {
            assert!(browser_format(name).is_some());
        }
        for name in [
            "/剧集/movie.m3u8",
            "/movie.mp4.srt",
            "/other.mp3",
            "/movie",
            "/movie.AVI",
            "/movie.wMv",
        ] {
            assert!(browser_format(name).is_none());
        }
    }
}
