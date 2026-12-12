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
    // Availability of an interactive handoff is NOT permission to install.
    json!({"worker": state, "install_allowed": false,
        "handoff": if state == "worker_verified" { "available" } else { "not_enabled" }})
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
    hbb_common::log::warn!("MRDesk handoff: entering native launcher");
    let result = unsafe { mrdesk_elevate_worker(wide.as_ptr(), signer.as_ptr(), &mut process) };
    hbb_common::log::warn!("MRDesk handoff: native_result={} process_handle_present={}", result, !process.is_null() && process as isize != -1);
    match result {
        0 if !process.is_null() && process as isize != -1 =>
            Ok(Launch::Started(unsafe { OwnedHandle::from_raw_handle(process) })),
        2 => Ok(Launch::Cancelled),
        _ => Err(anyhow!("protected update worker unavailable or elevation rejected")),
    }
}

// Local Flutter request only. Serialize UAC prompts in this process; the
// Worker independently enforces the cross-process Gate and VM restriction.
static UI_LAUNCH: Mutex<()> = Mutex::new(());

pub(super) fn request_from_ui(requested: &str) -> Value {
    hbb_common::log::warn!("MRDesk handoff: UI request entered");
    let Ok(_launch) = UI_LAUNCH.try_lock() else {
        hbb_common::log::warn!("MRDesk handoff: UI request busy");
        return json!({"status":"busy"});
    };
    if super::download::running() {
        return json!({"status":"download_pending"});
    }
    if ui_readiness()["handoff"].as_str() != Some("available") ||
        requested_version(requested, version()).is_err() {
        hbb_common::log::warn!("MRDesk handoff: readiness or version rejected");
        return json!({"status":"unavailable"});
    }
    let snapshot: Value = match serde_json::from_str(&session_gate::snapshot()) {
        Ok(value) => value,
        Err(_) => {
            hbb_common::log::warn!("MRDesk handoff: snapshot parse failed");
            return json!({"status":"blocked"});
        }
    };
    hbb_common::log::warn!("MRDesk handoff: snapshot_status={:?} gate={:?}", snapshot["status"].as_str(), snapshot["gate"].as_str());
    if snapshot["status"].as_str() != Some("idle_observed") ||
        snapshot["gate"].as_str() != Some("exclusive_probe_ok") ||
        session_gate::local_busy() {
        hbb_common::log::warn!("MRDesk handoff: session or gate blocked");
        return json!({"status":"blocked"});
    }
    if super::download::running() {
        return json!({"status":"download_pending"});
    }
    hbb_common::log::warn!("MRDesk handoff: invoking administrative request");
    match request(requested) {
        Ok(Launch::Started(process)) => {
            // This handle identifies only the elevated bootstrap. Its
            // exit is not the runtime's installation result. The detached
            // authenticated runtime owns its final feedback.
            drop(process);
            json!({"status":"handoff_started"})
        }
        Ok(Launch::Cancelled) => json!({"status":"cancelled"}),
        Err(err) => {
            hbb_common::log::warn!("MRDesk handoff: request failed: {}", err);
            json!({"status":"error"})
        },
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
