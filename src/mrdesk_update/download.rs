//! Verified download and internal guarded artifact handoff.
//! No elevated entry point or installer execution; the UI remains verification-only.
use super::*;
pub(super) use super::file_verify::verify_bytes;
#[cfg(test)]
use super::file_verify::copy_verified;
use hbb_common::tokio;
use std::{
    fs::{File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    os::windows::{fs::OpenOptionsExt, io::{AsRawHandle, FromRawHandle}},
    path::Path,
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
};

use winapi::um::{
    fileapi::{GetFileInformationByHandle, SetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION, FILE_DISPOSITION_INFO},
    handleapi::INVALID_HANDLE_VALUE,
    minwinbase::FileDispositionInfo,
    winbase::{ReOpenFile, FILE_FLAG_OPEN_REPARSE_POINT},
    winnt::{DELETE, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT, FILE_READ_ATTRIBUTES,
        FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, GENERIC_READ, GENERIC_WRITE},
};

// Initial application-level pacing for ordinary (non-elevated) MSI reads.
// This is not an OS network QoS guarantee: HTTP/TLS may buffer ahead.
// Automatic jobs additionally require a known unrestricted Windows network.
const DOWNLOAD_BYTES_PER_SECOND: u64 = 500_000;
const DOWNLOAD_READ_CHUNK: usize = 16 * 1024;

fn pacing_interval(bytes: usize) -> Duration {
    // Round upward; no credit is accumulated while blocked or idle.
    Duration::from_nanos((bytes as u64 * 1_000_000_000 + DOWNLOAD_BYTES_PER_SECOND - 1)
        / DOWNLOAD_BYTES_PER_SECOND)
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static JOB: Mutex<Option<Job>> = Mutex::new(None);

extern "C" { fn mrdesk_network_unrestricted() -> i32; }

struct Job {
    id: u64,
    version: String,
    automatic: bool,
    phase: &'static str,
    received: u64,
    total: u64,
    cancel: bool,
}

impl Job {
    fn running(&self) -> bool {
        matches!(self.phase, "preparing" | "downloading" | "paused" | "paused_network" | "verifying" | "authenticode")
    }
    fn report(&self) -> String {
        json!({"id":self.id.to_string(),"status":self.phase,
            "received":self.received,"total":self.total,"version":self.version,
            "automatic":self.automatic}).to_string()
    }
}

fn error() -> String { json!({"status":"error"}).to_string() }

pub(super) fn start(requested: &str, automatic: bool) -> String {
    if !installed_technician() || !authenticode::publisher_configured() || !matches!(trusted_key(), Ok(Some(_))) {
        return error();
    }
    let (Ok(requested_version), Ok(current)) = (parse_version(requested), parse_version(version())) else {
        return error();
    };
    if requested_version <= current { return error(); }
    let mut guard = JOB.lock().unwrap();
    if let Some(job) = guard.as_mut().filter(|job| job.running()) {
        if job.version == requested && !job.cancel { return job.report(); }
        // Never replace a live writer. A newer discovery may cancel an
        // older automatic job; the next attempt waits for its cleanup.
        if automatic && job.automatic &&
            parse_version(&job.version).is_ok_and(|v| requested_version > v) {
            job.cancel = true;
        }
        return json!({"status":"busy"}).to_string();
    }
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let job = Job { id, version: requested.to_owned(), automatic,
        phase:"preparing", received:0, total:0, cancel:false };
    let report = job.report();
    *guard = Some(job);
    drop(guard);
    let requested = requested.to_owned();
    if std::thread::Builder::new().name("mrdesk-update-download".into())
        .spawn(move || {
            let result = run(id, &requested, automatic);
            if let Err(ref err) = result {
                hbb_common::log::warn!("MRDesk download deferred or failed: {err}");
            }
            if let Some(job) = JOB.lock().unwrap().as_mut().filter(|j| j.id == id) {
                job.phase = if job.cancel { "cancelled" }
                    else if result.is_ok() { "verified" } else { "error" };
            }
        }).is_err() {
        if let Some(job) = JOB.lock().unwrap().as_mut().filter(|j| j.id == id) {
            job.phase = "error";
        }
        return error();
    }
    report
}

pub(super) fn running() -> bool {
    JOB.lock().unwrap().as_ref().is_some_and(Job::running)
}

pub(super) fn cancel_automatic() {
    if let Some(job) = JOB.lock().unwrap().as_mut().filter(|job| job.automatic && job.running()) {
        job.cancel = true;
    }
}

pub(super) fn status(id: &str) -> String {
    let Ok(id) = id.parse::<u64>() else { return error(); };
    JOB.lock().unwrap().as_ref().filter(|job| job.id == id)
        .map(Job::report).unwrap_or_else(error)
}

pub(super) fn cancel(id: &str) -> String {
    let Ok(id) = id.parse::<u64>() else { return error(); };
    let mut guard = JOB.lock().unwrap();
    let Some(job) = guard.as_mut().filter(|job| job.id == id) else { return error(); };
    if job.running() { job.cancel = true; }
    job.report()
}

fn update(id: u64, phase: &'static str, received: u64, total: u64) -> ResultType<()> {
    let mut guard = JOB.lock().unwrap();
    let job = guard.as_mut().filter(|job| job.id == id && !job.cancel)
        .ok_or_else(|| anyhow!("download cancelled"))?;
    job.phase = phase;
    job.received = received;
    job.total = total;
    Ok(())
}

fn check_cancel(id: u64) -> ResultType<()> {
    if JOB.lock().unwrap().as_ref().is_some_and(|job| job.id == id && !job.cancel) {
        Ok(())
    } else {
        Err(anyhow!("download cancelled"))
    }
}

// Never hold a Gate reservation to schedule ordinary downloads. A network
// cost query runs off the HTTP executor along with session observation.
async fn pause_reason(id: u64, automatic: bool) -> ResultType<Option<&'static str>> {
    check_cancel(id)?;
    let reason = tokio::task::spawn_blocking(move || {
        if !super::session_gate::background_idle() { return Some("paused"); }
        if automatic && unsafe { mrdesk_network_unrestricted() } != 1 {
            return Some("paused_network");
        }
        None
    }).await.map_err(|_| anyhow!("activity observation unavailable"))?;
    check_cancel(id)?;
    Ok(reason)
}

async fn wait_for_activity(id: u64, automatic: bool) -> ResultType<&'static str> {
    loop {
        check_cancel(id)?;
        tokio::time::sleep(Duration::from_millis(500)).await;
        if let Some(reason) = pause_reason(id, automatic).await? { return Ok(reason); }
    }
}

fn resume_offset(status: reqwest::StatusCode, range: Option<&str>,
    offset: u64, size: u64) -> ResultType<u64> {
    if size == 0 || offset >= size { return Err(anyhow!("invalid download offset")); }
    if status == reqwest::StatusCode::OK && range.is_none() {
        // A server that ignores Range can safely restart from byte zero.
        return Ok(0);
    }
    if status == reqwest::StatusCode::PARTIAL_CONTENT && offset > 0 &&
        range == Some(format!("bytes {}-{}/{}", offset, size - 1, size).as_str()) {
        return Ok(offset);
    }
    Err(anyhow!("unexpected MSI HTTP range response"))
}

async fn transfer_attempt(
    manifest: &Manifest, file: &mut File, received: &mut u64,
    progress: &mut impl FnMut(&'static str, u64, u64) -> ResultType<()>,
) -> ResultType<()> {
    use reqwest::header::{ACCEPT_ENCODING, CONTENT_ENCODING, CONTENT_RANGE, RANGE};
    // Same HTTPS/redirect policy as discovery. Each attempt owns its client,
    // and a paused attempt drops its request/response and connection pool.
    let client = reqwest::Client::builder()
        .use_rustls_tls().https_only(true).no_gzip().no_zstd()
        .connect_timeout(Duration::from_secs(15))
        .timeout(Duration::from_secs(1800)).pool_max_idle_per_host(0)
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 5 || !trusted_asset_url(attempt.url()) {
                attempt.error("untrusted update redirect")
            } else { attempt.follow() }
        }))
        .user_agent("MRDesk-Updater/1").build()?;
    let mut request = client.get(&manifest.url).header(ACCEPT_ENCODING, "identity");
    if *received != 0 {
        request = request.header(RANGE, format!("bytes={}-", *received));
    }
    let mut response = request.send().await?.error_for_status()?;
    if let Some(encoding) = response.headers().get(CONTENT_ENCODING) {
        if encoding.to_str()? != "identity" {
            return Err(anyhow!("unexpected MSI content encoding"));
        }
    }
    let range = response.headers().get(CONTENT_RANGE)
        .map(|value| value.to_str()).transpose()?;
    let offset = resume_offset(response.status(), range, *received, manifest.size)?;
    if response.content_length().is_some_and(|length| length != manifest.size - offset) {
        return Err(anyhow!("download content length mismatch"));
    }
    if offset == 0 && *received != 0 {
        file.set_len(0)?;
        *received = 0;
    }
    file.seek(SeekFrom::Start(offset))?;
    progress("downloading", *received, manifest.size)?;
    while let Some(chunk) = response.chunk().await? {
        for part in chunk.chunks(DOWNLOAD_READ_CHUNK) {
            let next = received.checked_add(part.len() as u64)
                .ok_or_else(|| anyhow!("download size overflow"))?;
            if next > manifest.size { return Err(anyhow!("download exceeds signed size")); }
            file.write_all(part)?;
            *received = next;
            progress("downloading", *received, manifest.size)?;
            // No accumulated credit and no catch-up burst after a pause.
            tokio::time::sleep(pacing_interval(part.len())).await;
        }
    }
    if *received != manifest.size { return Err(anyhow!("truncated download")); }
    Ok(())
}

async fn transfer_with_pauses(
    id: u64, automatic: bool, manifest: &Manifest, file: &mut File,
    progress: &mut impl FnMut(&'static str, u64, u64) -> ResultType<()>,
) -> ResultType<()> {
    let mut received = 0;
    loop {
        while let Some(reason) = pause_reason(id, automatic).await? {
            progress(reason, received, manifest.size)?;
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        progress("downloading", received, manifest.size)?;
        // Cancellation drops the HTTP future and all of its owned resources.
        // The exclusive temporary file and exact written offset remain local.
        let paused = tokio::select! {
            biased;
            observed = wait_for_activity(id, automatic) => { Some(observed?) }
            result = transfer_attempt(manifest, file, &mut received, progress) => {
                result?;
                None
            }
        };
        if received == manifest.size { break; }
        if let Some(reason) = paused { progress(reason, received, manifest.size)?; }
        else { return Err(anyhow!("incomplete transfer")); }
    }
    check_cancel(id)?;
    file.flush()?;
    // Always verify the complete file, even if its bytes came from several
    // requests. A Range response is not a trust decision.
    verify_bytes(file, manifest.size, &manifest.sha256,
        || progress("verifying", manifest.size, manifest.size))
}

fn reopen(file: &File, access: u32, sharing: u32) -> ResultType<File> {
    let handle = unsafe { ReOpenFile(file.as_raw_handle().cast(), access, sharing, 0) };
    if handle == INVALID_HANDLE_VALUE {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(unsafe { File::from_raw_handle(handle.cast()) })
}

pub(super) fn identity(file: &File) -> ResultType<(u32, u32, u32)> {
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    if unsafe { GetFileInformationByHandle(file.as_raw_handle().cast(), &mut info) } == 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    if info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        return Err(anyhow!("invalid temporary MSI file type"));
    }
    Ok((info.dwVolumeSerialNumber, info.nFileIndexHigh, info.nFileIndexLow))
}

fn mark_delete(file: &File) -> ResultType<()> {
    let mut disposition = FILE_DISPOSITION_INFO { DeleteFile: 1 };
    if unsafe { SetFileInformationByHandle(file.as_raw_handle().cast(), FileDispositionInfo,
        (&mut disposition as *mut FILE_DISPOSITION_INFO).cast(),
        std::mem::size_of::<FILE_DISPOSITION_INFO>() as u32) } == 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}

struct TemporaryDownload {
    active: Option<File>,
    anchor: Option<File>,
    path: PathBuf,
}

impl TemporaryDownload {
    fn file(&mut self) -> ResultType<&mut File> {
        self.active.as_mut().ok_or_else(|| anyhow!("missing temporary MSI handle"))
    }

    fn protect_for_read(&mut self) -> ResultType<()> {
        let writer = self.file()?;
        writer.sync_all()?;
        let expected = identity(writer)?;
        // Attribute-only access does not require data sharing. Keep the object
        // identified while closing the exclusive writer, then reopen by handle.
        let anchor = reopen(writer, FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)?;
        if identity(&anchor)? != expected {
            return Err(anyhow!("temporary MSI identity changed"));
        }
        self.anchor = Some(anchor);
        drop(self.active.take());
        let anchor = self.anchor.as_ref().ok_or_else(|| anyhow!("missing MSI identity handle"))?;
        let reader = reopen(anchor, GENERIC_READ, FILE_SHARE_READ)?;
        if identity(&reader)? != expected {
            return Err(anyhow!("temporary MSI identity changed after reopen"));
        }
        self.active = Some(reader);
        // The trust provider also receives a path. Refuse a substituted path.
        self.verify_path_identity(&self.path)
    }

    fn verify_path_identity(&self, path: &Path) -> ResultType<()> {
        let reader = self.active.as_ref().ok_or_else(|| anyhow!("missing MSI read guard"))?;
        let named = OpenOptions::new().read(true).share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(path)?;
        if identity(&named)? != identity(reader)? {
            return Err(anyhow!("temporary MSI path identity mismatch"));
        }
        Ok(())
    }
}

impl Drop for TemporaryDownload {
    fn drop(&mut self) {
        // Never delete by a path that might have been replaced. DELETE_ON_CLOSE
        // on the writer would prevent the later read-only sharing contract.
        let result = if let Some(anchor) = self.anchor.as_ref() {
            drop(self.active.take());
            reopen(anchor, DELETE, 0).and_then(|file| mark_delete(&file))
        } else if let Some(file) = self.active.as_ref() {
            mark_delete(file)
        } else {
            Ok(())
        };
        if let Err(err) = result {
            hbb_common::log::warn!("MRDesk temporary MSI cleanup failed: {}", err);
        }
    }
}

fn temporary_file() -> ResultType<TemporaryDownload> {
    for _ in 0..16 {
        let path = std::env::temp_dir().join(format!(
            "mrdesk-verify-{:016x}.msi", hbb_common::rand::random::<u64>()));
        match OpenOptions::new().read(true).write(true).create_new(true)
            .access_mode(GENERIC_READ | GENERIC_WRITE | DELETE)
            .share_mode(0).custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(&path) {
            Ok(file) => return Ok(TemporaryDownload { active: Some(file), anchor: None, path }),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e.into()),
        }
    }
    Err(anyhow!("cannot create temporary download file"))
}

fn fetch_verified(id: u64, requested: &str, automatic: bool,
    mut progress: impl FnMut(&'static str, u64, u64) -> ResultType<()>,
) -> ResultType<()> {
    if !installed_technician() || !authenticode::publisher_configured()
        || parse_version(requested)? <= parse_version(version())? {
        return Err(anyhow!("unsupported or non-newer release"));
    }
    // Cache mutations are never performed by an elevated UI.
    if crate::platform::is_elevated(None).unwrap_or(true) {
        return Err(anyhow!("ordinary user cache required"));
    }
    let cache = super::cache::Directory::open(true)?;
    let _cache_lock = cache.lock()?;
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    runtime.block_on(async {
        while let Some(reason) = pause_reason(id, automatic).await? {
            progress(reason, 0, 0)?;
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
        Ok::<(), hbb_common::anyhow::Error>(())
    })?;
    progress("preparing", 0, 0)?;
    let key = trusted_key()?.ok_or_else(|| anyhow!("missing update key"))?;
    let client = http_client(Duration::from_secs(30))?;
    // Fetch the exact signed version, never a caller-provided URL and never
    // the moving latest alias at download time.
    let manifest_url = format!("{RELEASE_BASE}download/{}/{MANIFEST}", authenticode::release_tag(requested));
    let raw = fetch(&client, &manifest_url, MAX_METADATA)?
        .ok_or_else(|| anyhow!("missing update manifest"))?;
    progress("preparing", 0, 0)?;
    let signature = fetch(&client, &format!("{manifest_url}.sig"), 256)?
        .ok_or_else(|| anyhow!("missing update signature"))?;
    let manifest = verify_manifest(&raw, &signature, &key)?;
    if manifest.version != requested || parse_version(&manifest.version)? <= parse_version(version())? {
        return Err(anyhow!("release changed or is not newer"));
    }
    if let Some(mut existing) = cache.read()? {
        // Treat the cache as untrusted even if the previous UI verified it.
        let valid = verify_bytes(&mut existing, manifest.size, &manifest.sha256,
            || progress("verifying", manifest.size, manifest.size))
            .and_then(|_| {
                existing.seek(SeekFrom::Start(0))?;
                progress("authenticode", manifest.size, manifest.size)?;
                authenticode::verify(&cache.package_path(), &existing)
            }).is_ok();
        drop(existing);
        check_cancel(id)?;
        if valid { return Ok(()); }
        cache.discard()?;
    }
    // The blocking metadata client must not be dropped within an async context.
    drop(client);
    let mut temporary = temporary_file()?;
    runtime.block_on(transfer_with_pauses(id, automatic, &manifest, temporary.file()?, &mut progress))?;
    drop(runtime);
    temporary.protect_for_read()?;
    // Mandatory second verification: a writer could have intervened during
    // the transition, before the final read-only guard was acquired.
    verify_bytes(temporary.file()?, manifest.size, &manifest.sha256,
        || progress("verifying", manifest.size, manifest.size))?;
    progress("authenticode", manifest.size, manifest.size)?;
    temporary.file()?.seek(SeekFrom::Start(0))?;
    temporary.verify_path_identity(&temporary.path)?;
    authenticode::verify(&temporary.path, temporary.active.as_ref()
        .ok_or_else(|| anyhow!("missing MSI read guard"))?)?;
    temporary.verify_path_identity(&temporary.path)?;
    progress("authenticode", manifest.size, manifest.size)?;
    cache.store(temporary.file()?, &manifest, || check_cancel(id))?;
    // The original temporary object is removed by its guarded Drop.
    Ok(())
}

fn run(id: u64, requested: &str, automatic: bool) -> ResultType<()> {
    fetch_verified(id, requested, automatic, |phase, received, total|
        update(id, phase, received, total))
}

// Only remove an exact installed-release cache in the ordinary profile,
// after signed discovery confirms the installed version. A failed/unknown
// check never removes a potentially useful package. No elevated deletion.
pub(super) fn cleanup_installed(manifest: &Manifest) {
    if manifest.version != version() || crate::platform::is_elevated(None).unwrap_or(true)
        || !super::session_gate::background_idle() { return; }
    let result = (|| -> ResultType<()> {
        let cache = super::cache::Directory::open(false)?;
        let _lock = cache.lock()?;
        let Some(mut file) = cache.read()? else { return Ok(()); };
        let same = verify_bytes(&mut file, manifest.size, &manifest.sha256, || Ok(())).is_ok();
        drop(file);
        if same { cache.discard()?; }
        Ok(())
    })();
    if let Err(err) = result {
        hbb_common::log::debug!("MRDesk installed cache cleanup deferred: {err}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    const HASH: &str = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

    #[test]
    fn pacing_uses_decimal_kilobytes_and_rounds_up() {
        assert_eq!(pacing_interval(0), Duration::ZERO);
        assert_eq!(pacing_interval(1), Duration::from_micros(2));
        assert_eq!(pacing_interval(DOWNLOAD_READ_CHUNK), Duration::from_micros(32768));
        assert_eq!(pacing_interval(500_000), Duration::from_secs(1));
    }

    #[test]
    fn range_resume_or_safe_restart() {
        use reqwest::StatusCode;
        assert_eq!(resume_offset(StatusCode::OK, None, 0, 100).unwrap(), 0);
        assert_eq!(resume_offset(StatusCode::OK, None, 10, 100).unwrap(), 0);
        assert_eq!(resume_offset(StatusCode::PARTIAL_CONTENT, Some("bytes 10-99/100"), 10, 100).unwrap(), 10);
        for range in [None, Some("bytes 9-99/100"), Some("bytes 10-98/100"), Some("bytes 10-99/101")] {
            assert!(resume_offset(StatusCode::PARTIAL_CONTENT, range, 10, 100).is_err());
        }
        assert!(resume_offset(StatusCode::PARTIAL_CONTENT, Some("bytes 0-99/100"), 0, 100).is_err());
        assert!(resume_offset(StatusCode::OK, Some("bytes 10-99/100"), 10, 100).is_err());
        assert!(resume_offset(StatusCode::OK, None, 100, 100).is_err());
    }

    #[test]
    fn downloads_and_verifies_exact_bytes() {
        let mut target = Cursor::new(Vec::new());
        let mut verified = false;
        copy_verified(&mut Cursor::new(b"abc"), &mut target, 3, HASH,
            |_, verifying| { verified |= verifying; Ok(()) }).unwrap();
        assert!(verified);
        assert_eq!(target.into_inner(), b"abc".to_vec());
    }

    #[test]
    fn rejects_truncated_oversized_and_modified_payloads() {
        for data in [b"ab".as_slice(), b"abcd".as_slice(), b"abd".as_slice()] {
            assert!(copy_verified(&mut Cursor::new(data), &mut Cursor::new(Vec::new()),
                3, HASH, |_,_| Ok(())).is_err());
        }
    }

    #[test]
    fn read_guard_preserves_identity_and_denies_writes_and_deletion() {
        let mut temporary = temporary_file().unwrap();
        let path = temporary.path.clone();
        temporary.file().unwrap().write_all(b"abc").unwrap();
        let original = identity(temporary.file().unwrap()).unwrap();
        temporary.protect_for_read().unwrap();
        assert_eq!(identity(temporary.file().unwrap()).unwrap(), original);
        verify_bytes(temporary.file().unwrap(), 3, HASH, || Ok(())).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"abc");
        for result in [OpenOptions::new().write(true).open(&path),
                       OpenOptions::new().append(true).open(&path)] {
            assert_eq!(result.unwrap_err().raw_os_error(), Some(32));
        }
        assert_eq!(std::fs::remove_file(&path).unwrap_err().raw_os_error(), Some(32));
        drop(temporary);
        assert!(!path.exists());
    }

    #[test]
    fn final_verification_rejects_changed_hash_or_size() {
        let mut temporary = temporary_file().unwrap();
        temporary.file().unwrap().write_all(b"abd").unwrap();
        temporary.protect_for_read().unwrap();
        assert!(verify_bytes(temporary.file().unwrap(), 3, HASH, || Ok(())).is_err());
        assert!(verify_bytes(temporary.file().unwrap(), 2, HASH, || Ok(())).is_err());
    }

    #[test]
    fn cancellation_prevents_success() {
        assert!(copy_verified(&mut Cursor::new(b"abc"), &mut Cursor::new(Vec::new()),
            3, HASH, |_,verifying| if verifying { Err(anyhow!("cancelled")) } else { Ok(()) }).is_err());
    }
}
