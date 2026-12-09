//! MRDesk-only signed release discovery and verified download. No installer execution.
mod download;
// Internal staging handoff remains inactive until privileged entry is wired.
#[allow(dead_code)]
mod staging;
// No UI/IPC activation until a protected signed worker is packaged.
#[allow(dead_code)]
mod elevation;
mod authenticode;
pub(crate) mod session_gate;
pub(crate) mod session_lock;
mod process_inventory;
use hbb_common::{
    anyhow::{anyhow, Context},
    base64::{engine::general_purpose::STANDARD, Engine as _},
    sodiumoxide::{self, crypto::sign::{verify_detached, PublicKey, Signature}},
    ResultType,
};
use serde_derive::Deserialize;
use serde_json::{json, Value};
use std::{io::Read, sync::Mutex, time::Duration};

const VERSION: &str = include_str!("../res/mrdesk/technician-version.txt");
const RELEASE_BASE: &str = "https://github.com/raffaelpereirasilva94-rgb/rustdesk/releases/";
const MANIFEST: &str = "mrdesk-technician-update.json";
const SIGN_CONTEXT: &[u8] = b"MRDesk technician update manifest v1\n";
const MAX_METADATA: u64 = 64 * 1024;
const MAX_MSI: u64 = 500 * 1024 * 1024;
const MSI_NAME: &str = "MRDesk-Tecnico.msi";
static CHECK_LOCK: Mutex<()> = Mutex::new(());

fn version() -> &'static str { VERSION.trim() }

pub(crate) fn product_version() -> &'static str {
    match crate::common::mrdesk_release_profile() {
        Some("technician") => version(),
        Some("client") => "0.2.0",
        _ => "",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct ReleaseVersion(u8, u8, u16);

fn parse_version(value: &str) -> ResultType<ReleaseVersion> {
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
struct Manifest {
    schema_version: u32,
    app: String,
    role: String,
    channel: String,
    platform: String,
    arch: String,
    format: String,
    version: String,
    file_name: String,
    url: String,
    size: u64,
    sha256: String,
}

fn verify_manifest(raw: &[u8], signature: &[u8], key: &PublicKey) -> ResultType<Manifest> {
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

fn trusted_key() -> ResultType<Option<PublicKey>> {
    let Some(encoded) = option_env!("MRDESK_UPDATE_PUBLIC_KEY") else { return Ok(None); };
    if encoded.is_empty() { return Ok(None); }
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

fn trusted_asset_url(url: &url::Url) -> bool {
    url.scheme() == "https" && url.username().is_empty() && url.password().is_none()
        && url.port().is_none() && matches!(url.host_str(),
            Some("github.com" | "release-assets.githubusercontent.com" | "objects.githubusercontent.com"))
}

fn fetch(client: &reqwest::blocking::Client, url: &str, max: u64) -> ResultType<Option<Vec<u8>>> {
    let response = client.get(url).send()?;
    if response.status() == reqwest::StatusCode::NOT_FOUND { return Ok(None); }
    let response = response.error_for_status()?;
    let mut raw = Vec::new();
    response.take(max + 1).read_to_end(&mut raw)?;
    if raw.len() as u64 > max { return Err(anyhow!("update metadata exceeds limit")); }
    Ok(Some(raw))
}

fn installed_technician() -> bool {
    crate::common::mrdesk_release_profile() == Some("technician")
        && cfg!(target_arch = "x86_64")
        && crate::platform::windows::is_msi_installed().unwrap_or(false)
        && crate::platform::windows::is_cur_exe_the_installed()
}

fn http_client(timeout: Duration) -> ResultType<reqwest::blocking::Client> {
    Ok(reqwest::blocking::Client::builder()
        .use_rustls_tls()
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

fn check_impl() -> ResultType<Value> {
    if !installed_technician() {
        return Ok(json!({"status":"unsupported"}));
    }
    if !authenticode::publisher_configured() {
        return Ok(json!({"status":"unconfigured","current":version()}));
    }
    let Some(key) = trusted_key()? else {
        return Ok(json!({"status":"unconfigured","current":version()}));
    };
    let _guard = CHECK_LOCK.try_lock().map_err(|_| anyhow!("update check already running"))?;
    let client = http_client(Duration::from_secs(30))?;
    let manifest_url = authenticode::discovery_url();
    let Some(raw) = fetch(&client, &manifest_url, MAX_METADATA)? else {
        return Ok(json!({"status":"no_release","current":version()}));
    };
    let signature = fetch(&client, &format!("{manifest_url}.sig"), 256)?
        .ok_or_else(|| anyhow!("signed release metadata has no signature"))?;
    let manifest = verify_manifest(&raw, &signature, &key)?;
    if parse_version(&manifest.version)? <= parse_version(version())? {
        return Ok(json!({"status":"current","current":version()}));
    }
    // No executable URL exposed to Flutter; download re-verifies the exact release.
    Ok(json!({"status":"available","current":version(),"latest":manifest.version}))
}

pub(crate) fn download_command(key: &str) -> Option<String> {
    if let Some(version) = key.strip_prefix("mrdesk-update-download-start:") {
        return Some(download::start(version));
    }
    if let Some(id) = key.strip_prefix("mrdesk-update-download-status:") {
        return Some(download::status(id));
    }
    if let Some(id) = key.strip_prefix("mrdesk-update-download-cancel:") {
        return Some(download::cancel(id));
    }
    None
}

pub(crate) fn check() -> String {
    match check_impl() {
        Ok(value) => value.to_string(),
        Err(_) => json!({"status":"error","current":version()}).to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::sodiumoxide::crypto::sign::{keypair_from_seed, sign_detached, Seed};

    fn fixture() -> Value {
        json!({"schema_version":1,"app":"mrdesk","role":"technician",
            "channel":authenticode::channel(),"platform":"windows","arch":"x86_64","format":"msi",
            "version":"0.3.1","file_name":MSI_NAME,
            "url":format!("{RELEASE_BASE}download/{}/{MSI_NAME}", authenticode::release_tag("0.3.1")),
            "size":100,"sha256":"a".repeat(64)})
    }

    fn signed(v: &Value) -> (Vec<u8>, Vec<u8>, PublicKey) {
        sodiumoxide::init().unwrap();
        // Deterministic fixture only; never trusted by release code.
        let (public, private) = keypair_from_seed(&Seed([7; 32]));
        let raw = serde_json::to_vec(v).unwrap();
        let mut message = SIGN_CONTEXT.to_vec();
        message.extend_from_slice(&raw);
        let signature = STANDARD.encode(sign_detached(&message, &private).to_bytes()).into_bytes();
        (raw, signature, public)
    }

    #[test]
    fn version_order_and_msi_limits() {
        assert!(parse_version(version()).is_ok());
        assert!(parse_version("0.3.10").unwrap() > parse_version("0.3.9").unwrap());
        for bad in ["0.0.0","0.3","0.3.1.0","v0.3.1","0.03.1","256.0.0",
                    "0.256.0","0.3.65536","0.3.1-beta","0.3.-1"] {
            assert!(parse_version(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn verifies_signature_and_rejects_tampering() {
        let (mut raw, signature, public) = signed(&fixture());
        assert_eq!(verify_manifest(&raw, &signature, &public).unwrap().version, "0.3.1");
        raw.push(b' ');
        assert!(verify_manifest(&raw, &signature, &public).is_err());
        let (raw, signature, _) = signed(&fixture());
        let (wrong, _) = keypair_from_seed(&Seed([8; 32]));
        assert!(verify_manifest(&raw, &signature, &wrong).is_err());
    }

    #[test]
    fn rejects_even_validly_signed_wrong_artifacts() {
        for (key, value) in [
            ("role", json!("client")), ("app", json!("rustdesk")), ("arch", json!("x86")),
            ("channel", json!("beta")), ("format", json!("exe")),
            ("file_name", json!("other.msi")), ("url", json!("https://example.com/a.msi")),
            ("size", json!(0)), ("size", json!(MAX_MSI+1)), ("sha256", json!("bad")),
            ("version", json!("0.3.2")), ("schema_version", json!(2)),
        ] {
            let mut fixture = fixture();
            fixture[key] = value;
            let (raw, signature, public) = signed(&fixture);
            assert!(verify_manifest(&raw, &signature, &public).is_err(), "{key}");
        }
    }

    #[test]
    fn restricts_redirects() {
        for allowed in ["https://github.com/a","https://release-assets.githubusercontent.com/a"] {
            assert!(trusted_asset_url(&url::Url::parse(allowed).unwrap()));
        }
        for denied in ["http://github.com/a","https://github.com.evil.invalid/a",
                       "https://user@github.com/a","https://example.com/a"] {
            assert!(!trusted_asset_url(&url::Url::parse(denied).unwrap()));
        }
    }
}
