"""Read-only check of the cooperative MSI produced by the existing packager.
No installation, extraction, signing or changes to the MSI database.
"""
import ctypes
from ctypes import wintypes
from collections import Counter
from pathlib import Path
import sys
from mrdesk_payload import inventory, HEADER


def verify(msi_path, dist, version):
    api = ctypes.WinDLL("msi.dll", use_last_error=True)
    H = wintypes.UINT
    P = ctypes.POINTER(H)
    U = wintypes.UINT
    D = wintypes.DWORD

    def bind(name, args, result=U):
        fn = getattr(api, name)
        fn.argtypes = args
        fn.restype = result
        return fn

    open_db = bind("MsiOpenDatabaseW", [wintypes.LPCWSTR, wintypes.LPCWSTR, P])
    open_view = bind("MsiDatabaseOpenViewW", [H, wintypes.LPCWSTR, P])
    execute = bind("MsiViewExecute", [H, H])
    fetch = bind("MsiViewFetch", [H, P])
    read_text = bind("MsiRecordGetStringW", [H, U, wintypes.LPWSTR, ctypes.POINTER(D)])
    read_int = bind("MsiRecordGetInteger", [H, U], ctypes.c_int)
    data_size = bind("MsiRecordDataSize", [H, U])
    read_stream = bind("MsiRecordReadStream", [H, U, ctypes.c_void_p, ctypes.POINTER(D)])
    close = bind("MsiCloseHandle", [H])

    def check(code, label):
        if code != 0:
            raise RuntimeError(f"{label}: MSI error {code}")

    def string(record, index):
        buf = ctypes.create_unicode_buffer(1024)
        count = D(len(buf))
        check(read_text(record, index, buf, ctypes.byref(count)), "Read MSI string")
        return buf.value

    db = H()
    check(open_db(str(msi_path), None, ctypes.byref(db)), "Open MSI read-only")

    def rows(sql, read):
        view = H()
        try:
            check(open_view(db, sql, ctypes.byref(view)), "Open MSI query")
            check(execute(view, 0), "Execute MSI query")
            values = []
            while True:
                rec = H()
                code = fetch(view, ctypes.byref(rec))
                if code == 259:
                    return values
                check(code, "Fetch MSI row")
                try:
                    values.append(read(rec))
                    if len(values) > 16384:
                        raise ValueError("Excessive MSI rows")
                finally:
                    close(rec)
        finally:
            if view.value:
                close(view)

    def stream(rec):
        size = data_size(rec, 1)
        if not 0 < size <= 1024 * 1024:
            raise ValueError("Invalid MSI catalog size")
        buf = ctypes.create_string_buffer(size)
        count = D(size)
        check(read_stream(rec, 1, buf, ctypes.byref(count)), "Read MSI catalog")
        if count.value != size:
            raise ValueError("Truncated MSI catalog")
        return buf.raw

    try:
        tick = chr(96)
        q = lambda x: tick + x + tick
        prop = rows(f"SELECT {q('Value')} FROM {q('Property')} WHERE {q('Property')} = 'ProductVersion'", lambda r: string(r, 1))
        if prop not in ([version], [version + ".0"]):
            raise ValueError("MSI version mismatch")
        expected = inventory(dist)
        embedded = rows(f"SELECT {q('Data')} FROM {q('Binary')} WHERE {q('Name')} = 'MRDeskPayloadCatalog'", stream)
        if embedded != [expected]:
            raise ValueError("Embedded catalog differs from packaging input")
        catalog_files = Counter()
        for line in expected.decode("ascii")[len(HEADER):].splitlines():
            _, size, rel = line.split("\t")
            catalog_files[(rel.rsplit("/", 1)[-1].lower(), int(size))] += 1
        files = rows(f"SELECT {q('FileName')}, {q('FileSize')} FROM {q('File')}",
                     lambda r: (string(r, 1).split("|")[-1].lower(), read_int(r, 2)))
        if Counter(files) != catalog_files:
            raise ValueError("MSI File table does not match catalog names/sizes")
        if sum(n == "mrdesk-updateworker.exe" for n, _ in files) != 1:
            raise ValueError("Missing or duplicate Worker in MSI")
        for table in ("ServiceInstall", "ServiceControl"):
            names = rows(f"SELECT {q('Name')} FROM {q(table)}", lambda r: string(r, 1))
            if names != ["MRDesk"]:
                raise ValueError(f"Unexpected {table} service identity")
        actions = rows(f"SELECT {q('Action')} FROM {q('InstallExecuteSequence')}", lambda r: string(r, 1))
        legacy = {"TerminateProcesses", "TerminateBrokers", "TryStopDeleteService",
                  "CreateStartService", "TryDeleteStartupShortcut", "LaunchApp", "LaunchAppTray"}
        if any(a.split(".", 1)[0] in legacy for a in actions):
            raise ValueError("Legacy shutdown action remains scheduled")
        print(f"MRDESK_COOPERATIVE_MSI_CONTENT_OK files={len(files)} version={version}")
    finally:
        close(db)


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit("Expected MSI path, staging distribution and version")
    verify(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(strict=True), sys.argv[3])
