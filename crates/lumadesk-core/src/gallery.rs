use std::{
    collections::HashSet,
    error::Error as _,
    fs::{self, File, OpenOptions},
    io::{self, BufReader, BufWriter, Read, Write},
    net::{IpAddr, SocketAddr},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};

use reqwest::{
    Url,
    blocking::Client,
    dns::{Addrs, Name, Resolve, Resolving},
    redirect,
};
use scopeguard::{ScopeGuard, guard};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::{CoreError, ImportOutcome, Library, MediaFormat, lock};

const CATALOG_URL: &str =
    "https://raw.githubusercontent.com/bayurifkialghifari/lumadesk/main/gallery/catalog.v1.json";
const CATALOG_SCHEMA_VERSION: u32 = 1;
const CATALOG_CACHE_MAX_AGE: Duration = Duration::from_secs(6 * 60 * 60);
const CATALOG_MAX_BYTES: u64 = 1024 * 1024;
const ASSET_MAX_BYTES: u64 = 100 * 1024 * 1024;
const NETWORK_TIMEOUT: Duration = Duration::from_secs(2 * 60);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_REDIRECTS: usize = 5;
const BUNDLED_CATALOG: &[u8] = include_bytes!("../../../gallery/catalog.v1.json");
const BUNDLED_ASSETS: [(&str, &[u8]); 4] = [
    (
        "7cb74e7231ebd5969ff519902fee6e40e01f6730806a8741bc9d726005267f7e",
        include_bytes!("../../../src/assets/gallery/neon-orbit.webp"),
    ),
    (
        "21ab8cedef0dccc7a466e2d690730d35f512e06d03a5c15e86f91fbe3c03f502",
        include_bytes!("../../../src/assets/gallery/pixel-bloom.gif"),
    ),
    (
        "9b9fb55565335a619f451148810919030bffe230b4d3eb7a69cfe4e5039bd9a4",
        include_bytes!("../../../src/assets/gallery/moon-jelly.png"),
    ),
    (
        "6b0e7d0605aaed59c3fd73cfac983f7bcb1308ae21cde5de2f0a50f593449eaa",
        include_bytes!("../../../src/assets/gallery/signal-ghost.webp"),
    ),
];

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct GalleryCatalog {
    pub schema_version: u32,
    pub revision: u64,
    pub items: Vec<GalleryItem>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct GalleryItem {
    pub id: String,
    pub title: String,
    pub description: String,
    pub author: String,
    pub license_name: String,
    pub license_url: String,
    pub source_url: String,
    pub tags: Vec<String>,
    pub preview: GalleryAsset,
    pub download: GalleryAsset,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct GalleryAsset {
    pub url: String,
    pub sha256: String,
    pub size_bytes: u64,
    pub media_format: MediaFormat,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum GalleryCatalogSource {
    Network,
    Cache,
    Bundled,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct LoadedGalleryCatalog {
    pub catalog: GalleryCatalog,
    pub source: GalleryCatalogSource,
}

#[derive(Debug)]
struct MemoizedCatalog {
    loaded: LoadedGalleryCatalog,
    /// When the data left the network; `None` for the bundled fallback, which is never fresh.
    fetched_at: Option<SystemTime>,
}

/// Community Gallery client: catalog, verified previews/downloads, and direct-URL imports.
///
/// Thread-safe: share one instance. Its HTTP client is blocking, so call it from worker threads,
/// never from inside an async runtime.
#[derive(Debug)]
pub struct Gallery {
    root: PathBuf,
    catalog_url: &'static str,
    /// Built on first use: building spawns and waits on a runtime thread, which `open` should not.
    client: Mutex<Option<Client>>,
    catalog: Mutex<Option<MemoizedCatalog>>,
    /// Serializes writes into `previews/` and `downloads/`, which use fixed per-item paths.
    assets: Mutex<()>,
}

impl Gallery {
    /// Opens the Gallery cache under `<data_root>/gallery`.
    ///
    /// # Errors
    /// Returns an error when the cache folders or the HTTP client cannot be created.
    pub fn open(data_root: impl AsRef<Path>) -> Result<Self, CoreError> {
        Self::open_with_catalog_url(data_root.as_ref(), CATALOG_URL)
    }

    fn open_with_catalog_url(
        data_root: &Path,
        catalog_url: &'static str,
    ) -> Result<Self, CoreError> {
        let root = data_root.join("gallery");
        for directory in ["previews", "downloads", "imports"] {
            fs::create_dir_all(root.join(directory))?;
        }
        Ok(Self {
            root,
            catalog_url,
            client: Mutex::new(None),
            catalog: Mutex::new(None),
            assets: Mutex::new(()),
        })
    }

    /// Returns the catalog from memory, the disk cache, the network, or the bundled copy, in that
    /// order. `refresh` skips both caches and tries the network first.
    ///
    /// # Errors
    /// Returns an error when even the bundled catalog cannot be read or the cache cannot be saved.
    pub fn catalog(&self, refresh: bool) -> Result<LoadedGalleryCatalog, CoreError> {
        let mut memo = lock(&self.catalog);
        if !refresh
            && let Some(memo) = memo.as_ref()
            && memo.fetched_at.is_some_and(is_fresh)
        {
            return Ok(memo.loaded.clone());
        }
        let fresh = self.load_catalog(refresh)?;
        let loaded = fresh.loaded.clone();
        *memo = Some(fresh);
        Ok(loaded)
    }

    /// Returns a verified local preview file for a catalog item.
    ///
    /// # Errors
    /// Returns an error when the item is unknown or the preview cannot be fetched and verified.
    pub fn preview_path(&self, item_id: &str) -> Result<PathBuf, CoreError> {
        let item = self.find_item(item_id)?;
        self.cache_asset("previews", &item.id, &item.preview)
    }

    /// Downloads, verifies, and imports one catalog item with its title and tags.
    ///
    /// # Errors
    /// Returns an error when the item is unknown, its download fails verification, or the import fails.
    pub fn import_item(
        &self,
        library: &Library,
        item_id: &str,
    ) -> Result<ImportOutcome, CoreError> {
        let item = self.find_item(item_id)?;
        let path = self.cache_asset("downloads", &item.id, &item.download)?;
        library.import_file_with_metadata(&path, &item.title, &item.tags)
    }

    /// Downloads a public HTTPS media URL and imports it. Addresses on this machine or a private
    /// network are refused, including through redirects and DNS answers.
    ///
    /// # Errors
    /// Returns an error when the URL or name is invalid, the download fails, or the import fails.
    pub fn import_url(
        &self,
        library: &Library,
        url: &str,
        name: Option<&str>,
    ) -> Result<ImportOutcome, CoreError> {
        let parsed = Url::parse(url)
            .map_err(|_| CoreError::InvalidInput("Enter a valid HTTPS media URL.".into()))?;
        let display_name = match name.map(str::trim) {
            Some(value) if !value.is_empty() => value.to_owned(),
            _ => suggested_name(&parsed),
        };
        if display_name.chars().count() > 120 {
            return Err(CoreError::InvalidInput(
                "The name must contain 1–120 characters.".into(),
            ));
        }
        let mut response = self.get(parsed)?;
        if response
            .content_length()
            .is_some_and(|length| length > ASSET_MAX_BYTES)
        {
            return Err(too_large());
        }
        let temporary = self
            .root
            .join("imports")
            .join(format!(".url-import-{}.part", uuid::Uuid::new_v4()));
        let cleanup = guard(temporary, |path| drop(fs::remove_file(path)));
        let output = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&*cleanup)?;
        stream_response(&mut response, output, ASSET_MAX_BYTES, None)?;
        library.import_file_with_metadata(&cleanup, &display_name, &[])
    }

    fn load_catalog(&self, refresh: bool) -> Result<MemoizedCatalog, CoreError> {
        let cache_path = self.root.join("catalog.v1.json");
        let cached = || -> Option<MemoizedCatalog> {
            let modified = cache_path.metadata().ok()?.modified().ok()?;
            Some(MemoizedCatalog {
                loaded: LoadedGalleryCatalog {
                    catalog: read_catalog_file(&cache_path).ok()?,
                    source: GalleryCatalogSource::Cache,
                },
                fetched_at: Some(modified),
            })
        };
        if !refresh
            && let Some(memo) = cached()
            && memo.fetched_at.is_some_and(is_fresh)
        {
            return Ok(memo);
        }
        if let Ok(bytes) = self.download_bytes(self.catalog_url, CATALOG_MAX_BYTES)
            && let Ok(catalog) = parse_catalog(&bytes)
        {
            write_atomic(&cache_path, &bytes)?;
            return Ok(MemoizedCatalog {
                loaded: LoadedGalleryCatalog {
                    catalog,
                    source: GalleryCatalogSource::Network,
                },
                fetched_at: Some(SystemTime::now()),
            });
        }
        // A stale disk copy keeps its old age, so the next call retries the network.
        if let Some(memo) = cached() {
            return Ok(memo);
        }
        Ok(MemoizedCatalog {
            loaded: LoadedGalleryCatalog {
                catalog: parse_catalog(BUNDLED_CATALOG)?,
                source: GalleryCatalogSource::Bundled,
            },
            fetched_at: None,
        })
    }

    fn find_item(&self, item_id: &str) -> Result<GalleryItem, CoreError> {
        self.catalog(false)?
            .catalog
            .items
            .into_iter()
            .find(|item| item.id == item_id)
            .ok_or_else(|| CoreError::NotFound {
                entity: "Gallery item",
                id: item_id.into(),
            })
    }

    fn cache_asset(
        &self,
        directory: &str,
        item_id: &str,
        asset: &GalleryAsset,
    ) -> Result<PathBuf, CoreError> {
        let _assets = lock(&self.assets);
        let destination = self
            .root
            .join(directory)
            .join(format!("{item_id}.{}", asset.media_format.extension()));
        if verify_file(&destination, asset)? {
            return Ok(destination);
        }
        if let Some((_, bytes)) = BUNDLED_ASSETS
            .iter()
            .find(|(hash, _)| *hash == asset.sha256)
        {
            if u64::try_from(bytes.len()).ok() != Some(asset.size_bytes)
                || hash_bytes(bytes) != asset.sha256
            {
                return Err(integrity_error(item_id));
            }
            write_atomic(&destination, bytes)?;
        } else {
            self.download_verified(asset, &destination)?;
        }
        if !verify_file(&destination, asset)? {
            drop(fs::remove_file(&destination));
            return Err(integrity_error(item_id));
        }
        Ok(destination)
    }

    fn download_verified(&self, asset: &GalleryAsset, destination: &Path) -> Result<(), CoreError> {
        let mut response = self.get(validate_https_url(&asset.url)?)?;
        if response
            .content_length()
            .is_some_and(|length| length > asset.size_bytes)
        {
            return Err(integrity_error(&asset.url));
        }
        let temporary =
            destination.with_extension(format!("{}.part", asset.media_format.extension()));
        let cleanup = guard(temporary, |path| drop(fs::remove_file(path)));
        let output = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&*cleanup)?;
        stream_response(
            &mut response,
            output,
            asset.size_bytes,
            Some((&asset.sha256, asset.size_bytes)),
        )?;
        fs::rename(&*cleanup, destination)?;
        drop(ScopeGuard::into_inner(cleanup));
        Ok(())
    }

    fn download_bytes(&self, url: &str, maximum_bytes: u64) -> Result<Vec<u8>, CoreError> {
        let response = self.get(validate_https_url(url)?)?;
        if response
            .content_length()
            .is_some_and(|length| length > maximum_bytes)
        {
            return Err(CoreError::InvalidData(
                "The remote catalog is too large.".into(),
            ));
        }
        let mut bytes = Vec::new();
        response.take(maximum_bytes + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 > maximum_bytes {
            return Err(CoreError::InvalidData(
                "The remote catalog is too large.".into(),
            ));
        }
        Ok(bytes)
    }

    fn client(&self) -> Result<Client, CoreError> {
        let mut client = lock(&self.client);
        if let Some(client) = client.as_ref() {
            return Ok(client.clone());
        }
        let built = Self::build_client()?;
        *client = Some(built.clone());
        Ok(built)
    }

    fn build_client() -> Result<Client, CoreError> {
        // shortcut: with an HTTP(S)_PROXY set, the proxy resolves host names, so only IP-literal
        // URLs are screened; disable proxies here if untrusted URLs must never reach a LAN.
        Client::builder()
            .connect_timeout(CONNECT_TIMEOUT)
            .timeout(NETWORK_TIMEOUT)
            .redirect(redirect::Policy::custom(|attempt| {
                if attempt.previous().len() >= MAX_REDIRECTS {
                    attempt.error("too many redirects")
                } else if let Err(error) = check_url(attempt.url()) {
                    attempt.error(error.to_string())
                } else {
                    attempt.follow()
                }
            }))
            .dns_resolver(Arc::new(PublicAddressResolver))
            .user_agent(concat!("MuMoDesk/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|error| network_error(&error))
    }

    /// Every request goes through here, so IP-literal hosts are screened before any socket opens.
    fn get(&self, url: Url) -> Result<reqwest::blocking::Response, CoreError> {
        check_url(&url)?;
        self.client()?
            .get(url)
            .send()
            .and_then(reqwest::blocking::Response::error_for_status)
            .map_err(|error| network_error(&error))
    }
}

/// Resolves host names and refuses the answer unless every address is on the public internet,
/// so DNS cannot point a public-looking name (or a rebinding one) at this machine or the LAN.
struct PublicAddressResolver;

impl Resolve for PublicAddressResolver {
    fn resolve(&self, name: Name) -> Resolving {
        Box::pin(async move {
            let addresses = tokio::net::lookup_host((name.as_str(), 0))
                .await?
                .collect::<Vec<SocketAddr>>();
            if addresses.is_empty() || !addresses.iter().all(|address| is_public(address.ip())) {
                return Err(Box::new(blocked_address()) as Box<dyn std::error::Error + Send + Sync>);
            }
            Ok(Box::new(addresses.into_iter()) as Addrs)
        })
    }
}

/// Accepts HTTPS URLs without credentials whose host is not a non-public IP literal. Host names
/// are screened later by `PublicAddressResolver`.
fn check_url(url: &Url) -> Result<(), CoreError> {
    let Some(host) = url.host_str() else {
        return Err(CoreError::InvalidInput("Media URLs must use HTTPS.".into()));
    };
    if url.scheme() != "https" || !url.username().is_empty() || url.password().is_some() {
        return Err(CoreError::InvalidInput(
            "Media URLs must use HTTPS without embedded credentials.".into(),
        ));
    }
    if let Ok(address) = host
        .trim_start_matches('[')
        .trim_end_matches(']')
        .parse::<IpAddr>()
        && !is_public(address)
    {
        return Err(blocked_input());
    }
    Ok(())
}

fn is_public(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(v4) => {
            let [first, second, ..] = v4.octets();
            let carrier_nat = first == 100 && second & 0b1100_0000 == 64;
            !(first == 0
                || carrier_nat
                || v4.is_private()
                || v4.is_loopback()
                || v4.is_link_local()
                || v4.is_broadcast()
                || v4.is_documentation()
                || v4.is_multicast())
        }
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or_else(
            || {
                !(v6.is_loopback()
                    || v6.is_unspecified()
                    || v6.is_unique_local()
                    || v6.is_unicast_link_local()
                    || v6.is_multicast())
            },
            |v4| is_public(IpAddr::V4(v4)),
        ),
    }
}

const BLOCKED_MESSAGE: &str = "Media URLs must point to a public internet address.";

fn blocked_address() -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, BLOCKED_MESSAGE)
}

fn blocked_input() -> CoreError {
    CoreError::InvalidInput(BLOCKED_MESSAGE.into())
}

/// Reports a refused address as invalid input and anything else as a network failure.
fn network_error(error: &reqwest::Error) -> CoreError {
    let mut source = error.source();
    while let Some(cause) = source {
        if cause.to_string().contains(BLOCKED_MESSAGE) {
            return blocked_input();
        }
        source = cause.source();
    }
    CoreError::Network(error.to_string())
}

fn integrity_error(item: &str) -> CoreError {
    CoreError::InvalidData(format!(
        "The Gallery file for {item} failed integrity verification. Refresh the Gallery and try again."
    ))
}

fn too_large() -> CoreError {
    CoreError::InvalidInput("The remote media file is larger than 100 MiB.".into())
}

fn read_catalog_file(path: &Path) -> Result<GalleryCatalog, CoreError> {
    if path.metadata()?.len() > CATALOG_MAX_BYTES {
        return Err(CoreError::InvalidData(
            "The cached catalog is too large.".into(),
        ));
    }
    parse_catalog(&fs::read(path)?)
}

fn parse_catalog(bytes: &[u8]) -> Result<GalleryCatalog, CoreError> {
    let catalog: GalleryCatalog = serde_json::from_slice(bytes).map_err(|error| {
        CoreError::InvalidData(format!("The Gallery catalog is invalid: {error}"))
    })?;
    validate_catalog(&catalog)?;
    Ok(catalog)
}

fn invalid(message: impl Into<String>) -> CoreError {
    CoreError::InvalidData(message.into())
}

fn validate_catalog(catalog: &GalleryCatalog) -> Result<(), CoreError> {
    if catalog.schema_version != CATALOG_SCHEMA_VERSION {
        return Err(invalid(format!(
            "unsupported schema version {}",
            catalog.schema_version
        )));
    }
    if catalog.revision == 0 {
        return Err(invalid("catalog revision must be positive"));
    }
    if catalog.items.is_empty() || catalog.items.len() > 500 {
        return Err(invalid("catalog must contain 1–500 items"));
    }
    let mut identifiers = HashSet::new();
    for item in &catalog.items {
        if !valid_identifier(&item.id) || !identifiers.insert(item.id.as_str()) {
            return Err(invalid(format!("invalid or duplicate item ID {}", item.id)));
        }
        validate_text("title", &item.title, 120)?;
        validate_text("description", &item.description, 500)?;
        validate_text("author", &item.author, 120)?;
        validate_text("license name", &item.license_name, 80)?;
        validate_https_url(&item.license_url)?;
        validate_https_url(&item.source_url)?;
        if item.tags.is_empty() || item.tags.len() > 20 {
            return Err(invalid(format!("item {} must contain 1–20 tags", item.id)));
        }
        let mut tags = HashSet::new();
        for tag in &item.tags {
            validate_text("tag", tag, 32)?;
            if !tags.insert(tag.to_lowercase()) {
                return Err(invalid(format!("item {} contains duplicate tags", item.id)));
            }
        }
        validate_asset(&item.preview)?;
        validate_asset(&item.download)?;
    }
    Ok(())
}

fn validate_asset(asset: &GalleryAsset) -> Result<(), CoreError> {
    validate_https_url(&asset.url)?;
    if asset.size_bytes == 0 || asset.size_bytes > ASSET_MAX_BYTES {
        return Err(invalid("asset size is outside the supported range"));
    }
    if asset.sha256.len() != 64
        || !asset
            .sha256
            .bytes()
            .all(|value| value.is_ascii_digit() || (b'a'..=b'f').contains(&value))
    {
        return Err(invalid("asset SHA-256 must be lowercase hexadecimal"));
    }
    if !matches!(
        asset.media_format,
        MediaFormat::Gif
            | MediaFormat::Apng
            | MediaFormat::Webp
            | MediaFormat::Png
            | MediaFormat::Jpeg
    ) {
        return Err(invalid("gallery assets must use a supported image format"));
    }
    Ok(())
}

fn validate_text(label: &str, value: &str, maximum: usize) -> Result<(), CoreError> {
    let length = value.trim().chars().count();
    if length == 0 || length > maximum {
        return Err(invalid(format!(
            "{label} must contain 1–{maximum} characters"
        )));
    }
    Ok(())
}

fn valid_identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 80
        && value.split('-').all(|segment| {
            !segment.is_empty()
                && segment
                    .bytes()
                    .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
        })
}

fn validate_https_url(value: &str) -> Result<Url, CoreError> {
    let url = Url::parse(value).map_err(|_| invalid("catalog URL is invalid"))?;
    if url.scheme() != "https"
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(invalid(
            "gallery URLs must use HTTPS without embedded credentials",
        ));
    }
    Ok(url)
}

fn stream_response(
    response: &mut impl Read,
    output: File,
    maximum_bytes: u64,
    expected: Option<(&str, u64)>,
) -> Result<(), CoreError> {
    let mut writer = BufWriter::new(output);
    let mut hasher = Sha256::new();
    let mut total = 0_u64;
    let mut buffer = vec![0_u8; 64 * 1024];
    loop {
        let read = response.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        total = total.saturating_add(read as u64);
        if total > maximum_bytes {
            return Err(match expected {
                Some(_) => integrity_error("remote asset"),
                None => too_large(),
            });
        }
        hasher.update(&buffer[..read]);
        writer.write_all(&buffer[..read])?;
    }
    writer.flush()?;
    writer.get_ref().sync_all()?;
    if let Some((hash, size)) = expected
        && (total != size || format!("{:x}", hasher.finalize()) != hash)
    {
        return Err(integrity_error("remote asset"));
    }
    Ok(())
}

fn suggested_name(url: &Url) -> String {
    url.path_segments()
        .and_then(Iterator::last)
        .map(|segment| segment.rsplit_once('.').map_or(segment, |(stem, _)| stem))
        .map(|value| value.replace(['-', '_'], " "))
        .filter(|value| !value.trim().is_empty() && value.chars().count() <= 120)
        .unwrap_or_else(|| "Downloaded animation".into())
}

fn verify_file(path: &Path, asset: &GalleryAsset) -> Result<bool, CoreError> {
    if !path.is_file() || path.metadata()?.len() != asset.size_bytes {
        return Ok(false);
    }
    let mut hasher = Sha256::new();
    io::copy(&mut BufReader::new(File::open(path)?), &mut hasher)?;
    Ok(format!("{:x}", hasher.finalize()) == asset.sha256)
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), CoreError> {
    let parent = path
        .parent()
        .ok_or_else(|| invalid("cache path has no parent"))?;
    fs::create_dir_all(parent)?;
    let temporary = parent.join(format!(".write-{}.part", uuid::Uuid::new_v4()));
    let cleanup = guard(temporary, |path| drop(fs::remove_file(path)));
    let mut writer = BufWriter::new(File::create(&*cleanup)?);
    writer.write_all(bytes)?;
    writer.flush()?;
    writer.get_ref().sync_all()?;
    drop(writer);
    fs::rename(&*cleanup, path)?;
    drop(ScopeGuard::into_inner(cleanup));
    Ok(())
}

fn is_fresh(time: SystemTime) -> bool {
    time.elapsed().is_ok_and(|age| age <= CATALOG_CACHE_MAX_AGE)
}

fn hash_bytes(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Refused by the IP-literal check before any socket opens, so tests never touch the network.
    const OFFLINE_CATALOG_URL: &str = "https://127.0.0.1/catalog.v1.json";

    fn offline_gallery(data_root: &Path) -> Result<Gallery, CoreError> {
        Gallery::open_with_catalog_url(data_root, OFFLINE_CATALOG_URL)
    }

    #[test]
    fn bundled_catalog_and_assets_pass_integrity_validation() -> Result<(), CoreError> {
        let catalog = parse_catalog(BUNDLED_CATALOG)?;
        assert_eq!(catalog.items.len(), BUNDLED_ASSETS.len());
        for item in catalog.items {
            let (_, bytes) = BUNDLED_ASSETS
                .iter()
                .find(|(hash, _)| *hash == item.download.sha256)
                .ok_or_else(|| integrity_error(&item.id))?;
            assert_eq!(
                u64::try_from(bytes.len()).ok(),
                Some(item.download.size_bytes)
            );
            assert_eq!(hash_bytes(bytes), item.download.sha256);
        }
        Ok(())
    }

    #[test]
    fn rejects_insecure_urls_and_invalid_identifiers() -> Result<(), CoreError> {
        assert!(validate_https_url("http://example.com/file.gif").is_err());
        assert!(valid_identifier("pixel-bloom"));
        assert!(!valid_identifier("Pixel Bloom"));
        let url = validate_https_url("https://example.com/neon-orbit.gif")?;
        assert_eq!(suggested_name(&url), "neon orbit");
        Ok(())
    }

    #[test]
    fn only_public_addresses_are_allowed() {
        for blocked in [
            "127.0.0.1",
            "10.1.2.3",
            "172.16.0.1",
            "192.168.1.1",
            "169.254.169.254",
            "0.0.0.0",
            "100.64.0.1",
            "255.255.255.255",
            "224.0.0.1",
            "::1",
            "::",
            "fd00::1",
            "fe80::1",
            "::ffff:127.0.0.1",
            "::ffff:192.168.0.1",
        ] {
            assert!(blocked.parse().is_ok_and(|ip| !is_public(ip)), "{blocked}");
        }
        for public in [
            "1.1.1.1",
            "8.8.8.8",
            "100.128.0.1",
            "2606:4700::1111",
            "::ffff:8.8.8.8",
        ] {
            assert!(public.parse().is_ok_and(is_public), "{public}");
        }
    }

    #[test]
    fn redirect_and_url_checks_refuse_local_ip_literals() -> Result<(), CoreError> {
        for blocked in [
            "https://127.0.0.1/a.gif",
            "https://[::1]/a.gif",
            "https://10.0.0.8:8443/a",
        ] {
            let url = Url::parse(blocked).map_err(|_| invalid("test URL"))?;
            assert!(
                matches!(check_url(&url), Err(CoreError::InvalidInput(_))),
                "{blocked}"
            );
        }
        for refused in [
            "http://example.com/a.gif",
            "https://user:pass@example.com/a.gif",
        ] {
            let url = Url::parse(refused).map_err(|_| invalid("test URL"))?;
            assert!(check_url(&url).is_err(), "{refused}");
        }
        let public = Url::parse("https://example.com/a.gif").map_err(|_| invalid("test URL"))?;
        check_url(&public)
    }

    #[test]
    fn import_url_refuses_local_hosts_before_writing_anything()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::TempDir::new()?;
        let library = Library::open(temp.path())?;
        let gallery = offline_gallery(temp.path())?;
        for url in [
            "https://127.0.0.1/a.gif",
            "https://localhost/a.gif",
            "https://[::1]:8443/a.gif",
        ] {
            let result = gallery.import_url(&library, url, None);
            assert!(
                matches!(&result, Err(CoreError::InvalidInput(message)) if message == BLOCKED_MESSAGE),
                "{url}: {result:?}"
            );
        }
        assert_eq!(
            fs::read_dir(temp.path().join("gallery/imports"))?.count(),
            0
        );
        assert_eq!(
            library.list_media(&crate::LibraryQuery::default())?.total,
            0
        );
        Ok(())
    }

    #[test]
    fn offline_catalog_falls_back_to_bundled_and_imports_bundled_items()
    -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::TempDir::new()?;
        let library = Library::open(temp.path())?;
        let gallery = offline_gallery(temp.path())?;

        let loaded = gallery.catalog(false)?;
        assert_eq!(loaded.source, GalleryCatalogSource::Bundled);
        let item = loaded
            .catalog
            .items
            .first()
            .ok_or("bundled catalog is empty")?;
        let preview = gallery.preview_path(&item.id)?;
        assert!(verify_file(&preview, &item.preview)?);
        assert!(matches!(
            gallery.import_item(&library, &item.id)?,
            ImportOutcome::Imported { .. }
        ));
        assert!(matches!(
            gallery.preview_path("missing-item"),
            Err(CoreError::NotFound { .. })
        ));
        Ok(())
    }

    #[test]
    fn fresh_catalogs_are_served_from_memory() -> Result<(), Box<dyn std::error::Error>> {
        let temp = tempfile::TempDir::new()?;
        let gallery = offline_gallery(temp.path())?;
        let cache_path = temp.path().join("gallery/catalog.v1.json");
        fs::write(&cache_path, BUNDLED_CATALOG)?;

        assert_eq!(gallery.catalog(false)?.source, GalleryCatalogSource::Cache);
        fs::write(&cache_path, b"not json")?;
        assert_eq!(gallery.catalog(false)?.source, GalleryCatalogSource::Cache);
        // refresh bypasses memory; the network is refused and the corrupt disk copy is skipped.
        assert_eq!(gallery.catalog(true)?.source, GalleryCatalogSource::Bundled);
        Ok(())
    }
}
