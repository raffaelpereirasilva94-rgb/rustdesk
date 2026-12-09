//! Internal administrative handoff. Homologation only; the signed worker is
//! not packaged yet. UAC approval does not authorize MSI execution.
use super::*;
use std::{ffi::c_void, os::windows::io::{FromRawHandle, OwnedHandle}};

extern "C" {
    fn mrdesk_worker_ui_probe(signer: *const u8) -> i32;
    fn mrdesk_elevate_worker(version: *const u16, signer: *const u8,
        process: *mut *mut c_void) -> i32;
}

// This is deliberately independent of the transient session snapshot.
// A signed Worker is not proof that the full installation can be launched.
pub(super) fn ui_readiness() -> Value {
    let state = if !installed_technician() {
        "unsupported"
    } else if !session_lock::enabled() || !matches!(trusted_key(), Ok(Some(_))) {
        "unconfigured"
    } else if let Some(signer) = authenticode::approved_signer() {
        match unsafe { mrdesk_worker_ui_probe(signer.as_ptr()) } {
            0 => "worker_verified",
            2 => "outside_lab",
            _ => "worker_unavailable",
        }
    } else {
        "unconfigured"
    };
    // Do not activate request() until cooperative desktop shutdown and
    // authenticated final result reporting have been integrated.
    json!({"worker": state, "install_allowed": false,
        "handoff": "not_enabled"})
}

pub(super) enum Launch {
    Started(OwnedHandle),
    Cancelled,
}

fn requested_version(requested: &str, current: &str) -> ResultType<()> {
    if parse_version(requested)? <= parse_version(current)? {
        return Err(anyhow!("update release is not newer"));
    }
    Ok(())
}

// Invoke only on explicit local update confirmation, off the UI thread.
// Never call from arbitrary remote IPC. The worker must independently check
// the manifest, publisher, installed profile, exclusive gate and recovery.
pub(super) fn request(requested: &str) -> ResultType<Launch> {
    if !installed_technician() || !session_lock::enabled() ||
        !matches!(trusted_key(), Ok(Some(_))) {
        return Err(anyhow!("administrative update handoff not enabled"));
    }
    requested_version(requested, version())?;
    let signer = authenticode::approved_signer()
        .ok_or_else(|| anyhow!("update publisher not configured"))?;
    let wide: Vec<u16> = requested.encode_utf16().chain(Some(0)).collect();
    let mut process = std::ptr::null_mut();
    let result = unsafe { mrdesk_elevate_worker(wide.as_ptr(), signer.as_ptr(), &mut process) };
    match result {
        0 if !process.is_null() && process as isize != -1 =>
            Ok(Launch::Started(unsafe { OwnedHandle::from_raw_handle(process) })),
        2 => Ok(Launch::Cancelled),
        _ => Err(anyhow!("protected update worker unavailable or elevation rejected")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_canonical_newer_version_crosses_boundary() {
        assert!(requested_version("0.3.1", "0.3.0").is_ok());
        for denied in ["0.3.0", "0.2.9", "0.3.1 --install", "0.3.1\0",
            "0.03.1", "https://example.com", "0.3.1.0", "0.3.65536"] {
            assert!(requested_version(denied, "0.3.0").is_err(), "{denied}");
        }
    }
}
