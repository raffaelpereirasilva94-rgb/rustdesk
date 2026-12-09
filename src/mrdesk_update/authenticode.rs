//! Explicitly isolated homologation trust. No production signer is configured.
use super::*;
use std::{ffi::c_void, fs::File, os::windows::{ffi::OsStrExt, io::AsRawHandle}, path::Path};

const HOMOLOGATION_SIGNER_SHA256: &str =
    "9037a342ab6a325b61ce697e2508e2ff4933f7974bac871a1d39e72a10d6393c";

pub(super) fn homologation() -> bool {
    option_env!("MRDESK_UPDATE_HOMOLOGATION") == Some("1")
}

pub(super) fn publisher_configured() -> bool {
    homologation()
}

// Reuse the exact same publisher pin for the dedicated worker. No
// alternate signer or runtime-configurable trust source.
pub(super) fn approved_signer() -> Option<[u8; 32]> {
    if !publisher_configured() { return None; }
    let mut bytes = [0u8; 32];
    for (i, byte) in bytes.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&HOMOLOGATION_SIGNER_SHA256[i * 2..i * 2 + 2], 16).ok()?;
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
    if !publisher_configured() {
        return Err(anyhow!("MRDesk production publisher not configured"));
    }
    let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
    let mut fingerprint = [0u8; 32];
    // Windows provider verifies the same held file handle and returns the
    // certificate from the verified primary signer, not from arbitrary metadata.
    let result = unsafe { mrdesk_verify_authenticode(wide.as_ptr(), file.as_raw_handle(),
        fingerprint.as_mut_ptr()) };
    if result != 0 || !matches_publisher(&fingerprint, HOMOLOGATION_SIGNER_SHA256) {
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
    fn channels_are_separate() {
        if homologation() {
            assert_eq!(channel(), "homologation");
            assert_eq!(release_tag("0.3.1"), "homologacao-v0.3.1");
            assert!(discovery_url().contains("/download/mrdesk-homologacao/"));
        } else {
            assert_eq!(channel(), "stable");
            assert_eq!(release_tag("0.3.1"), "v0.3.1");
            assert!(!publisher_configured());
        }
    }
}
