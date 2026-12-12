//! MRDesk-only signed release discovery and verified download. No installer execution.
mod download;
mod cache;
mod release_contract;
mod file_verify;
use release_contract::*;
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

static CHECK_LOCK: Mutex<()> = Mutex::new(());

pub(crate) fn product_version() -> &'static str {
    match crate::common::mrdesk_release_profile() {
        Some("technician") => version(),
        Some("client") => "0.2.0",
        _ => "",
    }
}

fn installed_technician() -> bool {
    crate::common::mrdesk_release_profile() == Some("technician")
        && cfg!(target_arch = "x86_64")
        && crate::platform::windows::is_msi_installed().unwrap_or(false)
        && crate::platform::windows::is_cur_exe_the_installed()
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
        download::cancel_automatic();
        if manifest.version == version() {
            download::cleanup_installed(&manifest);
        }
        return Ok(json!({"status":"current","current":version()}));
    }
    // No executable URL exposed to Flutter; download re-verifies the exact release.
    Ok(json!({"status":"available","current":version(),"latest":manifest.version}))
}

pub(crate) fn download_command(key: &str) -> Option<String> {
    if let Some(version) = key.strip_prefix("mrdesk-update-download-auto:") {
        return Some(download::start(version, true));
    }
    if let Some(version) = key.strip_prefix("mrdesk-update-download-start:") {
        return Some(download::start(version, false));
    }
    if let Some(id) = key.strip_prefix("mrdesk-update-download-status:") {
        return Some(download::status(id));
    }
    if let Some(id) = key.strip_prefix("mrdesk-update-download-cancel:") {
        return Some(download::cancel(id));
    }
    None
}

pub(crate) fn close_requested() -> bool {
    session_lock::close_requested()
}

pub(crate) fn ui_start(requested: &str) -> String {
    elevation::request_from_ui(requested).to_string()
}

// Packaging-only observation of compiled flags; no installed-state probe,
// session reservation, network request or UAC.
pub(crate) fn homologation_build_ready() -> bool {
    crate::common::mrdesk_release_profile() == Some("technician")
        && cfg!(target_arch = "x86_64")
        && authenticode::homologation()
        && option_env!("MRDESK_UPDATE_SESSION_GATE") == Some("1")
        && matches!(trusted_key(), Ok(Some(_)))
}

pub(crate) fn ui_status() -> String {
    elevation::ui_readiness().to_string()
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
