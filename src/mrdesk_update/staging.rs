//! Protected elevated staging handoff. Not exposed through UI or IPC.
//! The caller must be the installed technician; this is still homologation
//! only. No installation, cleanup of unknown objects or elevation is performed.
use super::*;
use std::{
    ffi::{c_void, OsString},
    fs::{File, OpenOptions},
    io::{Seek, SeekFrom},
    os::windows::{ffi::OsStringExt, fs::OpenOptionsExt, io::{AsRawHandle, FromRawHandle}},
    path::PathBuf,
};
use winapi::um::{winbase::FILE_FLAG_OPEN_REPARSE_POINT, winnt::FILE_SHARE_READ};

extern "C" {
    fn mrdesk_staging_prepare(source: *mut c_void, size: u64,
        root: *mut *mut c_void, dir: *mut *mut c_void, file: *mut *mut c_void,
        path: *mut u16, capacity: u32) -> i32;
}

// These handles pin the staged file and both ancestors. The exclusive lease
// is dropped last, after the file handles close. Never expose this as an
// installation permit from a diagnostic probe or a caller-supplied filename.
pub(super) struct VerifiedStage {
    file: File,
    _dir: File,
    _root: File,
    path: PathBuf,
    manifest: Manifest,
    _lease: session_lock::ExclusiveLease,
}

impl VerifiedStage {
    fn check_identity(&self) -> ResultType<()> {
        let named = OpenOptions::new().read(true).share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(&self.path)?;
        if download::identity(&named)? != download::identity(&self.file)? {
            return Err(anyhow!("protected staging path identity changed"));
        }
        Ok(())
    }

    pub(super) fn revalidate(&mut self) -> ResultType<()> {
        self.check_identity()?;
        download::verify_bytes(&mut self.file, self.manifest.size, &self.manifest.sha256, || Ok(()))?;
        self.file.seek(SeekFrom::Start(0))?;
        authenticode::verify(&self.path, &self.file)?;
        self.check_identity()?;
        Ok(())
    }
}

// Reverify the original signed metadata independently at the privileged
// boundary. Bytes from the source handle are untrusted until the final
// protected copy is hashed and its publisher verified. No arbitrary paths.
pub(super) fn prepare(source: &mut File, raw: &[u8], signature: &[u8]) -> ResultType<VerifiedStage> {
    if !installed_technician() || !session_lock::enabled() || !authenticode::publisher_configured() {
        return Err(anyhow!("protected staging not enabled"));
    }
    let key = trusted_key()?.ok_or_else(|| anyhow!("missing update key"))?;
    let manifest = verify_manifest(raw, signature, &key)?;
    if parse_version(&manifest.version)? <= parse_version(version())? {
        return Err(anyhow!("staged release is not newer"));
    }
    let lease = session_lock::exclusive_lease()?;
    let mut root = std::ptr::null_mut();
    let mut dir = std::ptr::null_mut();
    let mut file = std::ptr::null_mut();
    let mut path = [0u16; 260];
    let result = unsafe { mrdesk_staging_prepare(source.as_raw_handle(), manifest.size,
        &mut root, &mut dir, &mut file, path.as_mut_ptr(), path.len() as u32) };
    if result != 0 {
        return Err(anyhow!("protected staging preparation rejected ({result}); review existing staging"));
    }
    let (file, dir, root) = unsafe {
        (File::from_raw_handle(file), File::from_raw_handle(dir), File::from_raw_handle(root))
    };
    let end = path.iter().position(|&ch| ch == 0)
        .ok_or_else(|| anyhow!("unterminated staging path"))?;
    if end == 0 { return Err(anyhow!("empty staging path")); }
    let mut stage = VerifiedStage {
        file, _dir: dir, _root: root,
        path: PathBuf::from(OsString::from_wide(&path[..end])),
        manifest, _lease: lease,
    };
    stage.revalidate()?;
    Ok(stage)
}
