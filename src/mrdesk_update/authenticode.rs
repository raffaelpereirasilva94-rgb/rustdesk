//! Separate update trust identities. Stable execution profile prepared; build authorization remains separate.
use super::*;
use std::{ffi::c_void, fs::File, os::windows::{ffi::OsStrExt, io::AsRawHandle}, path::Path};

const HOMOLOGATION_SIGNER_SHA256: &str =
    "9037a342ab6a325b61ce697e2508e2ff4933f7974bac871a1d39e72a10d6393c";
const STABLE_SIGNER_SHA256: &str =
    "bb59fb9e670de2278a78e48a4c4c3e2ccc029f538200aaedb83fcb3274d87ea4";
const HOMOLOGATION_UPDATE_PUBLIC_KEY: &str =
    "NcRbruV6U2gDmb+aghJ2iT28gduJ6AQWbNw2uWU3h58=";
const STABLE_UPDATE_PUBLIC_KEY: &str =
    "EsymPK3Z4nzyWRfBaD+mBND2caqAN8j0YswRVp8OaRc=";

struct TrustProfile {
    signer_sha256: &'static str,
    update_public_key: &'static str,
    authorized: bool,
}

static HOMOLOGATION_TRUST: TrustProfile = TrustProfile {
    signer_sha256: HOMOLOGATION_SIGNER_SHA256,
    update_public_key: HOMOLOGATION_UPDATE_PUBLIC_KEY,
    authorized: true,
};

static STABLE_TRUST: TrustProfile = TrustProfile {
    signer_sha256: STABLE_SIGNER_SHA256,
    update_public_key: STABLE_UPDATE_PUBLIC_KEY,
    // Stable trust is approved for the candidate profile; generation remains
    // independently blocked by build.rs and the packaging build profile.
    authorized: true,
};

fn trust_profile(homologation_mode: bool) -> &'static TrustProfile {
    if homologation_mode { &HOMOLOGATION_TRUST } else { &STABLE_TRUST }
}

fn authorized_trust_for(mode: Option<&str>) -> Option<&'static TrustProfile> {
    let profile = match mode {
        Some("1") => trust_profile(true),
        Some("0") => trust_profile(false),
        _ => return None,
    };
    if profile.authorized { Some(profile) } else { None }
}

fn configured_trust_for(mode: Option<&str>, gate: Option<&str>, role: Option<&str>) -> Option<&'static TrustProfile> {
    // The stable trust profile must match the existing stable build contract.
    // Preserve the previous homologation trust selection.
    if mode == Some("0") && (gate != Some("1") || role != Some("technician")) {
        return None;
    }
    authorized_trust_for(mode)
}

fn configured_trust() -> Option<&'static TrustProfile> {
    configured_trust_for(option_env!("MRDESK_UPDATE_HOMOLOGATION"),
        option_env!("MRDESK_UPDATE_SESSION_GATE"), option_env!("MRDESK_RELEASE_PROFILE"))
}

pub(super) fn homologation() -> bool {
    option_env!("MRDESK_UPDATE_HOMOLOGATION") == Some("1")
}

pub(super) fn publisher_configured() -> bool {
    configured_trust().is_some()
}

// The Desktop and Worker must agree on the authorized execution channel.
pub(super) fn execution_channel() -> Option<&'static str> {
    if publisher_configured()
        && option_env!("MRDESK_UPDATE_SESSION_GATE") == Some("1")
        && option_env!("MRDESK_RELEASE_PROFILE") == Some("technician") {
        Some(channel())
    } else {
        None
    }
}

pub(super) fn approved_update_public_key() -> Option<&'static str> {
    configured_trust().map(|profile| profile.update_public_key)
}

// Reuse the exact same publisher pin for the dedicated worker. No
// alternate signer or runtime-configurable trust source.
pub(super) fn approved_signer() -> Option<[u8; 32]> {
    let profile = configured_trust()?;
    let mut bytes = [0u8; 32];
    for (i, byte) in bytes.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&profile.signer_sha256[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(bytes)
}

pub(super) fn channel() -> &'static str {
    if homologation() { "homologation" } else { "stable" }
}

pub(super) fn release_tag(version: &str) -> String {
    if homologation() { format!("homologacao-v{version}") } else { format!("v{version}") }
}

pub(super) fn discovery_url() -> String {
    if homologation() {
        format!("{RELEASE_BASE}download/mrdesk-homologacao/{MANIFEST}")
    } else {
        format!("{RELEASE_BASE}latest/download/{MANIFEST}")
    }
}

extern "C" {
    fn mrdesk_verify_authenticode(path: *const u16, file: *mut c_void,
        fingerprint: *mut u8) -> i32;
}

fn matches_publisher(fingerprint: &[u8; 32], expected: &str) -> bool {
    let actual: String = fingerprint.iter().map(|b| format!("{b:02x}")).collect::<Vec<_>>().join("");
    actual == expected
}

pub(super) fn verify(path: &Path, file: &File) -> ResultType<()> {
    let Some(profile) = configured_trust() else {
        return Err(anyhow!("MRDesk production publisher not configured"));
    };
    let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
    let mut fingerprint = [0u8; 32];
    // Windows provider verifies the same held file handle and returns the
    // certificate from the verified primary signer, not from arbitrary metadata.
    let result = unsafe { mrdesk_verify_authenticode(wide.as_ptr(), file.as_raw_handle(),
        fingerprint.as_mut_ptr()) };
    if result != 0 || !matches_publisher(&fingerprint, profile.signer_sha256) {
        return Err(anyhow!("Authenticode trust or approved signer verification failed"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn publisher_pin_matches_only_exact_certificate() {
        let bytes = [0x90,0x37,0xa3,0x42,0xab,0x6a,0x32,0x5b,0x61,0xce,0x69,0x7e,0x25,0x08,0xe2,0xff,
            0x49,0x33,0xf7,0x97,0x4b,0xac,0x87,0x1a,0x1d,0x39,0xe7,0x2a,0x10,0xd6,0x39,0x3c];
        assert!(matches_publisher(&bytes, HOMOLOGATION_SIGNER_SHA256));
        let mut wrong = bytes;
        wrong[31] ^= 1;
        assert!(!matches_publisher(&wrong, HOMOLOGATION_SIGNER_SHA256));
        assert!(!matches_publisher(&bytes, ""));
    }

    #[test]
    fn trust_identities_are_separate_and_stable_profile_is_authorized() {
        let homologation = trust_profile(true);
        let stable = trust_profile(false);
        assert!(homologation.authorized);
        assert!(stable.authorized);
        assert_ne!(homologation.signer_sha256, stable.signer_sha256);
        assert_ne!(homologation.update_public_key, stable.update_public_key);
        let production = [0xbb,0x59,0xfb,0x9e,0x67,0x0d,0xe2,0x27,0x8a,0x78,0xe4,0x8a,0x4c,0x4c,0x3e,0x2c,
            0xcc,0x02,0x9f,0x53,0x82,0x00,0xaa,0xed,0xb8,0x3f,0xcb,0x32,0x74,0xd8,0x7e,0xa4];
        assert!(matches_publisher(&production, stable.signer_sha256));
        assert!(!matches_publisher(&production, homologation.signer_sha256));
    }

    #[test]
    fn only_explicit_authorized_trust_is_configured() {
        assert!(authorized_trust_for(Some("1")).is_some());
        assert!(authorized_trust_for(Some("0")).is_some());
        assert!(authorized_trust_for(None).is_none());
        assert!(authorized_trust_for(Some("unexpected")).is_none());
    }

    #[test]
    fn stable_trust_requires_explicit_technician_session_gate_profile() {
        assert!(configured_trust_for(Some("0"), Some("1"), Some("technician")).is_some());
        assert!(configured_trust_for(Some("0"), Some("0"), Some("technician")).is_none());
        assert!(configured_trust_for(Some("0"), None, Some("technician")).is_none());
        assert!(configured_trust_for(Some("0"), Some("1"), Some("client")).is_none());
        assert!(configured_trust_for(Some("0"), Some("1"), None).is_none());
        assert!(configured_trust_for(None, Some("1"), Some("technician")).is_none());
        assert!(configured_trust_for(Some("unexpected"), Some("1"), Some("technician")).is_none());
        assert!(configured_trust_for(Some("1"), None, None).is_some());
    }

    #[test]
    fn channels_are_separate() {
        if homologation() {
            assert_eq!(channel(), "homologation");
            assert_eq!(release_tag("0.3.1"), "homologacao-v0.3.1");
            assert!(discovery_url().contains("/download/mrdesk-homologacao/"));
            assert_eq!(approved_update_public_key(), Some(HOMOLOGATION_UPDATE_PUBLIC_KEY));
        } else {
            assert_eq!(channel(), "stable");
            assert_eq!(release_tag("0.3.1"), "v0.3.1");
            if option_env!("MRDESK_UPDATE_HOMOLOGATION") == Some("0")
                && option_env!("MRDESK_UPDATE_SESSION_GATE") == Some("1")
                && option_env!("MRDESK_RELEASE_PROFILE") == Some("technician") {
                assert!(publisher_configured());
                let signer = approved_signer().unwrap();
                assert!(matches_publisher(&signer, STABLE_SIGNER_SHA256));
                assert_eq!(approved_update_public_key(), Some(STABLE_UPDATE_PUBLIC_KEY));
            } else {
                assert!(!publisher_configured());
                assert!(approved_signer().is_none());
                assert!(approved_update_public_key().is_none());
            }
        }
    }
}
