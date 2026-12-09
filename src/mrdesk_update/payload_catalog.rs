//! Bounded inventory from the authenticated MSI's Binary stream.
//! No filesystem access or installation authority in this parser.
use super::*;
use std::collections::BTreeSet;

const MAX_CATALOG: usize = 1024 * 1024;
const MAX_FILES: usize = 8192;
const MAX_TOTAL: u64 = 2 * 1024 * 1024 * 1024;
const REQUIRED: &[&str] = &["mrdesk.exe", "librustdesk.dll", "flutter_windows.dll",
    "data/app.so", "updater/mrdesk-updateworker.exe"];

#[derive(Debug, PartialEq, Eq)]
pub(super) struct Entry {
    pub(super) path: String,
    pub(super) size: u64,
    pub(super) sha256: String,
}

fn safe_part(part: &str) -> bool {
    if part.is_empty() || part.len() > 255 || part == "." || part == ".." ||
        part.ends_with(' ') || part.ends_with('.') ||
        !part.bytes().all(|b| (32..=126).contains(&b) && !b"<>:\"/\\|?*".contains(&b)) {
        return false;
    }
    let base = part.split('.').next().unwrap_or("").to_ascii_uppercase();
    !matches!(base.as_str(), "CON" | "PRN" | "AUX" | "NUL") &&
        !(base.len() == 4 && (base.starts_with("COM") || base.starts_with("LPT")) &&
            (b'1'..=b'9').contains(&base.as_bytes()[3]))
}

pub(super) fn parse(bytes: &[u8]) -> ResultType<Vec<Entry>> {
    if bytes.len() > MAX_CATALOG || !bytes.is_ascii() {
        return Err(anyhow!("invalid payload catalog bounds"));
    }
    let text = std::str::from_utf8(bytes)?;
    let body = text.strip_prefix("MRDESK_PAYLOAD_V1\n")
        .ok_or_else(|| anyhow!("invalid payload catalog header"))?;
    if !body.ends_with('\n') { return Err(anyhow!("unterminated catalog")); }
    let mut entries = Vec::new();
    let mut names = BTreeSet::new();
    let mut dirs = BTreeSet::new();
    let mut total = 0u64;
    for line in body[..body.len()-1].split('\n') {
        let mut fields = line.split('\t');
        let hash = fields.next().unwrap_or("");
        let size_text = fields.next().unwrap_or("");
        let path = fields.next().unwrap_or("");
        if fields.next().is_some() || entries.len() >= MAX_FILES ||
            hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) ||
            size_text.is_empty() || !size_text.bytes().all(|b| b.is_ascii_digit()) ||
            (size_text.len() > 1 && size_text.starts_with('0')) ||
            path.len() > 220 || path.split('/').count() > 17 ||
            !path.split('/').all(safe_part) {
            return Err(anyhow!("invalid payload catalog entry"));
        }
        let size: u64 = size_text.parse()?;
        total = total.checked_add(size).ok_or_else(|| anyhow!("payload size overflow"))?;
        let key = path.to_ascii_lowercase();
        if total > MAX_TOTAL || names.contains(&key) || dirs.contains(&key) {
            return Err(anyhow!("duplicate, conflicting or oversized payload"));
        }
        for (i, _) in key.match_indices('/') {
            if names.contains(&key[..i]) { return Err(anyhow!("payload path conflicts with file")); }
            dirs.insert(key[..i].to_owned());
        }
        names.insert(key);
        entries.push(Entry { path: path.to_owned(), size, sha256: hash.to_owned() });
    }
    if REQUIRED.iter().any(|p| !names.contains(*p)) {
        return Err(anyhow!("required technician payload missing"));
    }
    Ok(entries)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> String {
        let mut s = String::from("MRDESK_PAYLOAD_V1\n");
        for path in REQUIRED { s.push_str(&format!("{}\t10\t{}\n", "a".repeat(64), path)); }
        s
    }
    #[test]
    fn valid_inventory() {
        assert_eq!(parse(fixture().as_bytes()).unwrap().len(), REQUIRED.len());
    }
    #[test]
    fn rejects_path_conflicts_and_traversal() {
        for path in ["../evil.dll", "a/../../evil", "C:/evil", "a\\evil", "CON.txt",
            "MRDesk.exe", "data/app.so/child", "data", "a/evil."] {
            let s = format!("{}{}\t1\t{}\n", fixture(), "a".repeat(64), path);
            assert!(parse(s.as_bytes()).is_err(), "{path}");
        }
    }
    #[test]
    fn rejects_missing_required_and_bad_hash() {
        assert!(parse(b"MRDESK_PAYLOAD_V1\n").is_err());
        assert!(parse(fixture().replace(&"a".repeat(64), "bad").as_bytes()).is_err());
        assert!(parse(fixture().trim_end().as_bytes()).is_err());
    }
}
