"""Read-only check of the cooperative MSI produced by the existing packager.
No installation, extraction, signing or changes to the MSI database.
"""
import ctypes
import hashlib
from ctypes import wintypes
from collections import Counter
from pathlib import Path
import sys
from mrdesk_payload import inventory, HEADER


def verify_upgrade_policy(rows, string, read_int, version):
    """Enforce the actual MSI policy, not just the authoring template."""
    q = lambda value: chr(96) + value + chr(96)
    columns = ("UpgradeCode", "VersionMin", "VersionMax", "Attributes", "ActionProperty")
    upgrades = rows(f"SELECT {', '.join(map(q, columns))} FROM {q('Upgrade')}",
                    lambda r: (string(r, 1), string(r, 2), string(r, 3),
                               read_int(r, 4), string(r, 5)))
    by_property = {row[4]: row for row in upgrades}
    expected = {"WIX_UPGRADE_DETECTED", "WIX_DOWNGRADE_DETECTED", "MRDESK_SAME_VERSION_FOUND"}
    if len(upgrades) != 3 or set(by_property) != expected:
        raise ValueError("unexpected MSI upgrade policy rows")
    if len({row[0] for row in upgrades}) != 1:
        raise ValueError("unexpected MSI upgrade identities")

    def is_current(value):
        return value in (version, version + ".0")

    old = by_property["WIX_UPGRADE_DETECTED"]
    newer = by_property["WIX_DOWNGRADE_DETECTED"]
    same = by_property["MRDESK_SAME_VERSION_FOUND"]
    # MSI upgrade attribute bits: OnlyDetect=2, VersionMinInclusive=256,
    # VersionMaxInclusive=512. Never remove a same-version/newer product.
    if old[1] or not is_current(old[2]) or old[3] & (2 | 512):
        raise ValueError("older-version removal boundary is not exclusive")
    if not is_current(newer[1]) or newer[2] or not newer[3] & 2 or newer[3] & 256:
        raise ValueError("downgrade detection boundary is not exclusive")
    if (not is_current(same[1]) or not is_current(same[2])
            or (same[3] & (2 | 256 | 512)) != (2 | 256 | 512)):
        raise ValueError("same-version detection is not detect-only and inclusive")

    secure = rows(f"SELECT {q('Value')} FROM {q('Property')} WHERE {q('Property')} = 'SecureCustomProperties'",
                  lambda r: string(r, 1))
    if len(secure) != 1 or not expected.issubset(set(secure[0].split(";"))):
        raise ValueError("upgrade detection properties are not secure")

    conditions = rows(f"SELECT {q('Condition')} FROM {q('LaunchCondition')}", lambda r: string(r, 1))
    if conditions.count("Installed OR NOT MRDESK_SAME_VERSION_FOUND") != 1:
        raise ValueError("same-version launch block missing")

    sequence = rows(f"SELECT {q('Action')}, {q('Condition')}, {q('Sequence')} FROM {q('InstallExecuteSequence')}",
                    lambda r: (string(r, 1), string(r, 2), read_int(r, 3)))
    actions = {row[0]: row for row in sequence}
    required = ("FindRelatedProducts", "LaunchConditions", "InstallValidate",
                "InstallInitialize", "RemoveExistingProducts", "InstallFinalize")
    if any(name not in actions for name in required):
        raise ValueError("required upgrade sequence action missing")
    if any(actions[name][1] for name in required):
        raise ValueError("required upgrade sequence action is conditional")
    numbers = [actions[name][2] for name in required]
    if numbers != sorted(set(numbers)) or any(number <= 0 for number in numbers):
        raise ValueError("unexpected upgrade execution sequence")
    print("MRDESK_COOPERATIVE_UPGRADE_TABLE_OK")


def verify_bootstrap(rows, string, read_int, read_binary, cert_path):
    from mrdesk_bootstrap import ACTIONS, GATE_ID, GATE_SHA256, CONSENT, CONDITION, CERT_SHA256, pinned
    q = lambda v: chr(96) + v + chr(96)
    expected = {
        ACTIONS[0]: (1, "Custom_Actions_Dll", ACTIONS[0]),
        ACTIONS[1]: (1 | 0x400 | 0x800 | 0x100, "Custom_Actions_Dll", ACTIONS[1]),
        ACTIONS[2]: (1 | 0x400 | 0x800, "Custom_Actions_Dll", ACTIONS[2]),
        ACTIONS[3]: (2 | 0x400 | 0x800, GATE_ID, "--provision"),
    }
    data = rows(f"SELECT {q('Action')}, {q('Type')}, {q('Source')}, {q('Target')} FROM {q('CustomAction')}",
                lambda r: (string(r, 1), read_int(r, 2), string(r, 3), string(r, 4)))
    actual = {name: (kind, source, target) for name, kind, source, target in data if name in ACTIONS}
    if actual != expected:
        raise ValueError("bootstrap custom action types or entry points diverged")
    seq = rows(f"SELECT {q('Action')}, {q('Condition')}, {q('Sequence')} FROM {q('InstallExecuteSequence')}",
               lambda r: (string(r, 1), string(r, 2), read_int(r, 3)))
    seq = {name: (cond, number) for name, cond, number in seq}
    order = ("InstallInitialize", "InstallFiles", *ACTIONS, "StartServices", "InstallFinalize")
    nums = [seq[name][1] for name in order]
    if nums != sorted(set(nums)) or any(n <= 0 for n in nums):
        raise ValueError("bootstrap service ordering diverged")
    if any(seq[name][0] != CONDITION for name in ACTIONS):
        raise ValueError("bootstrap condition diverged")
    props = dict(rows(f"SELECT {q('Property')}, {q('Value')} FROM {q('Property')} "
                      f"WHERE {q('Property')} = '{CONSENT}' OR {q('Property')} = 'SecureCustomProperties'",
                      lambda r: (string(r, 1), string(r, 2))))
    if props.get(CONSENT) or CONSENT not in props.get("SecureCustomProperties", "").split(";"):
        raise ValueError("bootstrap consent defaults or transfer diverged")
    controls = rows(f"SELECT {q('Dialog_')}, {q('Control')}, {q('Type')}, {q('Property')} FROM {q('Control')}",
                    lambda r: (string(r, 1), string(r, 2), string(r, 3), string(r, 4)))
    if ("MyInstallDirDlg", "MRDeskTrustConsent", "CheckBox", CONSENT) not in controls:
        raise ValueError("bootstrap interactive consent missing")
    def binary(name):
        values = rows(f"SELECT {q('Data')} FROM {q('Binary')} WHERE {q('Name')} = '{name}'",
                      lambda r: read_binary(r, 8 * 1024 * 1024))
        if len(values) != 1:
            raise ValueError("bootstrap binary stream missing")
        return values[0]
    if hashlib.sha256(binary(GATE_ID)).hexdigest() != GATE_SHA256:
        raise ValueError("embedded GateTool hash diverged")
    if pinned(cert_path, CERT_SHA256) not in binary("Custom_Actions_Dll"):
        raise ValueError("pinned certificate absent from compiled custom action")
    print("MRDESK_BOOTSTRAP_MSI_TABLE_OK")


def verify(msi_path, dist, version, bootstrap_cert=None):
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

    def stream(rec, limit=1024 * 1024):
        size = data_size(rec, 1)
        if not 0 < size <= limit:
            raise ValueError("Invalid MSI binary stream size")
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
        verify_upgrade_policy(rows, string, read_int, version)
        if bootstrap_cert is not None:
            verify_bootstrap(rows, string, read_int, stream, bootstrap_cert)
        print(f"MRDESK_COOPERATIVE_MSI_CONTENT_OK files={len(files)} version={version}")
    finally:
        close(db)


if __name__ == "__main__":
    if len(sys.argv) not in (4, 6) or (len(sys.argv) == 6 and sys.argv[4] != "--bootstrap-cert"):
        raise SystemExit("Expected MSI path, staging distribution, version [--bootstrap-cert DER]")
    verify(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(strict=True), sys.argv[3],
           Path(sys.argv[5]).resolve(strict=True) if len(sys.argv) == 6 else None)
