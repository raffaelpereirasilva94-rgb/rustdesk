//! Verified download and internal guarded artifact handoff.
//! No elevated entry point or installer execution; the UI remains verification-only.
use super::*;
pub(super) use super::file_verify::verify_bytes;
use super::file_verify::copy_verified;
use std::{
    fs::{File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    os::windows::{fs::OpenOptionsExt, io::{AsRawHandle, FromRawHandle}},
    path::Path,
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
    time::Instant,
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
// Do not enable automatic startup jobs until machine-wide session observation
// and metered-network policy are available.
const DOWNLOAD_BYTES_PER_SECOND: u64 = 500_000;
const DOWNLOAD_READ_CHUNK: usize = 16 * 1024;

fn pacing_interval(bytes: usize) -> Duration {
    // Round upward; no credit is accumulated while blocked or idle.
    Duration::from_nanos((bytes as u64 * 1_000_000_000 + DOWNLOAD_BYTES_PER_SECOND - 1)
        / DOWNLOAD_BYTES_PER_SECOND)
}

struct PacedReader<R> {
    inner: R,
    next_read: Instant,
}

impl<R> PacedReader<R> {
    fn new(inner: R) -> Self {
        Self { inner, next_read: Instant::now() }
    }
}

impl<R: Read> Read for PacedReader<R> {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        if buffer.is_empty() { return Ok(0); }
        // Bound each application read and avoid a catch-up burst after a
        // slow read. The existing copy loop checks cancellation between reads.
        loop {
            let remaining = self.next_read.saturating_duration_since(Instant::now());
            if remaining.is_zero() { break; }
            std::thread::sleep(remaining);
        }
        let limit = buffer.len().min(DOWNLOAD_READ_CHUNK);
        let n = self.inner.read(&mut buffer[..limit])?;
        self.next_read = Instant::now() + pacing_interval(n);
        Ok(n)
    }
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static JOB: Mutex<Option<Job>> = Mutex::new(None);

struct Job {
    id: u64,
    phase: &'static str,
    received: u64,
    total: u64,
    cancel: bool,
}

impl Job {
    fn running(&self) -> bool {
        matches!(self.phase, "preparing" | "downloading" | "verifying" | "authenticode")
    }
    fn report(&self) -> String {
        json!({"id":self.id.to_string(),"status":self.phase,
            "received":self.received,"total":self.total}).to_string()
    }
}

fn error() -> String { json!({"status":"error"}).to_string() }

pub(super) fn start(requested: &str) -> String {
    if !installed_technician() || !authenticode::publisher_configured() || !matches!(trusted_key(), Ok(Some(_))) {
        return error();
    }
    let (Ok(requested_version), Ok(current)) = (parse_version(requested), parse_version(version())) else {
        return error();
    };
    if requested_version <= current { return error(); }
    let mut guard = JOB.lock().unwrap();
    if guard.as_ref().is_some_and(Job::running) {
        return json!({"status":"busy"}).to_string();
    }
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let job = Job { id, phase:"preparing", received:0, total:0, cancel:false };
    let report = job.report();
    *guard = Some(job);
    drop(guard);
    let requested = requested.to_owned();
    if std::thread::Builder::new().name("mrdesk-update-download".into())
        .spawn(move || {
            let result = run(id, &requested);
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

// Keep the original manifest/signature and guarded bytes together until
// the consumer finishes. The existing verification-only job still drops
// the artifact immediately; an elevated consumer is not wired yet.
struct VerifiedDownload {
    temporary: TemporaryDownload,
    raw: Vec<u8>,
    signature: Vec<u8>,
}

impl VerifiedDownload {
    #[allow(dead_code)]
    fn into_stage(mut self) -> ResultType<super::staging::VerifiedStage> {
        if !crate::platform::is_elevated(None).unwrap_or(false) {
            return Err(anyhow!("elevated staging required"));
        }
        self.temporary.verify_path_identity(&self.temporary.path)?;
        // The stage independently verifies the signed metadata and the
        // copied bytes; never treat the earlier result as authorization.
        super::staging::prepare(self.temporary.file()?, &self.raw, &self.signature)
    }
}

fn fetch_verified(requested: &str,
    mut progress: impl FnMut(&'static str, u64, u64) -> ResultType<()>,
) -> ResultType<VerifiedDownload> {
    if !installed_technician() || !authenticode::publisher_configured()
        || parse_version(requested)? <= parse_version(version())? {
        return Err(anyhow!("unsupported or non-newer release"));
    }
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
    progress("downloading", 0, manifest.size)?;
    let download_client = http_client(Duration::from_secs(1800))?;
    let response = download_client.get(&manifest.url).send()?.error_for_status()?;
    if response.content_length().is_some_and(|len| len != manifest.size) {
        return Err(anyhow!("download content length mismatch"));
    }
    let mut response = PacedReader::new(response);
    let mut temporary = temporary_file()?;
    copy_verified(&mut response, temporary.file()?, manifest.size, &manifest.sha256,
        |bytes, verifying| progress(if verifying {"verifying"} else {"downloading"},
            bytes, manifest.size))?;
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
    Ok(VerifiedDownload { temporary, raw, signature })
}

fn run(id: u64, requested: &str) -> ResultType<()> {
    // Verification-only behavior remains unchanged, including cleanup.
    let verified = fetch_verified(requested, |phase, received, total|
        update(id, phase, received, total))?;
    drop(verified);
    Ok(())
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
    fn paced_reader_limits_each_read_and_preserves_payload() {
        let data = vec![0x5a; DOWNLOAD_READ_CHUNK + 7];
        let mut reader = PacedReader::new(Cursor::new(data.clone()));
        let mut buffer = vec![0u8; data.len()];
        let first = reader.read(&mut buffer).unwrap();
        assert_eq!(first, DOWNLOAD_READ_CHUNK);
        assert_eq!(&buffer[..first], &data[..first]);
        let second = reader.read(&mut buffer[first..]).unwrap();
        assert_eq!(second, 7);
        assert_eq!(buffer, data);
        assert_eq!(reader.read(&mut [0u8; 1]).unwrap(), 0);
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
