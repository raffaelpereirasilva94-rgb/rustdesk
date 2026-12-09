//! Interrupted transaction metadata is a recovery hint, not trusted release data.
use super::*;

#[derive(Debug)]
pub(super) struct RecoveryRecord {
    pub(super) old_product: String,
    pub(super) new_product: String,
    pub(super) old_version: String,
    pub(super) new_version: String,
    pub(super) size: u64,
    pub(super) sha256: String,
}

fn guid(value: &str) -> bool {
    let b = value.as_bytes();
    b.len() == 38 && b[0] == b'{' && b[37] == b'}' &&
        (1..37).all(|i| if [9, 14, 19, 24].contains(&i) {
            b[i] == b'-'
        } else { b[i].is_ascii_hexdigit() })
}

pub(super) fn parse(bytes: &[u8]) -> ResultType<RecoveryRecord> {
    if bytes.len() > 1024 || !bytes.is_ascii() || !bytes.ends_with(b"\n") {
        return Err(anyhow!("invalid pending record bounds"));
    }
    let mut lines = std::str::from_utf8(&bytes[..bytes.len()-1])?.split('\n');
    if lines.next() != Some("MRDESK_MSI_TRANSACTION_V1") {
        return Err(anyhow!("unknown pending record format"));
    }
    fn field<'a>(lines: &mut std::str::Split<'a, char>, prefix: &str) -> ResultType<&'a str> {
        lines.next().and_then(|s| s.strip_prefix(prefix))
            .ok_or_else(|| anyhow!("missing or unordered pending record field"))
    }
    let old_product = field(&mut lines, "old_product=")?;
    let new_product = field(&mut lines, "new_product=")?;
    let old_version = field(&mut lines, "old_version=")?;
    let new_version = field(&mut lines, "new_version=")?;
    let size_text = field(&mut lines, "size=")?;
    let sha256 = field(&mut lines, "sha256=")?;
    if lines.next().is_some() || !guid(old_product) || !guid(new_product) ||
        old_product.eq_ignore_ascii_case(new_product) ||
        parse_version(new_version)? <= parse_version(old_version)? ||
        size_text.is_empty() || size_text.starts_with('0') ||
        !size_text.bytes().all(|b| b.is_ascii_digit()) ||
        sha256.len() != 64 ||
        !sha256.bytes().all(|b| b.is_ascii_digit() || (b'A'..=b'F').contains(&b)) {
        return Err(anyhow!("invalid pending transaction identity"));
    }
    let size = size_text.parse::<u64>()?;
    if size == 0 || size > MAX_MSI { return Err(anyhow!("invalid pending MSI size")); }
    Ok(RecoveryRecord { old_product: old_product.to_owned(), new_product: new_product.to_owned(),
        old_version: old_version.to_owned(), new_version: new_version.to_owned(),
        size, sha256: sha256.to_owned() })
}

impl RecoveryRecord {
    // The manifest must already have passed the existing Ed25519 verifier.
    pub(super) fn match_manifest(&self, manifest: &Manifest) -> ResultType<()> {
        if manifest.version != self.new_version || manifest.size != self.size ||
            !manifest.sha256.eq_ignore_ascii_case(&self.sha256) {
            return Err(anyhow!("pending record does not match signed release"));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> String {
        format!("MRDESK_MSI_TRANSACTION_V1\nold_product={{11111111-1111-1111-1111-111111111111}}\nnew_product={{22222222-2222-2222-2222-222222222222}}\nold_version=0.3.0\nnew_version=0.3.1\nsize=123\nsha256={}\n", "A".repeat(64))
    }
    #[test]
    fn parses_canonical_record() {
        let r = parse(fixture().as_bytes()).unwrap();
        assert_eq!(r.new_version, "0.3.1");
        assert_eq!(r.size, 123);
    }
    #[test]
    fn rejects_partial_duplicate_and_invalid_record() {
        let f = fixture();
        for bad in [f.trim_end().to_owned(), format!("{f}size=123\n"),
            f.replace("size=123", "size=0123"), f.replace("0.3.1", "0.3.0"),
            f.replace("22222222-2222-2222-2222-222222222222", "11111111-1111-1111-1111-111111111111"),
            f.replace(&"A".repeat(64), &"a".repeat(64)),
            f.replace("old_version=", "new_version=")] {
            assert!(parse(bad.as_bytes()).is_err());
        }
    }
}
