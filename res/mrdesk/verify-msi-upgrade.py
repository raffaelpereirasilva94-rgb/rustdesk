"""Read MSI ProductVersion using the Windows Installer API, without COM."""
import ctypes
from ctypes import wintypes
from pathlib import Path
import re
import sys


def product_version(path):
    msi = ctypes.WinDLL("msi.dll", use_last_error=True)
    handle = wintypes.UINT
    ptr = ctypes.POINTER(handle)

    def bind(name, args):
        fn = getattr(msi, name)
        fn.argtypes = args
        fn.restype = wintypes.UINT
        return fn

    open_db = bind("MsiOpenDatabaseW", [wintypes.LPCWSTR, wintypes.LPCWSTR, ptr])
    open_view = bind("MsiDatabaseOpenViewW", [handle, wintypes.LPCWSTR, ptr])
    execute = bind("MsiViewExecute", [handle, handle])
    fetch = bind("MsiViewFetch", [handle, ptr])
    read = bind("MsiRecordGetStringW", [handle, wintypes.UINT, wintypes.LPWSTR, ctypes.POINTER(wintypes.DWORD)])
    close = bind("MsiCloseHandle", [handle])

    def check(code, action):
        if code:
            raise RuntimeError(f"{action} failed: Windows Installer error {code}")

    db, view, record = handle(), handle(), handle()
    try:
        check(open_db(str(path), None, ctypes.byref(db)), "Open MSI read-only")
        sql = "SELECT " + chr(96) + "Value" + chr(96) + " FROM " + chr(96) + "Property" + chr(96) + " WHERE " + chr(96) + "Property" + chr(96) + " = 'ProductVersion'"
        check(open_view(db, sql, ctypes.byref(view)), "Open ProductVersion query")
        check(execute(view, 0), "Execute query")
        check(fetch(view, ctypes.byref(record)), "Fetch ProductVersion")
        buf = ctypes.create_unicode_buffer(256)
        size = wintypes.DWORD(len(buf))
        check(read(record, 1, buf, ctypes.byref(size)), "Read ProductVersion")
        return buf.value
    finally:
        for h in (record, view, db):
            if h.value:
                close(h)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: verify-msi-upgrade.py MSI")
    path = Path(sys.argv[1]).resolve(strict=True)
    version = product_version(path)
    if not re.fullmatch(r"0\.2\.1(?:\.0)?", version):
        raise SystemExit(f"Incorrect MSI ProductVersion: {version}")
    print(f"MSI_UPGRADE_VERSION_OK={version}")
