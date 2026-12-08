//! Experimental machine-wide admission lock; no MSI launch. Activation is
//! restricted to an explicit homologation build. Provisioning and validating
//! the machine-owned directory/ACLs and all participating builds is required
//! before activating it.
use super::*;
use std::{
    ffi::{c_void, OsString},
    fs::{File, OpenOptions},
    os::windows::{ffi::OsStringExt, fs::{MetadataExt, OpenOptionsExt}, io::AsRawHandle},
    path::{Path, PathBuf},
};

extern "C" {
    fn mrdesk_gate_common_appdata(buffer: *mut u16) -> i32;
    fn mrdesk_gate_try_lock(file: *mut c_void, exclusive: i32) -> i32;
    fn mrdesk_gate_unlock(file: *mut c_void);
}

pub(crate) struct Lease(File);
impl Drop for Lease {
    fn drop(&mut self) {
        unsafe { mrdesk_gate_unlock(self.0.as_raw_handle()) };
    }
}

pub(super) fn enabled() -> bool {
    authenticode::homologation()
        && option_env!("MRDESK_UPDATE_SESSION_GATE") == Some("1")
        && crate::common::mrdesk_release_profile() == Some("technician")
}

fn gate_path() -> ResultType<PathBuf> {
    // SHGetFolderPathW uses the machine common-appdata location, not an
    // environment variable supplied by the calling user.
    let mut buffer = [0u16; 260];
    if unsafe { mrdesk_gate_common_appdata(buffer.as_mut_ptr()) } != 0 {
        return Err(anyhow!("common appdata unavailable"));
    }
    let end = buffer.iter().position(|&c| c == 0).ok_or_else(|| anyhow!("invalid appdata"))?;
    if end == 0 { return Err(anyhow!("empty appdata")); }
    let root = PathBuf::from(OsString::from_wide(&buffer[..end]));
    let dir = root.join("MRDesk-UpdateGate");
    // Reject redirected gate directory and root. ACL ownership/permissions
    // must additionally be validated by the future elevated provisioner.
    for path in [&root, &dir] {
        let metadata = std::fs::symlink_metadata(path)?;
        if !metadata.is_dir() || metadata.file_attributes() & 0x400 != 0 {
            return Err(anyhow!("invalid gate directory"));
        }
    }
    Ok(dir.join("admission.lock"))
}

enum Attempt {
    Acquired(Lease),
    Busy,
}

fn try_at(path: &Path, exclusive: bool) -> ResultType<Attempt> {
    // OPEN_EXISTING only; never create/replace/truncate the gate. Deny delete
    // sharing while any lease is held. Open the file itself, not a reparse target.
    let file = OpenOptions::new().read(true)
        .share_mode(0x1 | 0x2).custom_flags(0x00200000).open(path)?;
    let info = file.metadata()?;
    if !info.is_file() || info.file_attributes() & 0x400 != 0 {
        return Err(anyhow!("invalid gate file"));
    }
    match unsafe { mrdesk_gate_try_lock(file.as_raw_handle(), if exclusive {1} else {0}) } {
        0 => Ok(Attempt::Acquired(Lease(file))),
        1 => Ok(Attempt::Busy),
        _ => Err(anyhow!("cannot acquire gate")),
    }
}

// Each admitted incoming/outgoing loop owns a shared lease for its full lifetime.
// If the test gate is enabled, missing lock or access failure denies admission.
pub(crate) fn session_lease() -> ResultType<Option<Lease>> {
    if !enabled() { return Ok(None); }
    match try_at(&gate_path()?, false)? {
        Attempt::Acquired(lease) => Ok(Some(lease)),
        Attempt::Busy => Err(anyhow!("update reservation in progress")),
    }
}

// Diagnostic probe only, deliberately releases immediately. Never authorize
// installation from the result. A future elevated handoff must retain its
// own exclusive lease across the entire installation and recovery.
pub(super) fn probe() -> &'static str {
    if !enabled() { return "not_enabled"; }
    match gate_path().and_then(|path| try_at(&path, true)) {
        Ok(Attempt::Acquired(_lease)) => "exclusive_probe_ok",
        Ok(Attempt::Busy) => "busy",
        Err(_) => "unknown",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_leases_exclude_update_and_exclusive_excludes_sessions() {
        let path = std::env::temp_dir().join(format!("mrdesk-gate-{}.lock", uuid::Uuid::new_v4()));
        drop(OpenOptions::new().write(true).create_new(true).open(&path).unwrap());
        let Attempt::Acquired(first) = try_at(&path, false).unwrap() else { panic!("first shared"); };
        let Attempt::Acquired(second) = try_at(&path, false).unwrap() else { panic!("second shared"); };
        assert!(matches!(try_at(&path, true).unwrap(), Attempt::Busy));
        drop(first);
        assert!(matches!(try_at(&path, true).unwrap(), Attempt::Busy));
        drop(second);
        let Attempt::Acquired(exclusive) = try_at(&path, true).unwrap() else { panic!("exclusive"); };
        assert!(matches!(try_at(&path, false).unwrap(), Attempt::Busy));
        assert!(matches!(try_at(&path, true).unwrap(), Attempt::Busy));
        drop(exclusive);
        assert!(matches!(try_at(&path, false).unwrap(), Attempt::Acquired(_)));
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn missing_gate_is_not_created() {
        let path = std::env::temp_dir().join(format!("mrdesk-gate-missing-{}.lock", uuid::Uuid::new_v4()));
        assert!(try_at(&path, true).is_err());
        assert!(!path.exists());
    }
}
