"""Payload inventory embedded in the opt-in cooperative MSI before signing.

The existing signed release manifest remains unchanged. The embedded Binary
stream is covered by the approved MSI's SHA-256 and publisher verification.
No separate trust key, external catalog, or installed self-reported hashes.
"""
import hashlib
import os
import re
import stat
from pathlib import Path

HEADER = "MRDESK_PAYLOAD_V1\n"
MAX_CATALOG = 1024 * 1024
MAX_FILES = 8192
MAX_TOTAL = 2 * 1024 * 1024 * 1024
REQUIRED = {"mrdesk.exe", "librustdesk.dll", "flutter_windows.dll",
            "data/app.so", "updater/mrdesk-updateworker.exe"}
RESERVED = re.compile(r"^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$", re.I)


def safe_part(part):
    return (0 < len(part) <= 255 and part not in (".", "..")
            and not part.endswith((" ", "."))
            and all(32 <= ord(c) <= 126 and c not in '<>:"/\\|?*' for c in part)
            and not RESERVED.fullmatch(part.split(".", 1)[0]))


def inventory(dist):
    dist = Path(dist)
    rows = {}
    total = 0
    # Do not traverse any junction, symlink or other reparse object.
    def walk(directory, parts):
        nonlocal total
        for entry in os.scandir(directory):
            # On Windows DirEntry.stat reports st_nlink as zero. Use the
            # uncached path stat so the single-link requirement stays enforced.
            s = os.stat(entry.path, follow_symlinks=False)
            if (entry.is_symlink() or getattr(s, "st_file_attributes", 0) & 0x400
                    or not safe_part(entry.name)):
                raise ValueError("unsafe payload entry: " + entry.name)
            rel = "/".join(parts + [entry.name])
            if len(rel) > 220 or len(parts) > 16:
                raise ValueError("payload path exceeds laboratory bounds")
            if stat.S_ISDIR(s.st_mode):
                walk(entry.path, parts + [entry.name])
                continue
            if not stat.S_ISREG(s.st_mode) or s.st_nlink != 1:
                raise ValueError(f"unexpected payload file type: {rel} (mode={s.st_mode:#o}, links={s.st_nlink})")
            key = rel.lower()
            if key in rows or len(rows) >= MAX_FILES:
                raise ValueError("duplicate or excessive payload files")
            digest = hashlib.sha256()
            size = 0
            with open(entry.path, "rb") as stream:
                for chunk in iter(lambda: stream.read(65536), b""):
                    size += len(chunk)
                    total += len(chunk)
                    if total > MAX_TOTAL:
                        raise ValueError("payload exceeds size limit")
                    digest.update(chunk)
                end = os.fstat(stream.fileno())
            if size != s.st_size or end.st_size != size or end.st_mtime_ns != s.st_mtime_ns:
                raise ValueError("payload changed during inventory")
            if entry.name.lower() == "mrdesk.exe" and key != "mrdesk.exe":
                raise ValueError("nested executable is excluded by WiX generator")
            rows[key] = (rel, size, digest.hexdigest())
    top = dist.stat(follow_symlinks=False)
    if not stat.S_ISDIR(top.st_mode) or dist.is_symlink() or getattr(top, "st_file_attributes", 0) & 0x400:
        raise ValueError("unsafe payload root")
    walk(dist, [])
    if not REQUIRED.issubset(rows):
        raise ValueError("required technician payload missing: " + str(sorted(REQUIRED - rows.keys())))
    data = (HEADER + "".join(f"{digest}\t{size}\t{rel}\n"
                            for rel, size, digest in (rows[k] for k in sorted(rows)))).encode("ascii")
    if len(data) > MAX_CATALOG:
        raise ValueError("payload catalog exceeds limit")
    return data


def embed_catalog(base, dist):
    package = Path(base) / "Package"
    target = package / "Package.wxs"
    text = target.read_text(encoding="utf-8-sig")
    anchor = '\t\t<Icon Id="AppIcon" SourceFile="Resources\\icon.ico" />'
    if text.count(anchor) != 1 or "MRDeskPayloadCatalog" in text:
        raise ValueError("unexpected WiX catalog anchor")
    data = inventory(dist)
    # Outside the application payload: the catalog is an MSI Binary stream,
    # never a mutable installed file or input to a custom action.
    with (package / "MRDeskPayloadCatalog.txt").open("xb") as output:
        output.write(data)
    text = text.replace(anchor, anchor + '\n\t\t<Binary Id="MRDeskPayloadCatalog" SourceFile="MRDeskPayloadCatalog.txt" />', 1)
    target.write_text(text, encoding="utf-8-sig")
    print("MRDESK_PAYLOAD_CATALOG_PREPARED")
