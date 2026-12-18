//! Shared signed release contract for the UI and isolated worker.
use super::*;

pub(super) const VERSION: &str = include_str!("../../res/mrdesk/technician-version.txt");
pub(super) const RELEASE_BASE: &str = "https://github.com/raffaelpereirasilva94-rgb/rustdesk/releases/";
pub(super) const MANIFEST: &str = "mrdesk-technician-update.json";
pub(super) const SIGN_CONTEXT: &[u8] = b"MRDesk technician update manifest v1\n";
pub(super) const MAX_METADATA: u64 = 64 * 1024;
pub(super) const MAX_MSI: u64 = 500 * 1024 * 1024;
pub(super) const MSI_NAME: &str = "MRDesk-Tecnico.msi";
pub(super) fn version() -> &'static str { VERSION.trim() }

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct ReleaseVersion(u8, u8, u16);

pub(super) fn parse_version(value: &str) -> ResultType<ReleaseVersion> {
    let parts: Vec<_> = value.split('.').collect();
    if parts.len() != 3 || parts.iter().any(|p| {
        p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()) ||
            (p.len() > 1 && p.starts_with('0'))
    }) {
        return Err(anyhow!("invalid MRDesk release version"));
    }
    let v = ReleaseVersion(parts[0].parse()?, parts[1].parse()?, parts[2].parse()?);
    if v == ReleaseVersion(0, 0, 0) {
        return Err(anyhow!("invalid zero release"));
    }
    Ok(v)
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Manifest {
    pub(super) schema_version: u32,
    pub(super) app: String,
    pub(super) role: String,
    pub(super) channel: String,
    pub(super) platform: String,
    pub(super) arch: String,
    pub(super) format: String,
    pub(super) version: String,
    pub(super) file_name: String,
    pub(super) url: String,
    pub(super) size: u64,
    pub(super) sha256: String,
}

pub(super) fn verify_manifest(raw: &[u8], signature: &[u8], key: &PublicKey) -> ResultType<Manifest> {
    if raw.len() as u64 > MAX_METADATA || signature.len() > 256 {
        return Err(anyhow!("update metadata exceeds limit"));
    }
    sodiumoxide::init().map_err(|_| anyhow!("signature library initialization failed"))?;
    let encoded = std::str::from_utf8(signature)?.trim();
    let decoded = STANDARD.decode(encoded)?;
    if STANDARD.encode(&decoded) != encoded {
        return Err(anyhow!("noncanonical signature"));
    }
    let sig = Signature::from_bytes(&decoded).map_err(|_| anyhow!("invalid signature encoding"))?;
    let mut signed = SIGN_CONTEXT.to_vec();
    signed.extend_from_slice(raw);
    if !verify_detached(&sig, &signed, key) {
        return Err(anyhow!("invalid MRDesk release signature"));
    }
    let m: Manifest = serde_json::from_slice(raw).context("invalid signed release metadata")?;
    parse_version(&m.version)?;
    let expected_url = format!("{RELEASE_BASE}download/{}/{MSI_NAME}", authenticode::release_tag(&m.version));
    if m.schema_version != 1 || m.app != "mrdesk" || m.role != "technician"
        || m.channel != authenticode::channel() || m.platform != "windows" || m.arch != "x86_64"
        || m.format != "msi" || m.file_name != MSI_NAME || m.url != expected_url
        || m.size == 0 || m.size > MAX_MSI || m.sha256.len() != 64
        || !m.sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(anyhow!("signed metadata is not an approved MRDesk technician MSI"));
    }
    Ok(m)
}

pub(super) fn trusted_key() -> ResultType<Option<PublicKey>> {
    let Some(encoded) = option_env!("MRDESK_UPDATE_PUBLIC_KEY") else { return Ok(None); };
    if encoded.is_empty() { return Ok(None); }
    let Some(expected) = authenticode::approved_update_public_key() else { return Ok(None); };
    if encoded != expected {
        return Err(anyhow!("update signing public key does not match the authorized channel"));
    }
    if Some(encoded) == option_env!("MRDESK_SERVER_KEY") {
        return Err(anyhow!("update signing key must be independent from server key"));
    }
    let decoded = STANDARD.decode(encoded)?;
    if decoded.len() != 32 || STANDARD.encode(&decoded) != encoded
        || decoded.iter().all(|b| *b == 0) {
        return Err(anyhow!("invalid embedded update signing public key"));
    }
    Ok(Some(PublicKey::from_slice(&decoded).ok_or_else(|| anyhow!("invalid update key"))?))
}

pub(super) fn trusted_asset_url(url: &url::Url) -> bool {
    url.scheme() == "https" && url.username().is_empty() && url.password().is_none()
        && url.port().is_none() && matches!(url.host_str(),
            Some("github.com" | "release-assets.githubusercontent.com" | "objects.githubusercontent.com"))
}

pub(super) fn fetch(client: &reqwest::blocking::Client, url: &str, max: u64) -> ResultType<Option<Vec<u8>>> {
    let response = client.get(url).send()?;
    if response.status() == reqwest::StatusCode::NOT_FOUND { return Ok(None); }
    let response = response.error_for_status()?;
    let mut raw = Vec::new();
    response.take(max + 1).read_to_end(&mut raw)?;
    if raw.len() as u64 > max { return Err(anyhow!("update metadata exceeds limit")); }
    Ok(Some(raw))
}

pub(super) fn http_client(timeout: Duration) -> ResultType<reqwest::blocking::Client> {
    build_http_client(timeout, false)
}

#[allow(dead_code)]
pub(super) fn privileged_http_client(timeout: Duration) -> ResultType<reqwest::blocking::Client> {
    build_http_client(timeout, true)
}

fn build_http_client(timeout: Duration, privileged: bool) -> ResultType<reqwest::blocking::Client> {
    let builder = reqwest::blocking::Client::builder();
    // The elevated worker does not inherit user-selected proxy endpoints.
    let builder = if privileged { builder.no_proxy().no_gzip().no_zstd() } else { builder };
    Ok(builder.use_rustls_tls()
        .https_only(true)
        .connect_timeout(Duration::from_secs(15))
        .timeout(timeout)
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 5 || !trusted_asset_url(attempt.url()) {
                attempt.error("untrusted update redirect")
            } else { attempt.follow() }
        }))
        .user_agent("MRDesk-Updater/1")
        .build()?)
}

