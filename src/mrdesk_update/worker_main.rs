//! Independent Windows worker. Not wired to UI or package distribution.
//! Privileged retrieval may read only the fixed untrusted per-user cache;
//! all bytes are independently authenticated in protected staging.
//! Transaction mutation is restricted to the existing homologation VM.
#![cfg_attr(not(all(windows, target_arch = "x86_64")), allow(dead_code))]
#[cfg(not(all(windows, target_arch = "x86_64")))]
compile_error!("MRDesk update worker requires Windows x64");

use hbb_common::{
    anyhow::{anyhow, Context},
    base64::{engine::general_purpose::STANDARD, Engine as _},
    sodiumoxide::{self, crypto::sign::{verify_detached, PublicKey, Signature}},
    ResultType,
};
use serde_derive::Deserialize;
use std::{
    ffi::{c_void, OsString},
    fs::File,
    io::{Read, Seek, SeekFrom},
    os::windows::{ffi::{OsStringExt, OsStrExt}, io::{AsRawHandle, FromRawHandle, IntoRawHandle, OwnedHandle}},
    path::PathBuf,
    time::Duration,
};
mod release_contract;
use release_contract::*;
mod authenticode;
mod file_verify;
mod cache;
mod payload_catalog;
mod recovery_record;

#[link(name = "mrdesk_worker_native", kind = "static")]
extern "C" {
    fn mrdesk_worker_preflight(requested: *const u16, compiled: *const u16, runtime: i32,
        root: *mut *mut c_void, dir: *mut *mut c_void, file: *mut *mut c_void) -> i32;
    fn mrdesk_gate_unlock(file: *mut c_void);
    fn mrdesk_recovery_stage_open(root: *mut Raw, dir: *mut Raw,
        file: *mut Raw, path: *mut u16, capacity: u32) -> i32;
    fn mrdesk_worker_recovery_identity(held: Raw, old_code: *const u16,
        new_code: *const u16, old_version: *const u16,
        new_version: *const u16, state: *mut u32) -> i32;
    fn mrdesk_cleanup_verified_stage(gate_root: Raw, gate_dir: Raw,
        root: Raw, dir: Raw, file: Raw) -> i32;
    fn mrdesk_worker_cleanup_runtime(gate_root: Raw, gate_dir: Raw) -> i32;
    fn mrdesk_worker_transaction_lab() -> i32;
    fn mrdesk_worker_execute_transaction(gate_root: Raw, gate_dir: Raw,
        held_stage: Raw, old_product: *const u16, new_product: *const u16,
        old_version: *const u16, new_version: *const u16, size: u64,
        hash: *const u8, verify: extern "C" fn(Raw) -> i32,
        context: Raw, installer_result: *mut u32) -> i32;
    fn mrdesk_worker_finish_recovery(gate_root: Raw, gate_dir: Raw,
        observed: Raw, held_stage: Raw, old_product: *const u16,
        new_product: *const u16, old_version: *const u16, new_version: *const u16,
        size: u64, hash: *const u8) -> i32;
    fn mrdesk_worker_observe_pending(root: *mut Raw, dir: *mut Raw,
        file: *mut Raw, marker: *mut Raw, output: *mut u8,
        capacity: u32, written: *mut u32) -> i32;
    fn mrdesk_worker_handoff(requested: *const u16, interactive: i32) -> i32;
    fn mrdesk_worker_request_desktop_close() -> i32;
    fn mrdesk_worker_desktop_closed() -> i32;
    fn mrdesk_worker_show_ui_result(status: i32);
    fn mrdesk_worker_ui_start() -> i32;
    fn mrdesk_worker_ui_phase(phase: i32);
    fn mrdesk_worker_ui_finish(status: i32) -> i32;
    fn mrdesk_worker_ui_metric(metric: i32, value: u64);
    fn mrdesk_worker_capture_reopen_token(output: *mut Raw) -> i32;
    fn mrdesk_worker_reopen(token: Raw) -> i32;
    fn mrdesk_worker_wait_origin(parent: usize) -> i32;
    fn mrdesk_worker_inspect_msi(held: *mut c_void, requested: *const u16,
        compiled: *const u16, old_code: *mut u16, new_code: *mut u16) -> i32;
    fn mrdesk_worker_processes(count: *mut u32) -> i32;
    fn mrdesk_worker_legacy_actions(held: *mut c_void, flags: *mut u32) -> i32;
    fn mrdesk_worker_payload_catalog(held: *mut c_void, output: *mut u8,
        capacity: u32, written: *mut u32) -> i32;
    fn mrdesk_worker_cached_actions(compiled: *const u16, flags: *mut u32) -> i32;
    fn mrdesk_open_installed_payload(relative: *const u16, file: *mut Raw,
        guard: *mut Raw) -> i32;
    fn mrdesk_close_installed_payload(guard: Raw);
    fn mrdesk_scan_installed_payload(output: *mut u16, capacity: u32,
        written: *mut u32, guard: *mut Raw) -> i32;
    fn mrdesk_close_payload_tree(guard: Raw);
    fn mrdesk_worker_service_ready() -> i32;
    fn mrdesk_worker_installer_idle() -> i32;
    fn mrdesk_staging_begin(root: *mut *mut c_void, dir: *mut *mut c_void,
        file: *mut *mut c_void, path: *mut u16, capacity: u32) -> i32;
    fn mrdesk_staging_open(root: *mut *mut c_void, dir: *mut *mut c_void,
        file: *mut *mut c_void) -> i32;
}
#[link(name = "shell32")]
#[link(name = "advapi32")]
#[link(name = "wintrust")]
#[link(name = "crypt32")]
#[link(name = "msi")]
extern "system" {}
#[link(name = "kernel32")]
extern "system" {
    fn SetDefaultDllDirectories(flags: u32) -> i32;
}

type Raw = *mut c_void;
fn wide(s: &str) -> Vec<u16> { s.encode_utf16().chain(Some(0)).collect() }
fn valid_handle(h: Raw) -> bool { !h.is_null() && h as isize != -1 }

// Native routines promise three distinct valid owned handles on success.
fn handles(root: Raw, dir: Raw, file: Raw) -> ResultType<(File, File, File)> {
    if !valid_handle(root) || !valid_handle(dir) || !valid_handle(file)
        || root == dir || root == file || dir == file {
        return Err(anyhow!("invalid native handle contract"));
    }
    Ok(unsafe { (File::from_raw_handle(file), File::from_raw_handle(dir),
        File::from_raw_handle(root)) })
}

struct Gate { file: File, _dir: File, _root: File }
impl Drop for Gate {
    fn drop(&mut self) { unsafe { mrdesk_gate_unlock(self.file.as_raw_handle()) } }
}
fn gate(requested: &str, runtime: bool) -> ResultType<Gate> {
    let (mut root, mut dir, mut file) = (std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut());
    let code = unsafe { mrdesk_worker_preflight(wide(requested).as_ptr(),
        wide(version()).as_ptr(), i32::from(runtime), &mut root, &mut dir, &mut file) };
    if code != 0 { return Err(anyhow!("worker preflight rejected ({code})")); }
    let (file, _dir, _root) = handles(root, dir, file)?;
    Ok(Gate { file, _dir, _root })
}

// The marker and gate stay live throughout recovery observation, and are
// closed in that order. No permission to clear or modify the marker.
struct RecoveryObservation {
    record: recovery_record::RecoveryRecord,
    _marker: File,
    _gate: Gate,
}

fn observe_pending() -> ResultType<RecoveryObservation> {
    let (mut root, mut dir, mut file, mut marker) =
        (std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut());
    let mut bytes = [0u8; 1024];
    let mut written = 0;
    let result = unsafe { mrdesk_worker_observe_pending(&mut root, &mut dir,
        &mut file, &mut marker, bytes.as_mut_ptr(), bytes.len() as u32, &mut written) };
    if result != 0 {
        return Err(anyhow!("pending transaction observation rejected ({result})"));
    }
    let (file, _dir, _root) = handles(root, dir, file)?;
    let gate = Gate { file, _dir, _root };
    if !valid_handle(marker) {
        return Err(anyhow!("invalid recovery marker handle"));
    }
    let marker = unsafe { File::from_raw_handle(marker) };
    if written == 0 || written as usize > bytes.len() {
        return Err(anyhow!("invalid recovery marker length"));
    }
    let record = recovery_record::parse(&bytes[..written as usize])?;
    Ok(RecoveryObservation { record, _marker: marker, _gate: gate })
}

// Never create or overwrite staging during recovery. Authenticate the
// existing file against the signed manifest before interpreting its contents.
fn recovery_stage(manifest: &Manifest) -> ResultType<Stage> {
    let (mut root, mut dir, mut raw) =
        (std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut());
    let mut path = [0u16; 260];
    let status = unsafe { mrdesk_recovery_stage_open(&mut root, &mut dir,
        &mut raw, path.as_mut_ptr(), path.len() as u32) };
    if status != 0 { return Err(anyhow!("recovery MSI unavailable ({status})")); }
    let (mut file, _dir, _root) = handles(root, dir, raw)?;
    let end = path.iter().position(|&c| c == 0).filter(|&n| n > 0)
        .ok_or_else(|| anyhow!("invalid recovery staging path"))?;
    let path = PathBuf::from(OsString::from_wide(&path[..end]));
    file_verify::verify_bytes(&mut file, manifest.size, &manifest.sha256, || Ok(()))?;
    file.seek(SeekFrom::Start(0))?;
    authenticode::verify(&path, &file)?;
    Ok(Stage { file, _dir, _root, path })
}

fn recovery_identity(stage: &Stage, record: &recovery_record::RecoveryRecord) -> ResultType<u32> {
    let mut state = 0u32;
    let status = unsafe { mrdesk_worker_recovery_identity(stage.file.as_raw_handle(),
        wide(&record.old_product).as_ptr(), wide(&record.new_product).as_ptr(),
        wide(&record.old_version).as_ptr(), wide(&record.new_version).as_ptr(), &mut state) };
    if status != 0 { return Err(anyhow!("recovery MSI identity rejected ({status})")); }
    Ok(state)
}

// Evidence must remain owned by a single transaction: the protected
// installed tree and authenticated stage are dropped before the Gate.
struct VerifiedRecovery {
    _payload: VerifiedPayload,
    stage: Stage,
    manifest: Manifest,
    observation: RecoveryObservation,
}

impl VerifiedRecovery {
    // Not invoked by the diagnostic entry point. Before activation this
    // boundary requires consolidated build and recovery homologation.
    #[allow(dead_code)]
    fn finish(self) -> ResultType<()> {
        let Self { _payload, mut stage, manifest, observation } = self;
        let RecoveryObservation { record, _marker, _gate } = observation;
        record.match_manifest(&manifest)?;
        let hash = digest_bytes(&manifest.sha256)?;
        // Revalidate the held stage immediately before finalization.
        file_verify::verify_bytes(&mut stage.file, manifest.size, &manifest.sha256, || Ok(()))?;
        stage.file.seek(SeekFrom::Start(0))?;
        authenticode::verify(&stage.path, &stage.file)?;
        if recovery_identity(&stage, &record)? != 2 {
            return Err(anyhow!("recovery target identity no longer matches"));
        }
        let (old, new, before, after) = (wide(&record.old_product), wide(&record.new_product),
            wide(&record.old_version), wide(&record.new_version));
        // Native code consumes this exact marker on every return. No
        // raw path crosses the interface. Do not close it twice in Rust.
        let status = unsafe { mrdesk_worker_finish_recovery(_gate._root.as_raw_handle(),
            _gate._dir.as_raw_handle(), _marker.into_raw_handle(), stage.file.as_raw_handle(),
            old.as_ptr(), new.as_ptr(), before.as_ptr(), after.as_ptr(),
            manifest.size, hash.as_ptr()) };
        if status != 0 {
            return Err(anyhow!("recovery finalization rejected or unconfirmed ({status})"));
        }
        // The marker is confirmed absent. Housekeeping is not part of
        // the installation success decision. Never recreate a cleared
        // marker or retry the MSI because housekeeping fails.
        let Stage { file, _dir, _root, path: _ } = stage;
        let stage_cleanup = unsafe { mrdesk_cleanup_verified_stage(
            _gate._root.as_raw_handle(), _gate._dir.as_raw_handle(),
            _root.as_raw_handle(), _dir.into_raw_handle(), file.into_raw_handle()) };
        let runtime_cleanup = unsafe { mrdesk_worker_cleanup_runtime(
            _gate._root.as_raw_handle(), _gate._dir.as_raw_handle()) };
        println!("MRDESK_WORKER_STAGE_CLEANUP_STATUS={stage_cleanup}");
        println!("MRDESK_WORKER_RUNTIME_CLEANUP_STATUS={runtime_cleanup}");
        // The gate stays exclusive through housekeeping. A partial removal
        // or busy runtime is reported separately and requires later review.
        drop(_root);
        drop(_payload);
        drop(_gate);
        if stage_cleanup != 0 || runtime_cleanup != 0 {
            println!("MRDESK_WORKER_HOUSEKEEPING_REVIEW_REQUIRED");
        }
        Ok(())
    }
}

// An ordinary blocked update may diagnose its pending predecessor but must
// never silently continue to installation or clear a pending marker.
fn inspect_pending(key: &PublicKey) -> ResultType<Option<VerifiedRecovery>> {
    let observation = observe_pending()?;
    let record = &observation.record;
    let url = format!("{RELEASE_BASE}download/{}/{MANIFEST}",
        authenticode::release_tag(&record.new_version));
    let client = privileged_http_client(Duration::from_secs(30))?;
    let raw = fetch(&client, &url, MAX_METADATA)?
        .ok_or_else(|| anyhow!("recovery release metadata unavailable"))?;
    let sig = fetch(&client, &format!("{url}.sig"), 256)?
        .ok_or_else(|| anyhow!("recovery release signature unavailable"))?;
    let manifest = verify_manifest(&raw, &sig, key)?;
    record.match_manifest(&manifest)?;
    println!("MRDESK_WORKER_RECOVERY_MANIFEST_MATCH");
    println!("MRDESK_WORKER_RECOVERY_TARGET={}", record.new_version);
    if unsafe { mrdesk_worker_installer_idle() } != 0 {
        return Err(anyhow!("recovery deferred: Windows Installer busy or unknown"));
    }
    let stage = recovery_stage(&manifest)?;
    println!("MRDESK_WORKER_RECOVERY_MSI_AUTHENTICATED");
    match recovery_identity(&stage, record)? {
        1 => println!("MRDESK_WORKER_RECOVERY_PREVIOUS_PRODUCT_PRESENT"),
        2 => {
            println!("MRDESK_WORKER_RECOVERY_TARGET_REGISTERED");
            let entries = read_payload_catalog(&stage)?;
            let payload = verify_installed_payload(&entries)?;
            service_preflight()?;
            process_candidates()?;
            let mut flags = 0u32;
            let status = unsafe { mrdesk_worker_cached_actions(
                wide(&record.new_version).as_ptr(), &mut flags) };
            if status != 0 || flags != 0 ||
                recovery_identity(&stage, record)? != 2 ||
                unsafe { mrdesk_worker_installer_idle() } != 0 {
                return Err(anyhow!("recovery final observations inconclusive"));
            }
            println!("MRDESK_WORKER_RECOVERY_PAYLOAD_MATCH_COUNT={}", payload.count);
            println!("MRDESK_WORKER_RECOVERY_TARGET_OBSERVED");
            return Ok(Some(VerifiedRecovery { _payload: payload,
                stage, manifest, observation }));
        }
        _ => println!("MRDESK_WORKER_RECOVERY_PRODUCT_STATE_UNKNOWN"),
    }
    Ok(None)
}

fn diagnose_pending(key: &PublicKey) -> ResultType<()> {
    // Diagnostic only: discard the evidence without calling finish.
    let evidence = inspect_pending(key)?;
    if evidence.is_some() {
        println!("MRDESK_WORKER_RECOVERY_EVIDENCE_OBSERVED");
    }
    drop(evidence);
    println!("MRDESK_WORKER_RECOVERY_REQUIRED");
    Ok(())
}

fn identity(file: &File, directory: bool) -> ResultType<(u32, u32, u32)> {
    use winapi::um::{fileapi::{GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION},
        winnt::{FILE_ATTRIBUTE_REPARSE_POINT, FILE_ATTRIBUTE_DIRECTORY}};
    let mut i: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    if unsafe { GetFileInformationByHandle(file.as_raw_handle().cast(), &mut i) } == 0
        || i.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
        || (i.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0) != directory
        || (!directory && i.nNumberOfLinks != 1) {
        return Err(anyhow!("invalid staging identity"));
    }
    Ok((i.dwVolumeSerialNumber, i.nFileIndexHigh, i.nFileIndexLow))
}

struct Stage { file: File, _dir: File, _root: File, path: PathBuf }
fn download_stage(manifest: &Manifest, mut response: impl Read) -> ResultType<Stage> {
    let (mut root, mut dir, mut file) = (std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut());
    let mut path = [0u16; 260];
    let code = unsafe { mrdesk_staging_begin(&mut root, &mut dir, &mut file,
        path.as_mut_ptr(), path.len() as u32) };
    if code != 0 { return Err(anyhow!("protected staging creation rejected ({code})")); }
    let (mut writer, dir_guard, root_guard) = handles(root, dir, file)?;
    let end = path.iter().position(|&c| c == 0).filter(|&n| n != 0)
        .ok_or_else(|| anyhow!("invalid staging path"))?;
    let path = PathBuf::from(OsString::from_wide(&path[..end]));
    file_verify::copy_verified(&mut response, &mut writer, manifest.size, &manifest.sha256,
        |_, _| Ok(()))?;
    writer.sync_all()?;
    let ids = (identity(&writer, false)?, identity(&dir_guard, true)?, identity(&root_guard, true)?);
    drop(writer);
    // Keep both original parents pinned throughout reopening.
    let (mut root, mut dir, mut file) = (std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut());
    if unsafe { mrdesk_staging_open(&mut root, &mut dir, &mut file) } != 0 {
        return Err(anyhow!("protected staging reopen failed"));
    }
    let (mut file, dir, root) = handles(root, dir, file)?;
    if (identity(&file, false)?, identity(&dir, true)?, identity(&root, true)?) != ids {
        return Err(anyhow!("protected staging identity changed"));
    }
    file_verify::verify_bytes(&mut file, manifest.size, &manifest.sha256, || Ok(()))?;
    file.seek(SeekFrom::Start(0))?;
    authenticode::verify(&path, &file)?;
    // Native open validates named path, owner, ACL and hardlink count. Repeat
    // against the still-pinned file after Authenticode.
    let (mut r, mut d, mut f) = (std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut());
    if unsafe { mrdesk_staging_open(&mut r, &mut d, &mut f) } != 0 {
        return Err(anyhow!("final staging path check failed"));
    }
    let (named, named_dir, named_root) = handles(r, d, f)?;
    if (identity(&named, false)?, identity(&named_dir, true)?, identity(&named_root, true)?) != ids {
        return Err(anyhow!("final staging identity changed"));
    }
    Ok(Stage { file, _dir: dir, _root: root, path })
}

// Internal read-only identity; never accepts a caller-provided MSI path.
#[derive(Debug, PartialEq, Eq)]
struct PackageIdentity { old_product: String, new_product: String }
fn inspect_msi(stage: &Stage, requested: &str) -> ResultType<PackageIdentity> {
    let (mut old_code, mut new_code) = ([0u16; 39], [0u16; 39]);
    let result = unsafe { mrdesk_worker_inspect_msi(stage.file.as_raw_handle(),
        wide(requested).as_ptr(), wide(version()).as_ptr(),
        old_code.as_mut_ptr(), new_code.as_mut_ptr()) };
    if result != 0 {
        return Err(anyhow!("protected MSI metadata rejected ({result})"));
    }
    fn decode(code: &[u16; 39]) -> ResultType<String> {
        if code[38] != 0 || code[..38].contains(&0) {
            return Err(anyhow!("invalid native product identity"));
        }
        Ok(String::from_utf16(&code[..38])?)
    }
    Ok(PackageIdentity { old_product: decode(&old_code)?, new_product: decode(&new_code)? })
}

fn read_payload_catalog(stage: &Stage) -> ResultType<Vec<payload_catalog::Entry>> {
    let mut bytes = vec![0u8; 1024 * 1024];
    let mut written = 0u32;
    let code = unsafe { mrdesk_worker_payload_catalog(stage.file.as_raw_handle(),
        bytes.as_mut_ptr(), bytes.len() as u32, &mut written) };
    if code != 0 || written == 0 || written as usize > bytes.len() {
        return Err(anyhow!("authenticated MSI payload inventory unavailable ({code})"));
    }
    bytes.truncate(written as usize);
    payload_catalog::parse(&bytes)
}

// A per-file guard keeps every validated directory and the native file
// open while Rust hashes a duplicate of the exact read-only handle.
struct InstalledFile {
    file: File,
    guard: InstalledFileGuard,
}
struct InstalledFileGuard(Raw);
impl Drop for InstalledFileGuard {
    fn drop(&mut self) { unsafe { mrdesk_close_installed_payload(self.0) } }
}
impl InstalledFile {
    fn open(entry: &payload_catalog::Entry) -> ResultType<Self> {
        let (mut raw, mut guard) = (std::ptr::null_mut(), std::ptr::null_mut());
        let status = unsafe { mrdesk_open_installed_payload(
            wide(&entry.path).as_ptr(), &mut raw, &mut guard) };
        if status != 0 || !valid_handle(raw) || guard.is_null() {
            // Native error returns no ownership. Defensively close an
            // unexpected successful partial return.
            if status == 0 {
                if valid_handle(raw) { drop(unsafe { File::from_raw_handle(raw) }); }
                if !guard.is_null() { drop(InstalledFileGuard(guard)); }
            }
            return Err(anyhow!("installed payload path rejected ({status}): {}", entry.path));
        }
        Ok(Self { file: unsafe { File::from_raw_handle(raw) },
            guard: InstalledFileGuard(guard) })
    }
}

// Hold the full native inventory throughout the hash pass and repeat the
// enumeration before returning. This is a bounded read-only observation,
// not an atomic filesystem snapshot or a defense against privileged writers.
struct PayloadTreeGuard(Raw);
impl Drop for PayloadTreeGuard {
    fn drop(&mut self) { unsafe { mrdesk_close_payload_tree(self.0) } }
}
fn scan_installed_tree() -> ResultType<(PayloadTreeGuard, String)> {
    let mut buffer = vec![0u16; 4 * 1024 * 1024];
    let mut written = 0u32;
    let mut raw = std::ptr::null_mut();
    let code = unsafe { mrdesk_scan_installed_payload(buffer.as_mut_ptr(),
        buffer.len() as u32, &mut written, &mut raw) };
    if code != 0 || raw.is_null() {
        return Err(anyhow!("protected installed tree rejected ({code})"));
    }
    let guard = PayloadTreeGuard(raw);
    if written == 0 || written as usize > buffer.len() {
        return Err(anyhow!("invalid installed tree length"));
    }
    Ok((guard, String::from_utf16(&buffer[..written as usize])?))
}

struct VerifiedPayload {
    _initial_tree: PayloadTreeGuard,
    _final_tree: PayloadTreeGuard,
    count: usize,
}

// Verify both the names of all installed objects and each expected file's
// bytes. The caller must keep the returned guards until its final decision.
// No marker removal or installation authority follows from this alone.
fn verify_installed_payload(entries: &[payload_catalog::Entry]) -> ResultType<VerifiedPayload> {
    let (initial, listing) = scan_installed_tree()?;
    payload_catalog::compare_tree(entries, &listing)?;
    let mut identities = std::collections::BTreeSet::new();
    for entry in entries {
        let mut opened = InstalledFile::open(entry)?;
        let before = identity(&opened.file, false)?;
        if !identities.insert(before) {
            return Err(anyhow!("installed payload aliases another file: {}", entry.path));
        }
        file_verify::verify_bytes(&mut opened.file, entry.size, &entry.sha256, || Ok(()))
            .with_context(|| format!("installed payload integrity failed: {}", entry.path))?;
        if identity(&opened.file, false)? != before {
            return Err(anyhow!("installed payload identity changed: {}", entry.path));
        }
        let _ = &opened.guard;
    }
    let (final_tree, final_listing) = scan_installed_tree()?;
    payload_catalog::compare_tree(entries, &final_listing)?;
    Ok(VerifiedPayload { _initial_tree: initial, _final_tree: final_tree,
        count: identities.len() })
}

fn process_candidates() -> ResultType<u32> {
    let mut count = 0;
    match unsafe { mrdesk_worker_processes(&mut count) } {
        0 => Ok(count),
        2 => Err(anyhow!("other MRDesk or RustDesk instance detected")),
        3 => Err(anyhow!("process does not confirm Gate V3 participation")),
        _ => Err(anyhow!("MRDesk process inventory unknown or changed")),
    }
}

fn cached_package_preflight() -> ResultType<()> {
    let mut flags = 0u32;
    let code = unsafe { mrdesk_worker_cached_actions(wide(version()).as_ptr(), &mut flags) };
    if code != 0 {
        return Err(anyhow!("installed MSI cache audit unavailable ({code})"));
    }
    println!("MRDESK_WORKER_CACHED_LEGACY_ACTIONS={flags}");
    if flags != 0 {
        return Err(anyhow!("installed MSI contains legacy shutdown actions; automatic upgrade blocked"));
    }
    Ok(())
}

fn service_preflight() -> ResultType<()> {
    let code = unsafe { mrdesk_worker_service_ready() };
    if code != 0 {
        return Err(anyhow!("installed MRDesk service not confirmed ({code})"));
    }
    match unsafe { mrdesk_worker_installer_idle() } {
        0 => Ok(()),
        2 => Err(anyhow!("Windows Installer busy")),
        _ => Err(anyhow!("Windows Installer state unknown")),
    }
}

// A prepared transaction is not an installation permit. It owns the verified
// manifest identity and borrowed stage/gate for a future single transaction.
// The native coordinator must independently inspect the package once more
// immediately before any marker creation or service stop.
struct PreparedInstall<'a> {
    _gate: &'a Gate,
    stage: &'a mut Stage,
    manifest: &'a Manifest,
    package: PackageIdentity,
    digest: [u8; 32],
}

fn digest_bytes(hex: &str) -> ResultType<[u8; 32]> {
    if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(anyhow!("invalid signed SHA-256"));
    }
    let mut bytes = [0u8; 32];
    for (i, byte) in bytes.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16)?;
    }
    Ok(bytes)
}

impl<'a> PreparedInstall<'a> {
    fn new(gate: &'a Gate, stage: &'a mut Stage,
        manifest: &'a Manifest, package: PackageIdentity) -> ResultType<Self> {
        let digest = digest_bytes(&manifest.sha256)?;
        let mut prepared = Self { _gate: gate, stage, manifest, package, digest };
        prepared.revalidate()?;
        Ok(prepared)
    }

    // Reserved for the post-MSI transaction, never compare the previous
    // installed release with the new release's catalog in diagnostic mode.
    // The caller must retain the gate and durable marker until all final
    // integrity and recovery checks are implemented.
    #[allow(dead_code)]
    fn verify_installed_files(&self) -> ResultType<VerifiedPayload> {
        let entries = read_payload_catalog(self.stage)?;
        verify_installed_payload(&entries)
    }

    fn revalidate(&mut self) -> ResultType<()> {
        // Check the exact held stage, not a caller-selected path.
        let (mut r, mut d, mut f) =
            (std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut());
        if unsafe { mrdesk_staging_open(&mut r, &mut d, &mut f) } != 0 {
            return Err(anyhow!("protected stage no longer valid"));
        }
        let (file, dir, root) = handles(r, d, f)?;
        if identity(&file, false)? != identity(&self.stage.file, false)?
            || identity(&dir, true)? != identity(&self.stage._dir, true)?
            || identity(&root, true)? != identity(&self.stage._root, true)? {
            return Err(anyhow!("protected stage identity changed"));
        }
        file_verify::verify_bytes(&mut self.stage.file, self.manifest.size,
            &self.manifest.sha256, || Ok(()))?;
        self.stage.file.seek(SeekFrom::Start(0))?;
        authenticode::verify(&self.stage.path, &self.stage.file)?;
        if inspect_msi(self.stage, &self.manifest.version)? != self.package {
            return Err(anyhow!("MSI transaction identity changed"));
        }
        process_candidates()?;
        service_preflight()?;
        Ok(())
    }
}

// Only this synchronous callback can produce live post-install evidence.
// The context borrows the same authenticated stage and manifest, and keeps
// the full tree guard alive until the native transaction returns.
struct PostInstallCheck<'a> {
    stage: &'a mut Stage,
    manifest: &'a Manifest,
    catalog: &'a [payload_catalog::Entry],
    verified: Option<VerifiedPayload>,
    error: Option<String>,
}

extern "C" fn verify_post_install(context: Raw) -> i32 {
    if context.is_null() { return 1; }
    let check = unsafe { &mut *(context as *mut PostInstallCheck<'_>) };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> ResultType<()> {
        if check.verified.is_some() { return Err(anyhow!("unexpected repeated post-install callback")); }
        file_verify::verify_bytes(&mut check.stage.file, check.manifest.size,
            &check.manifest.sha256, || Ok(()))?;
        check.stage.file.seek(SeekFrom::Start(0))?;
        authenticode::verify(&check.stage.path, &check.stage.file)?;
        let entries = read_payload_catalog(check.stage)?;
        if entries.as_slice() != check.catalog {
            return Err(anyhow!("authenticated payload catalog changed"));
        }
        check.verified = Some(verify_installed_payload(&entries)?);
        Ok(())
    }));
    match result {
        Ok(Ok(())) => 0,
        Ok(Err(err)) => { check.error = Some(err.to_string()); 1 }
        Err(_) => { check.error = Some("post-install verification panicked".to_owned()); 1 }
    }
}

impl PreparedInstall<'_> {
    fn execute_lab(mut self, catalog: &[payload_catalog::Entry]) -> ResultType<VerifiedPayload> {
        if unsafe { mrdesk_worker_transaction_lab() } != 1 {
            return Err(anyhow!("installation restricted to homologation VM"));
        }
        self.revalidate()?;
        cached_package_preflight()?;
        let Self { _gate, stage, manifest, package, digest } = self;
        let (old, new, before, after) = (wide(&package.old_product),
            wide(&package.new_product), wide(version()), wide(&manifest.version));
        let held = stage.file.as_raw_handle();
        let mut check = PostInstallCheck { stage, manifest, catalog, verified: None, error: None };
        let mut installer_result = 1603u32;
        let status = unsafe { mrdesk_worker_execute_transaction(
            _gate._root.as_raw_handle(), _gate._dir.as_raw_handle(), held,
            old.as_ptr(), new.as_ptr(), before.as_ptr(), after.as_ptr(),
            manifest.size, digest.as_ptr(), verify_post_install,
            (&mut check as *mut PostInstallCheck<'_>).cast(), &mut installer_result) };
        println!("MRDESK_WORKER_TRANSACTION_STATUS={status}");
        println!("MRDESK_WORKER_MSI_RESULT={installer_result}");
        if status != 0 || installer_result != 0 {
            if let Some(error) = check.error { eprintln!("MRDESK_WORKER_POSTCHECK_ERROR: {error}"); }
            return Err(anyhow!("installation not confirmed ({status}); preserve recovery evidence"));
        }
        check.verified.take().ok_or_else(|| anyhow!("missing post-install evidence"))
    }
}

struct ReopenPlan {
    token: OwnedHandle,
    // Hold the verified new tree across Gate release and launch. It is
    // read-only and denies modification/deletion while the app starts.
    _verified: VerifiedPayload,
}
enum Outcome { HandoffStarted, DiagnosticComplete, LabInstalled(Option<ReopenPlan>), LabInstalledCleanupPending, LabRecovered, Cancelled }

fn ui_phase(phase: i32) { unsafe { mrdesk_worker_ui_phase(phase) }; }
fn ui_metric(metric: i32, value: u64) { unsafe { mrdesk_worker_ui_metric(metric, value) }; }
fn ui_result(status: i32) {
    if unsafe { mrdesk_worker_ui_finish(status) } != 0 {
        unsafe { mrdesk_worker_show_ui_result(status) };
    }
}


fn run() -> ResultType<Outcome> {
    // Explicit compile-time homologation gates, no runtime trust toggle.
    if !authenticode::homologation()
        || option_env!("MRDESK_UPDATE_SESSION_GATE") != Some("1")
        || option_env!("MRDESK_RELEASE_PROFILE") != Some("technician") {
        return Err(anyhow!("worker disabled"));
    }
    let args: Vec<String> = std::env::args().skip(1).collect();
    // Explicit internal recovery entry point: no version argument is
    // needed even when the interrupted MSI already installed this release.
    // This is not wired to UAC/UI yet.
    if args.len() == 1 && args[0] == "--mrdesk-recover" {
        if unsafe { mrdesk_worker_transaction_lab() } != 1 {
            return Err(anyhow!("recovery mutation restricted to homologation VM"));
        }
        let key = trusted_key()?.ok_or_else(|| anyhow!("missing update key"))?;
        let evidence = inspect_pending(&key)?
            .ok_or_else(|| anyhow!("recovery target not confirmed"))?;
        evidence.finish()?;
        return Ok(Outcome::LabRecovered);
    }
    let (runtime, interactive) = match args.as_slice() {
        [mode, _] if mode == "--mrdesk-update-version" => (false, false),
        [mode, _] if mode == "--mrdesk-ui-version" => (false, true),
        [mode, _, _] if mode == "--mrdesk-runtime-version" => (true, false),
        [mode, _, _] if mode == "--mrdesk-runtime-ui-version" => (true, true),
        _ => return Err(anyhow!("invalid worker invocation")),
    };
    if interactive && unsafe { mrdesk_worker_transaction_lab() } != 1 {
        return Err(anyhow!("interactive installation restricted to homologation VM"));
    }
    if parse_version(&args[1])? <= parse_version(version())? {
        return Err(anyhow!("invalid requested version"));
    }
    let key = trusted_key()?.ok_or_else(|| anyhow!("missing update key"))?;
    if runtime {
        // Only an inherited synchronization handle, never an authorization.
        let text = &args[2];
        if text.is_empty() || text.len() > 20 || !text.bytes().all(|b| b.is_ascii_digit()) {
            return Err(anyhow!("invalid origin handle"));
        }
        let parent: usize = text.parse()?;
        if parent == 0 || parent.to_string() != *text ||
            unsafe { mrdesk_worker_wait_origin(parent) } != 0 {
            return Err(anyhow!("worker origin exit not confirmed"));
        }
        println!("MRDESK_WORKER_ORIGIN_EXIT_CONFIRMED");
    }
    // No lock inheritance: the runtime independently obtains the gate.
    // A session admitted in the handoff interval blocks this fresh attempt.
    let _gate = match gate(&args[1], runtime) {
        Ok(gate) => gate,
        Err(err) => {
            // Only the installed, authenticated worker can enter this
            // read-only recovery diagnostic. A runtime copy is not trusted
            // to observe a later release's pending record.
            if !runtime && err.to_string() == "worker preflight rejected (7)" {
                diagnose_pending(&key)?;
                return Err(anyhow!("pending update requires recovery; installation blocked"));
            }
            return Err(err);
        }
    };
    if runtime && interactive && unsafe { mrdesk_worker_ui_start() } != 0 {
        return Err(anyhow!("independent update interface unavailable"));
    }
    // Avoid downloading into staging when a known incompatible process is
    // already present. Observe again after network and package verification.
    println!("MRDESK_WORKER_INITIAL_PARTICIPANTS={}", process_candidates()?);
    service_preflight()?;
    println!("MRDESK_WORKER_INITIAL_SERVICE_READY");
    // Old MSI can run during RemoveExistingProducts. Reject before any download.
    cached_package_preflight()?;
    if !runtime {
        // The prior successful runtime cannot remove its own executable.
        // Under normal exclusive admission (no pending marker), the newly
        // installed authenticated worker can remove the signed old copy.
        if unsafe { mrdesk_worker_transaction_lab() } == 1 {
            let cleanup = unsafe { mrdesk_worker_cleanup_runtime(
                _gate._root.as_raw_handle(), _gate._dir.as_raw_handle()) };
            if cleanup != 0 {
                return Err(anyhow!("previous runtime housekeeping unresolved ({cleanup})"));
            }
        }
        let code = unsafe { mrdesk_worker_handoff(wide(&args[1]).as_ptr(), i32::from(interactive)) };
        if code != 0 { return Err(anyhow!("protected worker handoff rejected ({code})")); }
        return Ok(Outcome::HandoffStarted);
    }
    let reopen_token = if interactive {
        let mut token = std::ptr::null_mut();
        let code = unsafe { mrdesk_worker_capture_reopen_token(&mut token) };
        if code != 0 || !valid_handle(token) {
            return Err(anyhow!("ordinary interactive user token unavailable ({code})"));
        }
        Some(unsafe { OwnedHandle::from_raw_handle(token) })
    } else { None };
    if interactive && unsafe { mrdesk_worker_transaction_lab() } == 1 {
        ui_phase(1);
        let close_start = std::time::Instant::now();
        if unsafe { mrdesk_worker_request_desktop_close() } != 0 {
            return Err(anyhow!("cooperative desktop closure not confirmed"));
        }
        println!("MRDESK_WORKER_TIMING_DESKTOP_CLOSE_MS={}", close_start.elapsed().as_millis());
    ui_metric(0, close_start.elapsed().as_millis() as u64);
    }
    if unsafe { mrdesk_worker_transaction_lab() } == 1 &&
        unsafe { mrdesk_worker_desktop_closed() } != 0 {
        return Err(anyhow!("desktop and tray closure not confirmed"));
    }
    println!("MRDESK_WORKER_RUNTIME_ADMISSION_OK");
    ui_phase(2);
    let manifest_start = std::time::Instant::now();
    let manifest_url = format!("{RELEASE_BASE}download/{}/{MANIFEST}", authenticode::release_tag(&args[1]));
    let client = privileged_http_client(Duration::from_secs(30))?;
    let raw = fetch(&client, &manifest_url, MAX_METADATA)?.ok_or_else(|| anyhow!("missing manifest"))?;
    let sig = fetch(&client, &format!("{manifest_url}.sig"), 256)?.ok_or_else(|| anyhow!("missing signature"))?;
    let manifest = verify_manifest(&raw, &sig, &key)?;
    if manifest.version != args[1] || parse_version(&manifest.version)? <= parse_version(version())? {
        return Err(anyhow!("signed version mismatch"));
    }
    println!("MRDESK_WORKER_TIMING_MANIFEST_MS={}", manifest_start.elapsed().as_millis());
    ui_metric(1, manifest_start.elapsed().as_millis() as u64);
    let stage_start = std::time::Instant::now();
    // Only the interactive laboratory flow can use the fixed cache.
    // No paths cross UAC; an alternate administrator account may miss.
    // Verify BEFORE staging creation so a bad cache can safely fall back.
    let cached = if interactive && unsafe { mrdesk_worker_transaction_lab() } == 1 {
        (|| -> ResultType<Option<(cache::Directory, File)>> {
            let dir = cache::Directory::open(false)?;
            let Some(mut file) = dir.read()? else { return Ok(None); };
            file_verify::verify_bytes(&mut file, manifest.size, &manifest.sha256, || Ok(()))?;
            file.seek(SeekFrom::Start(0))?;
            Ok(Some((dir, file)))
        })().unwrap_or(None)
    } else { None };
    let mut stage = if let Some((_dir, file)) = cached {
        println!("MRDESK_WORKER_CACHE_SOURCE_VERIFIED");
        ui_metric(11, 1);
        // Held source denies write/delete sharing; protected staging checks
        // all bytes again, then checks Authenticode and the publisher pin.
        download_stage(&manifest, file)?
    } else {
        println!("MRDESK_WORKER_CACHE_MISS_NETWORK");
        ui_metric(11, 0);
        let client = privileged_http_client(Duration::from_secs(1800))?;
        let response = client.get(&manifest.url).send()?.error_for_status()?;
        if response.content_length().is_some_and(|n| n != manifest.size) {
            return Err(anyhow!("signed size mismatch"));
        }
        download_stage(&manifest, response)?
    };
    println!("MRDESK_WORKER_TIMING_DOWNLOAD_AND_STAGE_MS={}", stage_start.elapsed().as_millis());
    ui_metric(2, stage_start.elapsed().as_millis() as u64);
    let prepare_start = std::time::Instant::now();
    // The stage and gate remain live throughout the diagnostic or laboratory
    // transaction. Existing staging is never reused or recursively deleted.
    println!("MRDESK_WORKER_SIGNED_STAGE_VERIFIED");
    let package = inspect_msi(&stage, &manifest.version)?;
    println!("MRDESK_WORKER_OLD_PRODUCT={}", package.old_product);
    println!("MRDESK_WORKER_NEW_PRODUCT={}", package.new_product);
    println!("MRDESK_WORKER_MSI_IDENTITY_VERIFIED");
    let candidates = process_candidates()?;
    println!("MRDESK_WORKER_PROCESS_CANDIDATES={candidates}");
    service_preflight()?;
    println!("MRDESK_WORKER_SERVICE_READY");
    let prepared = PreparedInstall::new(&_gate, &mut stage, &manifest, package)?;
    // Audit both packages before the laboratory-only mutation coordinator.
    cached_package_preflight()?;
    println!("MRDESK_WORKER_TRANSACTION_PREPARED");
    println!("MRDESK_WORKER_TRANSACTION_SIZE={}", prepared.manifest.size);
    println!("MRDESK_WORKER_TRANSACTION_DIGEST_BYTES={}", prepared.digest.len());
    let mut legacy = 0u32;
    let audit = unsafe { mrdesk_worker_legacy_actions(
        prepared.stage.file.as_raw_handle(), &mut legacy) };
    if audit != 0 {
        return Err(anyhow!("MSI legacy action audit unavailable ({audit})"));
    }
    println!("MRDESK_WORKER_LEGACY_ACTIONS={legacy}");
    if legacy != 0 {
        println!("MRDESK_WORKER_INSTALL_ALLOWED=FALSE");
        return Err(anyhow!("legacy MSI shutdown actions require migration review"));
    }
    let catalog = read_payload_catalog(prepared.stage)?;
    println!("MRDESK_WORKER_AUTHENTICATED_PAYLOAD_ENTRIES={}", catalog.len());
    // The existing homologation/profile gates apply to all entry points.
    // Native code independently checks the same Block 1 VM boundary.
    if unsafe { mrdesk_worker_transaction_lab() } != 1 {
        println!("MRDESK_WORKER_INSTALL_ALLOWED=FALSE");
        return Ok(Outcome::DiagnosticComplete);
    }
    println!("MRDESK_WORKER_TIMING_PREPARE_MS={}", prepare_start.elapsed().as_millis());
    ui_metric(3, prepare_start.elapsed().as_millis() as u64);
    let transaction_start = std::time::Instant::now();
    let verified = prepared.execute_lab(&catalog)?;
    println!("MRDESK_WORKER_TIMING_TRANSACTION_MS={}", transaction_start.elapsed().as_millis());
    ui_metric(4, transaction_start.elapsed().as_millis() as u64);
    ui_phase(5);
    let cleanup_start = std::time::Instant::now();
    println!("MRDESK_WORKER_INSTALLED_PAYLOAD_MATCH_COUNT={}", verified.count);
    ui_metric(14, verified.count as u64);
    let Stage { file, _dir, _root, path: _ } = stage;
    let cleanup = unsafe { mrdesk_cleanup_verified_stage(
        _gate._root.as_raw_handle(), _gate._dir.as_raw_handle(),
        _root.as_raw_handle(), _dir.into_raw_handle(), file.into_raw_handle()) };
    println!("MRDESK_WORKER_STAGE_CLEANUP_STATUS={cleanup}");
    ui_metric(12, cleanup as u64);
    // This process is the old runtime. Never attempt self-deletion.
    println!("MRDESK_WORKER_RUNTIME_CLEANUP_DEFERRED");
    if cleanup != 0 { println!("MRDESK_WORKER_HOUSEKEEPING_REVIEW_REQUIRED"); }
    drop(_root);
    println!("MRDESK_WORKER_TIMING_CLEANUP_MS={}", cleanup_start.elapsed().as_millis());
    ui_metric(5, cleanup_start.elapsed().as_millis() as u64);
    if cleanup != 0 { return Ok(Outcome::LabInstalledCleanupPending); }
    let plan = reopen_token.map(|token| ReopenPlan { token, _verified: verified });
    // _gate is released by run() before the main thread uses the plan.
    Ok(Outcome::LabInstalled(plan))
}

fn main() {
    // Linker import restriction is also required before main.
    if unsafe { SetDefaultDllDirectories(0x800) } == 0 {
        std::process::exit(1);
    }
    // Non-mutating packaging probe. No UAC, network, Gate or MSI.
    // A profile reply is not a signature or proof of functional approval.
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.len() == 1 && args[0] == "--mrdesk-worker-build-profile" {
        if !authenticode::homologation()
            || option_env!("MRDESK_UPDATE_SESSION_GATE") != Some("1")
            || option_env!("MRDESK_RELEASE_PROFILE") != Some("technician")
            || !matches!(trusted_key(), Ok(Some(_))) {
            std::process::exit(1);
        }
        println!("MRDESK_WORKER_PROFILE=technician;VERSION={};ARCH=x86_64;CHANNEL=homologation;GATE=true", version());
        return;
    }
    let interactive = std::env::args().nth(1).is_some_and(|mode|
        mode == "--mrdesk-ui-version" || mode == "--mrdesk-runtime-ui-version");
    match run() {
        Ok(Outcome::HandoffStarted) => {
            println!("MRDESK_WORKER_HANDOFF_STARTED");
            std::process::exit(21);
        }
        Ok(Outcome::LabInstalled(plan)) => {
            println!("MRDESK_WORKER_LAB_INSTALL_CONFIRMED");
            if let Some(plan) = plan {
                ui_phase(6);
                let start = std::time::Instant::now();
                let result = unsafe { mrdesk_worker_reopen(plan.token.as_raw_handle()) };
                println!("MRDESK_WORKER_REOPEN_RESULT={result}");
                ui_metric(15, result as u64);
                ui_metric(16, start.elapsed().as_millis() as u64);
                drop(plan);
                if result != 0 {
                    ui_result(4);
                    std::process::exit(4);
                }
                println!("MRDESK_WORKER_REOPEN_CONFIRMED");
                ui_result(0);
            }
            std::process::exit(0);
        }
        Ok(Outcome::LabInstalledCleanupPending) => {
            eprintln!("MRDESK_WORKER_INSTALL_CONFIRMED_CLEANUP_PENDING");
            if interactive { ui_result(3); }
            std::process::exit(3);
        }
        Ok(Outcome::LabRecovered) => {
            println!("MRDESK_WORKER_LAB_RECOVERY_CONFIRMED");
            std::process::exit(0);
        }
        Ok(Outcome::Cancelled) => {
            if interactive { ui_result(2); }
            std::process::exit(2);
        }
        Ok(Outcome::DiagnosticComplete) => {
            println!("MRDESK_WORKER_INSTALL_NOT_IMPLEMENTED");
            std::process::exit(20);
        }
        Err(err) => {
            eprintln!("MRDESK_WORKER_REJECTED: {err}");
            if interactive { ui_result(1); }
            std::process::exit(1);
        }
    }
}
