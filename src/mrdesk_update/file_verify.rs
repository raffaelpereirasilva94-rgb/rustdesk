//! Shared bounded streaming and SHA-256 verification.
use super::*;
use std::io::{Read, Write, Seek, SeekFrom};

pub(super) fn verify_bytes<F: Read + Seek>(
    file: &mut F, expected_size: u64, expected_hash: &str,
    mut progress: impl FnMut() -> ResultType<()>,
) -> ResultType<()> {
    use sha2::{Digest, Sha256};
    file.seek(SeekFrom::Start(0))?;
    let mut digest = Sha256::new();
    let mut buffer = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        progress()?;
        let n = file.read(&mut buffer)?;
        if n == 0 { break; }
        total += n as u64;
        if total > expected_size { return Err(anyhow!("MSI exceeds signed size")); }
        digest.update(&buffer[..n]);
    }
    if total != expected_size { return Err(anyhow!("MSI size mismatch")); }
    if !format!("{:x}", digest.finalize()).eq_ignore_ascii_case(expected_hash) {
        return Err(anyhow!("download SHA-256 mismatch"));
    }
    progress()?;
    Ok(())
}

pub(super) fn copy_verified<R: Read, F: Read + Write + Seek>(
    reader: &mut R, file: &mut F, expected_size: u64, expected_hash: &str,
    mut progress: impl FnMut(u64, bool) -> ResultType<()>,
) -> ResultType<()> {
    if expected_size == 0 || expected_size > MAX_MSI {
        return Err(anyhow!("invalid signed download size"));
    }
    let mut total = 0u64;
    let mut buffer = [0u8; 64 * 1024];
    loop {
        progress(total, false)?;
        let n = reader.read(&mut buffer)?;
        if n == 0 { break; }
        total += n as u64;
        if total > expected_size { return Err(anyhow!("download exceeds signed size")); }
        file.write_all(&buffer[..n])?;
    }
    if total != expected_size { return Err(anyhow!("truncated download")); }
    file.flush()?;
    verify_bytes(file, expected_size, expected_hash, || progress(total, true))
}

