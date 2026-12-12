//! Experimental machine-wide admission lock; no MSI launch. Activation is
//! restricted to an explicit homologation build. Provisioning and validating
//! the machine-owned directory/ACLs and all participating builds is required
//! before activating it.
use super::*;
use std::{
    ffi::c_void,
    fs::File,
    os::windows::io::{AsRawHandle, FromRawHandle},
};

extern "C" {
    fn mrdesk_gate_open(root: *mut *mut c_void, dir: *mut *mut c_void,
        file: *mut *mut c_void) -> i32;
    #[cfg(test)]
    fn mrdesk_gate_try_lock(file: *mut c_void, exclusive: i32) -> i32;
    fn mrdesk_gate_try_admission(file: *mut c_void, exclusive: i32) -> i32;
    fn mrdesk_gate_unlock(file: *mut c_void);
    fn mrdesk_gate_serve_participant() -> i32;
    fn mrdesk_gate_query_participant(pid: u32) -> i32;
    fn mrdesk_gate_activity_enter();
    fn mrdesk_gate_activity_leave();
    fn mrdesk_gate_serve_activity() -> i32;
    fn mrdesk_gate_query_activity(pid: u32) -> i32;
    fn mrdesk_gate_close_requested() -> i32;
    fn mrdesk_gate_mark_ui_ready();
}

// Observe admission attempts as well as successful sessions. The guard
// is independent of the lock and cannot grant or deny an admission.
struct SessionActivity;
impl SessionActivity {
    fn enter() -> Self {
        unsafe { mrdesk_gate_activity_enter() };
        Self
    }
}
impl Drop for SessionActivity {
    fn drop(&mut self) { unsafe { mrdesk_gate_activity_leave() }; }
}

pub(crate) struct Lease {
    file: File,
    // Keep the ancestors pinned without delete sharing until the file closes.
    _parents: Option<(File, File)>,
    _activity: Option<SessionActivity>,
}
impl Drop for Lease {
    fn drop(&mut self) {
        unsafe { mrdesk_gate_unlock(self.file.as_raw_handle()) };
    }
}

pub(super) fn enabled() -> bool {
    authenticode::homologation()
        && option_env!("MRDESK_UPDATE_SESSION_GATE") == Some("1")
        && crate::common::mrdesk_release_profile() == Some("technician")
}

// Startup hook only for an explicitly enabled, installed technician. The
// listener is read-only, process-bound and independent of session handling.
pub(crate) fn start_participant() {
    if !enabled() || !super::installed_technician() { return; }
    static START: std::sync::Once = std::sync::Once::new();
    START.call_once(|| {
        if let Err(err) = std::thread::Builder::new()
            .name("mrdesk-gate-participant".into())
            .spawn(|| {
                let result = unsafe { mrdesk_gate_serve_participant() };
                hbb_common::log::warn!("MRDesk participant listener exited: {result}");
            }) {
            hbb_common::log::warn!("MRDesk participant listener unavailable: {err}");
        }
        if let Err(err) = std::thread::Builder::new()
            .name("mrdesk-gate-activity".into())
            .spawn(|| {
                let result = unsafe { mrdesk_gate_serve_activity() };
                hbb_common::log::warn!("MRDesk activity listener exited: {result}");
            }) {
            hbb_common::log::warn!("MRDesk activity listener unavailable: {err}");
        }
    });
}

pub(crate) fn mark_ui_ready() {
    if enabled() && super::installed_technician() {
        unsafe { mrdesk_gate_mark_ui_ready() };
    }
}

pub(crate) fn close_requested() -> bool {
    enabled() && super::installed_technician()
        && !super::session_gate::local_busy()
        && unsafe { mrdesk_gate_close_requested() == 1 }
}

pub(super) fn observes_idle(pid: u32) -> bool {
    enabled() && unsafe { mrdesk_gate_query_activity(pid) == 0 }
}

pub(super) fn confirms_participation(pid: u32) -> bool {
    enabled() && unsafe { mrdesk_gate_query_participant(pid) == 0 }
}

enum Attempt {
    Acquired(Lease),
    Busy,
    Pending,
}

#[cfg(test)]
fn try_file(file: File, parents: Option<(File, File)>, exclusive: bool) -> ResultType<Attempt> {
    match unsafe { mrdesk_gate_try_lock(file.as_raw_handle(), if exclusive {1} else {0}) } {
        0 => Ok(Attempt::Acquired(Lease { file, _parents: parents, _activity: None })),
        1 => Ok(Attempt::Busy),
        _ => Err(anyhow!("cannot acquire gate")),
    }
}

fn try_gate(exclusive: bool) -> ResultType<Attempt> {
    let mut root = std::ptr::null_mut();
    let mut dir = std::ptr::null_mut();
    let mut file = std::ptr::null_mut();
    // Native routine validates exact protected ACLs, trusted owner, volume,
    // file type, link count and no reparse points on the held handles.
    if unsafe { mrdesk_gate_open(&mut root, &mut dir, &mut file) } != 0 {
        return Err(anyhow!("missing or invalid protected update gate"));
    }
    let (file, dir, root) = unsafe {
        (File::from_raw_handle(file), File::from_raw_handle(dir), File::from_raw_handle(root))
    };
    // Native admission checks the persistent marker AFTER acquiring the
    // range lock, so a session cannot race an installation marker creation.
    // The native function releases the lock on any denied/unknown result.
    match unsafe { mrdesk_gate_try_admission(file.as_raw_handle(), if exclusive {1} else {0}) } {
        0 => Ok(Attempt::Acquired(Lease { file, _parents: Some((dir, root)), _activity: None })),
        1 => Ok(Attempt::Busy),
        3 => Ok(Attempt::Pending),
        _ => Err(anyhow!("cannot acquire gate")),
    }
}

// Fixture-only path helper; production never accepts a caller-selected path.
#[cfg(test)]
fn try_at(path: &std::path::Path, exclusive: bool) -> ResultType<Attempt> {
    use std::{fs::OpenOptions, os::windows::fs::OpenOptionsExt};
    let file = OpenOptions::new().read(true)
        .share_mode(0x1 | 0x2).custom_flags(0x00200000).open(path)?;
    try_file(file, None, exclusive)
}

// Each admitted incoming/outgoing loop owns a shared lease for its full lifetime.
// If the test gate is enabled, missing lock or access failure denies admission.
pub(crate) fn session_lease() -> ResultType<Option<Lease>> {
    if !enabled() { return Ok(None); }
    let activity = SessionActivity::enter();
    match try_gate(false)? {
        Attempt::Acquired(mut lease) => {
            lease._activity = Some(activity);
            Ok(Some(lease))
        },
        Attempt::Busy => Err(anyhow!("update reservation in progress")),
        Attempt::Pending => Err(anyhow!("update recovery pending")),
    }
}

// Internal exclusive lease for privileged staging/installation work.
// A diagnostic probe never substitutes for this held reservation.
pub(super) struct ExclusiveLease { _lease: Lease }

pub(super) fn exclusive_lease() -> ResultType<ExclusiveLease> {
    if !enabled() || !super::installed_technician() {
        return Err(anyhow!("exclusive update gate not enabled"));
    }
    match try_gate(true)? {
        Attempt::Acquired(lease) => Ok(ExclusiveLease { _lease: lease }),
        Attempt::Busy => Err(anyhow!("active session or update reservation")),
        Attempt::Pending => Err(anyhow!("update recovery pending")),
    }
}

// Diagnostic probe only, deliberately releases immediately. Never authorize
// installation from the result. A future elevated handoff must retain its
// own exclusive lease across the entire installation and recovery.
pub(super) fn probe() -> &'static str {
    if !enabled() { return "not_enabled"; }
    match try_gate(true) {
        Ok(Attempt::Acquired(_lease)) => "exclusive_probe_ok",
        Ok(Attempt::Busy) => "busy",
        Ok(Attempt::Pending) => "recovery_pending",
        Err(_) => "unknown",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::OpenOptions;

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
