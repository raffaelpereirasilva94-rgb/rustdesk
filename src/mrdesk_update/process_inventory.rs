//! Conservative diagnostic inventory, never an installation authorization.
//! Process names identify candidates, not their provenance. A same-path
//! executable may be a previous loaded image. Only the running local code
//! and a current authenticated IPC response are evidence of participation.
use super::*;
use std::{collections::BTreeSet, path::{Path, PathBuf}};
use windows::Win32::{
    Foundation::{CloseHandle, ERROR_NO_MORE_FILES, GetLastError},
    System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Process32FirstW, Process32NextW,
        PROCESSENTRY32W, TH32CS_SNAPPROCESS,
    },
};

#[derive(Debug, PartialEq, Eq)]
enum Kind {
    Local,
    Responded,
    SamePathUnconfirmed,
    OtherPath,
    Unknown,
}

fn candidate(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    name.ends_with(".exe") && (name.starts_with("mrdesk") || name.starts_with("rustdesk"))
}

fn normalized(path: &Path) -> Option<PathBuf> {
    // Same-path is diagnostic only, never evidence of a loaded binary's version.
    std::fs::canonicalize(path).ok()
}

fn classify(pid: u32, self_pid: u32, peer_pid: Option<u32>, same_path: Option<bool>,
    local_enabled: bool) -> Kind {
    match same_path {
        None => Kind::Unknown,
        Some(false) => Kind::OtherPath,
        Some(true) if pid == self_pid && local_enabled => Kind::Local,
        Some(true) if peer_pid == Some(pid) => Kind::Responded,
        Some(true) => Kind::SamePathUnconfirmed,
    }
}

fn process_ids() -> ResultType<BTreeSet<u32>> {
    struct Snapshot(windows::Win32::Foundation::HANDLE);
    impl Drop for Snapshot {
        fn drop(&mut self) { unsafe { let _ = CloseHandle(self.0); } }
    }
    let snapshot = Snapshot(unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)? });
    let mut entry: PROCESSENTRY32W = unsafe { std::mem::zeroed() };
    entry.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;
    // Enumeration failure, including an empty/partial snapshot, is unknown.
    unsafe { Process32FirstW(snapshot.0, &mut entry)?; }
    let mut pids = BTreeSet::new();
    loop {
        let end = entry.szExeFile.iter().position(|&c| c == 0)
            .unwrap_or(entry.szExeFile.len());
        if candidate(&String::from_utf16_lossy(&entry.szExeFile[..end])) {
            pids.insert(entry.th32ProcessID);
        }
        if unsafe { Process32NextW(snapshot.0, &mut entry) }.is_err() {
            if unsafe { GetLastError() } != ERROR_NO_MORE_FILES {
                return Err(anyhow!("incomplete process inventory"));
            }
            break;
        }
    }
    Ok(pids)
}

#[derive(Default)]
pub(super) struct Inventory {
    pub local: usize,
    pub responded: usize,
    pub unconfirmed: usize,
    pub other: usize,
    pub unknown: usize,
}

impl Inventory {
    pub fn status(&self) -> &'static str {
        if self.unknown != 0 || self.local != 1 { "unknown" }
        else if self.other != 0 { "other_instance" }
        else if self.unconfirmed != 0 { "unconfirmed" }
        else { "observed_participants" }
    }

    pub fn report(&self) -> Value {
        json!({"status":self.status(),"local":self.local,"responded":self.responded,
            "unconfirmed":self.unconfirmed,"other":self.other,"unknown":self.unknown})
    }
}

pub(super) fn inspect(peer_pid: Option<u32>) -> Inventory {
    let mut result = Inventory::default();
    let run = || -> ResultType<Inventory> {
        let own_path = normalized(&std::env::current_exe()?)
            .ok_or_else(|| anyhow!("cannot resolve current executable"))?;
        let self_pid = std::process::id();
        let initial = process_ids()?;
        if !initial.contains(&self_pid) {
            return Err(anyhow!("current process missing from inventory"));
        }
        let mut counts = Inventory::default();
        for &pid in &initial {
            let same = crate::platform::windows::get_process_executable_path(pid)
                .ok().and_then(|p| normalized(&p))
                .map(|p| p.as_os_str().to_string_lossy().eq_ignore_ascii_case(
                    &own_path.as_os_str().to_string_lossy()));
            match classify(pid, self_pid, peer_pid, same, super::session_lock::enabled()) {
                Kind::Local => counts.local += 1,
                Kind::Responded => counts.responded += 1,
                Kind::SamePathUnconfirmed => counts.unconfirmed += 1,
                Kind::OtherPath => counts.other += 1,
                Kind::Unknown => counts.unknown += 1,
            }
        }
        // Detect a changing set of known process names. This is still not a
        // continuous admission barrier or proof against renamed processes.
        if process_ids()? != initial {
            return Err(anyhow!("process inventory changed during inspection"));
        }
        Ok(counts)
    };
    match run() {
        Ok(counts) => counts,
        Err(_) => { result.unknown = 1; result }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_legacy_and_portable_names() {
        for name in ["MRDesk.exe", "mrdesk-cliente.exe", "RustDesk.exe", "MRDesk-Tecnico.exe"] {
            assert!(candidate(name));
        }
        assert!(!candidate("notepad.exe"));
    }

    #[test]
    fn same_path_does_not_prove_participation() {
        assert_eq!(classify(2, 1, None, Some(true), true), Kind::SamePathUnconfirmed);
        assert_eq!(classify(2, 1, Some(2), Some(false), true), Kind::OtherPath);
        assert_eq!(classify(2, 1, Some(2), None, true), Kind::Unknown);
        assert_eq!(classify(2, 1, Some(2), Some(true), true), Kind::Responded);
        assert_eq!(classify(1, 1, None, Some(true), false), Kind::SamePathUnconfirmed);
    }

    #[test]
    fn incomplete_inventory_is_never_clear() {
        let mut counts = Inventory { local:1, ..Default::default() };
        assert_eq!(counts.status(), "observed_participants");
        counts.unconfirmed = 1;
        assert_eq!(counts.status(), "unconfirmed");
        counts.other = 1;
        assert_eq!(counts.status(), "other_instance");
        counts.unknown = 1;
        assert_eq!(counts.status(), "unknown");
    }
}
