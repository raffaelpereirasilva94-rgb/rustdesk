// Standalone MRDesk worker, preflight only. Build with static CRT and
// /DEPENDENTLOADFLAG:0x800 (system directory for static DLL imports).
// No Flutter DLL, UI, service, network, marker mutation or MSI invocation.
// Future install implementation must preserve this fail-closed boundary.
#include <windows.h>
#include <msi.h>
#include <msiquery.h>
#include <shlobj.h>
#include <tlhelp32.h>
#include <winsvc.h>
#include <propidl.h>
#include <array>
#include <vector>
#include <algorithm>
#include <memory>
#include <string>
#include <cwchar>
#include <cstdio>
#include "install_state.h"
#ifdef MRDESK_WORKER_RUST_BRIDGE
#include "worker_ui.h"
#endif

extern "C" int mrdesk_validate_worker_self(const unsigned char*);
extern "C" int mrdesk_gate_open(HANDLE*, HANDLE*, HANDLE*);
extern "C" int mrdesk_gate_try_admission(HANDLE, int);
extern "C" void mrdesk_gate_unlock(HANDLE);
extern "C" int mrdesk_gate_query_participant(DWORD);

namespace {
struct Handle {
    HANDLE h = INVALID_HANDLE_VALUE;
    ~Handle() { if (h != INVALID_HANDLE_VALUE && h != nullptr) CloseHandle(h); }
};
struct Gate {
    Handle root, dir, file;
    bool held = false;
    ~Gate() { if (held) mrdesk_gate_unlock(file.h); }
};

#if defined(MRDESK_UPDATE_WORKER_HOMOLOGATION) || defined(MRDESK_WORKER_RUST_BRIDGE)
constexpr unsigned char signer[32] = {
    0x90,0x37,0xa3,0x42,0xab,0x6a,0x32,0x5b,0x61,0xce,0x69,0x7e,0x25,0x08,0xe2,0xff,
    0x49,0x33,0xf7,0x97,0x4b,0xac,0x87,0x1a,0x1d,0x39,0xe7,0x2a,0x10,0xd6,0x39,0x3c
};
constexpr wchar_t upgrade_code[] = L"{5647C299-605B-5472-8FBC-183CD4249004}";

bool elevated() {
    Handle token;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token.h)) return false;
    TOKEN_ELEVATION elevation = {};
    DWORD length = 0;
    if (!GetTokenInformation(token.h, TokenElevation, &elevation,
            sizeof(elevation), &length) || !elevation.TokenIsElevated) return false;
    SID_IDENTIFIER_AUTHORITY nt = SECURITY_NT_AUTHORITY;
    PSID sid = nullptr;
    if (!AllocateAndInitializeSid(&nt, 2, SECURITY_BUILTIN_DOMAIN_RID,
            DOMAIN_ALIAS_RID_ADMINS, 0, 0, 0, 0, 0, 0, &sid)) return false;
    BOOL member = FALSE;
    const BOOL ok = CheckTokenMembership(nullptr, sid, &member);
    FreeSid(sid);
    return ok && member;
}

using Version = std::array<unsigned, 3>;
// MSI identity uses the existing package convention x.y.z.0; commands
// accept only x.y.z. Never use the upstream executable FileVersion.
bool parse_version(const wchar_t* p, bool msi, Version& result) {
    if (!p) return false;
    for (unsigned part = 0; part < 3; ++part) {
        if (*p < L'0' || *p > L'9' ||
            (*p == L'0' && p[1] >= L'0' && p[1] <= L'9')) return false;
        unsigned n = 0;
        while (*p >= L'0' && *p <= L'9') {
            n = n * 10 + static_cast<unsigned>(*p++ - L'0');
            if (n > (part == 2 ? 65535u : 255u)) return false;
        }
        result[part] = n;
        if (part < 2 && *p++ != L'.') return false;
    }
    return (msi ? wcscmp(p, L".0") == 0 : *p == 0) &&
        result != Version{0,0,0};
}

bool machine_product(Version& installed, std::wstring& product) {
    wchar_t code[39] = {}, next[39] = {};
    // Exactly one related registered machine installation. An absent,
    // duplicate, advertised, per-user or unknown product is not accepted.
    if (MsiEnumRelatedProductsW(upgrade_code, 0, 0, code) != ERROR_SUCCESS ||
        MsiEnumRelatedProductsW(upgrade_code, 0, 1, next) != ERROR_NO_MORE_ITEMS ||
        MsiQueryProductStateW(code) != INSTALLSTATE_DEFAULT) return false;
    wchar_t version[64] = {}, name[64] = {};
    DWORD length = 64;
    if (MsiGetProductInfoExW(code, nullptr, MSIINSTALLCONTEXT_MACHINE,
            L"VersionString", version, &length) != ERROR_SUCCESS ||
        !parse_version(version, true, installed)) return false;
    length = 64;
    if (MsiGetProductInfoExW(code, nullptr, MSIINSTALLCONTEXT_MACHINE,
            L"InstalledProductName", name, &length) != ERROR_SUCCESS ||
        wcscmp(name, L"MRDesk") != 0) return false;
    product = code;
    return true;
}

#ifdef MRDESK_WORKER_RUST_BRIDGE
struct MsiHandle {
    MSIHANDLE h = 0;
    ~MsiHandle() { if (h) MsiCloseHandle(h); }
};

bool guid(const std::wstring& value) {
    if (value.size() != 38 || value.front() != L'{' || value.back() != L'}') return false;
    for (size_t i = 1; i < 37; ++i) {
        const wchar_t ch = value[i];
        if (i == 9 || i == 14 || i == 19 || i == 24) {
            if (ch != L'-') return false;
        } else if (!((ch >= L'0' && ch <= L'9') ||
            (ch >= L'a' && ch <= L'f') || (ch >= L'A' && ch <= L'F'))) return false;
    }
    return true;
}

bool record_string(MSIHANDLE record, UINT field, std::wstring& value) {
    wchar_t buffer[512] = {};
    DWORD length = static_cast<DWORD>(_countof(buffer));
    if (MsiRecordGetStringW(record, field, buffer, &length) != ERROR_SUCCESS ||
        length >= _countof(buffer)) return false;
    value.assign(buffer, length);
    return true;
}

bool property(MSIHANDLE db, const wchar_t* name, std::wstring& value) {
    // All names are internal constants, still use a parameterized query.
    MsiHandle view, args, row, extra;
    if (MsiDatabaseOpenViewW(db,
            L"SELECT `Value` FROM `Property` WHERE `Property` = ?", &view.h) != ERROR_SUCCESS)
        return false;
    args.h = MsiCreateRecord(1);
    return args.h && MsiRecordSetStringW(args.h, 1, name) == ERROR_SUCCESS &&
        MsiViewExecute(view.h, args.h) == ERROR_SUCCESS &&
        MsiViewFetch(view.h, &row.h) == ERROR_SUCCESS && record_string(row.h, 1, value) &&
        MsiViewFetch(view.h, &extra.h) == ERROR_NO_MORE_ITEMS;
}

bool embedded_media(MSIHANDLE db) {
    MsiHandle view;
    if (MsiDatabaseOpenViewW(db, L"SELECT `Cabinet` FROM `Media`", &view.h) != ERROR_SUCCESS ||
        MsiViewExecute(view.h, 0) != ERROR_SUCCESS) return false;
    unsigned count = 0;
    for (;;) {
        MsiHandle row;
        const UINT status = MsiViewFetch(view.h, &row.h);
        if (status == ERROR_NO_MORE_ITEMS) break;
        std::wstring cabinet;
        if (status != ERROR_SUCCESS || !record_string(row.h, 1, cabinet) ||
            cabinet.size() < 2 || cabinet.front() != L'#' || ++count > 64) return false;
    }
    return count != 0;
}

bool x64_compressed(MSIHANDLE db) {
    MsiHandle summary;
    if (MsiGetSummaryInformationW(db, nullptr, 0, &summary.h) != ERROR_SUCCESS) return false;
    wchar_t buffer[128] = {};
    DWORD length = static_cast<DWORD>(_countof(buffer));
    UINT type = 0;
    INT value = 0;
    // PID_TEMPLATE (7) specifies platform and language; PID_WORDCOUNT (15)
    // bit 1 describes the default compressed source image.
    if (MsiSummaryInfoGetPropertyW(summary.h, 7, &type, &value, nullptr,
        buffer, &length) != ERROR_SUCCESS || type != VT_LPSTR ||
        std::wstring(buffer).compare(0, 4, L"x64;") != 0) return false;
    length = 0;
    if (MsiSummaryInfoGetPropertyW(summary.h, 15, &type, &value, nullptr,
        nullptr, &length) != ERROR_SUCCESS || type != VT_I4 || !(value & 2)) return false;
    // Reject explicitly uncompressed files despite the compressed default.
    MsiHandle view;
    if (MsiDatabaseOpenViewW(db, L"SELECT `Attributes` FROM `File`", &view.h) != ERROR_SUCCESS ||
        MsiViewExecute(view.h, 0) != ERROR_SUCCESS) return false;
    unsigned count = 0;
    for (;;) {
        MsiHandle row;
        const UINT status = MsiViewFetch(view.h, &row.h);
        if (status == ERROR_NO_MORE_ITEMS) break;
        if (status != ERROR_SUCCESS || ++count > 100000) return false;
        const int attributes = MsiRecordGetInteger(row.h, 1);
        if (attributes != MSI_NULL_INTEGER && (attributes & 8192)) return false;
    }
    return count != 0;
}

bool same_regular_file(HANDLE a, HANDLE b) {
    BY_HANDLE_FILE_INFORMATION x = {}, y = {};
    return GetFileType(a) == FILE_TYPE_DISK && GetFileType(b) == FILE_TYPE_DISK &&
        GetFileInformationByHandle(a, &x) && GetFileInformationByHandle(b, &y) &&
        !(x.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) &&
        !(y.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) &&
        x.nNumberOfLinks == 1 && y.nNumberOfLinks == 1 &&
        x.dwVolumeSerialNumber == y.dwVolumeSerialNumber &&
        x.nFileIndexHigh == y.nFileIndexHigh && x.nFileIndexLow == y.nFileIndexLow;
}
#endif
#endif
}

#ifndef MRDESK_WORKER_RUST_BRIDGE
int wmain(int argc, wchar_t** argv) {
    // No working-directory or PATH-based DLL discovery after startup.
    // The linker restriction is required for imports before wmain.
    if (!SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32)) return 1;
#if !defined(MRDESK_UPDATE_WORKER_HOMOLOGATION) || !defined(MRDESK_WORKER_VERSION)
    (void)argc; (void)argv;
    std::wprintf(L"MRDESK_WORKER_DISABLED\n");
    return 2;
#else
    Version requested = {}, compiled = {}, installed = {};
    if (argc != 3 || wcscmp(argv[1], L"--mrdesk-update-version") != 0 ||
        !parse_version(argv[2], false, requested) ||
        !parse_version(MRDESK_WORKER_VERSION, false, compiled) ||
        requested <= compiled) {
        std::wprintf(L"MRDESK_WORKER_REQUEST_REJECTED\n");
        return 2;
    }
    if (!elevated() || mrdesk_validate_worker_self(signer) != 0) {
        std::wprintf(L"MRDESK_WORKER_IDENTITY_REJECTED\n");
        return 3;
    }
    Gate gate;
    if (mrdesk_gate_open(&gate.root.h, &gate.dir.h, &gate.file.h) != 0) {
        std::wprintf(L"MRDESK_WORKER_GATE_INVALID\n");
        return 4;
    }
    const int admission = mrdesk_gate_try_admission(gate.file.h, 1);
    if (admission != 0) {
        std::wprintf(L"MRDESK_WORKER_GATE_REJECTED=%d\n", admission);
        if (admission == 3) {
            // No raw lock or marker deletion from the ordinary install path.
            // The admission function has already released its reservation.
            const auto pending = mrdesk::pending_status(gate.root.h, gate.dir.h);
            if (pending == mrdesk::PendingStatus::present)
                std::wprintf(L"MRDESK_WORKER_RECOVERY_REQUIRED\n");
            else
                std::wprintf(L"MRDESK_WORKER_RECOVERY_STATE_UNKNOWN\n");
        }
        return 5;
    }
    gate.held = true;
    std::wstring product;
    if (!machine_product(installed, product) || installed != compiled ||
        requested <= installed) {
        std::wprintf(L"MRDESK_WORKER_INSTALLED_VERSION_REJECTED\n");
        return 6;
    }
    std::wprintf(L"MRDESK_WORKER_PRODUCT=%ls\n", product.c_str());
    std::wprintf(L"MRDESK_WORKER_PREFLIGHT_OK\n");
    // Do not return installation success. In this build a verified preflight
    // is deliberately the end of the operation, and the gate is released.
    std::wprintf(L"MRDESK_WORKER_INSTALL_NOT_IMPLEMENTED\n");
    return 20;
#endif
}

#else
// Standalone Rust worker owns all three handles and releases the exclusive
// lock only after the protected staging guard is dropped. No second lease.
extern "C" int mrdesk_validate_runtime_worker_self(const unsigned char*);
extern "C" int mrdesk_launch_worker_runtime(const wchar_t*, const unsigned char*, int);
extern "C" int mrdesk_wait_worker_origin(ULONG_PTR);

// Only the internal, already elevated diagnostic path can start the copy.
extern "C" int mrdesk_worker_handoff(const wchar_t* requested, int interactive) {
    if (!elevated() || mrdesk_validate_worker_self(signer) != 0) return 1;
    if (interactive != 0 && interactive != 1) return 1;
    return mrdesk_launch_worker_runtime(requested, signer, interactive);
}

extern "C" int mrdesk_worker_wait_origin(ULONG_PTR parent) {
    if (!elevated() || mrdesk_validate_runtime_worker_self(signer) != 0) return 1;
    return mrdesk_wait_worker_origin(parent);
}

extern "C" int mrdesk_worker_preflight(const wchar_t* requested_arg,
    const wchar_t* compiled_arg, int runtime, HANDLE* root, HANDLE* dir, HANDLE* file) {
    if (!root || !dir || !file || root == dir || root == file || dir == file) return 2;
    *root = *dir = *file = INVALID_HANDLE_VALUE;
    Version requested = {}, compiled = {}, installed = {};
    if (!parse_version(requested_arg, false, requested) ||
        !parse_version(compiled_arg, false, compiled) || requested <= compiled) return 2;
    if (!elevated() || (runtime != 0 && runtime != 1) ||
        (runtime ? mrdesk_validate_runtime_worker_self(signer) :
            mrdesk_validate_worker_self(signer)) != 0) return 3;
    Gate gate;
    if (mrdesk_gate_open(&gate.root.h, &gate.dir.h, &gate.file.h) != 0) return 4;
    const int admission = mrdesk_gate_try_admission(gate.file.h, 1);
    if (admission != 0) return admission == 3 ? 7 : 5;
    gate.held = true;
    std::wstring product;
    if (!machine_product(installed, product) || installed != compiled || requested <= installed)
        return 6;
    *root = gate.root.h; gate.root.h = INVALID_HANDLE_VALUE;
    *dir = gate.dir.h; gate.dir.h = INVALID_HANDLE_VALUE;
    *file = gate.file.h; gate.file.h = INVALID_HANDLE_VALUE;
    gate.held = false;
    return 0;
}

extern "C" int mrdesk_gate_try_lock(HANDLE, int);

// Recovery diagnostic only: authenticate the installed worker, reserve
// the raw gate, and pin the existing marker. No MSI call or marker removal.
// Raw locking is necessary here because normal admission rejects pending.
extern "C" int mrdesk_worker_observe_pending(HANDLE* root, HANDLE* dir,
    HANDLE* file, HANDLE* marker, unsigned char* output, unsigned capacity,
    unsigned* written) {
    if (!root || !dir || !file || !marker || !written ||
        root == dir || root == file || root == marker || dir == file ||
        dir == marker || file == marker) return 1;
    *root = *dir = *file = *marker = INVALID_HANDLE_VALUE;
    *written = 0;
    if (!elevated() || mrdesk_validate_worker_self(signer) != 0) return 2;
    Gate gate;
    if (mrdesk_gate_open(&gate.root.h, &gate.dir.h, &gate.file.h) != 0 ||
        mrdesk_gate_try_lock(gate.file.h, 1) != 0) return 3;
    gate.held = true;
    Handle pending;
    if (!mrdesk::read_pending(gate.root.h, gate.dir.h, output, capacity,
            written, &pending.h)) return 4;
    *root = gate.root.h; gate.root.h = INVALID_HANDLE_VALUE;
    *dir = gate.dir.h; gate.dir.h = INVALID_HANDLE_VALUE;
    *file = gate.file.h; gate.file.h = INVALID_HANDLE_VALUE;
    *marker = pending.h; pending.h = INVALID_HANDLE_VALUE;
    gate.held = false;
    return 0;
}

extern "C" int mrdesk_staging_open(HANDLE*, HANDLE*, HANDLE*);

// Recovery inspection deliberately does not require the old product to
// remain installed. The Rust caller must authenticate the exact held MSI
// before entry. Return 0 only for a matching target package; state is an
// observation, not permission to clear the pending marker.
extern "C" int mrdesk_worker_recovery_identity(HANDLE held,
    const wchar_t* old_code, const wchar_t* new_code,
    const wchar_t* old_version, const wchar_t* new_version, unsigned* state) {
    if (!state) return 1;
    *state = 0;
    Version before = {}, after = {}, package_version = {}, current = {};
    if (!elevated() || !old_code || !new_code || !guid(old_code) || !guid(new_code) ||
        _wcsicmp(old_code, new_code) == 0 ||
        !parse_version(old_version, false, before) ||
        !parse_version(new_version, false, after) || after <= before) return 1;
    Handle root, dir, file;
    if (mrdesk_staging_open(&root.h, &dir.h, &file.h) != 0 ||
        !same_regular_file(held, file.h)) return 2;
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr,
        SHGFP_TYPE_CURRENT, buffer))) return 2;
    const std::wstring path = std::wstring(buffer) + L"\\MRDesk-UpdateStaging\\MRDesk-Tecnico.msi";
    MsiHandle db;
    std::wstring name, upgrade, product, version, scope;
    if (MsiOpenDatabaseW(path.c_str(), nullptr, &db.h) != ERROR_SUCCESS ||
        !property(db.h, L"ProductName", name) || name != L"MRDesk" ||
        !property(db.h, L"UpgradeCode", upgrade) || _wcsicmp(upgrade.c_str(), upgrade_code) != 0 ||
        !property(db.h, L"ProductCode", product) || _wcsicmp(product.c_str(), new_code) != 0 ||
        !property(db.h, L"ProductVersion", version) ||
        !parse_version(version.c_str(), true, package_version) || package_version != after ||
        !property(db.h, L"ALLUSERS", scope) || scope != L"1" ||
        !x64_compressed(db.h) || !embedded_media(db.h)) return 3;
    std::wstring installed;
    if (!machine_product(current, installed)) return 0;
    if (current == after && _wcsicmp(installed.c_str(), new_code) == 0 &&
        MsiQueryProductStateW(old_code) == INSTALLSTATE_UNKNOWN) *state = 2;
    else if (current == before && _wcsicmp(installed.c_str(), old_code) == 0 &&
        MsiQueryProductStateW(new_code) == INSTALLSTATE_UNKNOWN) *state = 1;
    return 0;
}

// Read-only inspection of the exact held, previously verified staged MSI.
// Does not call custom actions, stop processes, create a marker or install.
extern "C" int mrdesk_worker_inspect_msi(HANDLE held, const wchar_t* requested_arg,
    const wchar_t* compiled_arg, wchar_t* old_code, wchar_t* new_code) {
    if (!old_code || !new_code || old_code == new_code) return 1;
    old_code[0] = new_code[0] = 0;
    Version requested = {}, compiled = {}, installed = {}, package_version = {};
    if (!elevated() || !parse_version(requested_arg, false, requested) ||
        !parse_version(compiled_arg, false, compiled) || requested <= compiled) return 1;
    std::wstring old_product;
    if (!machine_product(installed, old_product) || installed != compiled ||
        !guid(old_product)) return 2;
    Handle root, dir, file;
    if (mrdesk_staging_open(&root.h, &dir.h, &file.h) != 0 ||
        !same_regular_file(held, file.h)) return 3;
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr,
        SHGFP_TYPE_CURRENT, buffer))) return 3;
    const std::wstring path = std::wstring(buffer) + L"\\MRDesk-UpdateStaging\\MRDesk-Tecnico.msi";
    MsiHandle db;
    if (MsiOpenDatabaseW(path.c_str(), nullptr, &db.h) != ERROR_SUCCESS) return 4;
    std::wstring name, upgrade, product, version, scope;
    if (!property(db.h, L"ProductName", name) || name != L"MRDesk" ||
        !property(db.h, L"UpgradeCode", upgrade) || _wcsicmp(upgrade.c_str(), upgrade_code) != 0 ||
        !property(db.h, L"ProductCode", product) || !guid(product) ||
        _wcsicmp(product.c_str(), old_product.c_str()) == 0 ||
        MsiQueryProductStateW(product.c_str()) != INSTALLSTATE_UNKNOWN ||
        !property(db.h, L"ProductVersion", version) ||
        !parse_version(version.c_str(), true, package_version) || package_version != requested ||
        !property(db.h, L"ALLUSERS", scope) || scope != L"1" ||
        !x64_compressed(db.h) || !embedded_media(db.h)) return 5;
    // Fixed ABI: caller supplies exactly two buffers of at least 39 wchar_t.
    wcscpy_s(old_code, 39, old_product.c_str());
    wcscpy_s(new_code, 39, product.c_str());
    return 0;
}

namespace {
bool candidate_pids(std::vector<DWORD>& pids) {
    Handle snapshot;
    snapshot.h = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot.h == INVALID_HANDLE_VALUE) return false;
    PROCESSENTRY32W entry = {};
    entry.dwSize = sizeof(entry);
    if (!Process32FirstW(snapshot.h, &entry)) return false;
    do {
        if (entry.th32ProcessID == GetCurrentProcessId()) continue;
        const auto name = entry.szExeFile;
        const size_t length = wcslen(name);
        if (length > 4 && _wcsicmp(name + length - 4, L".exe") == 0 &&
            (_wcsnicmp(name, L"MRDesk", 6) == 0 || _wcsnicmp(name, L"RustDesk", 8) == 0)) {
            pids.push_back(entry.th32ProcessID);
            if (pids.size() > 16) return false;
        }
    } while (Process32NextW(snapshot.h, &entry));
    if (GetLastError() != ERROR_NO_MORE_FILES) return false;
    std::sort(pids.begin(), pids.end());
    return true;
}
}

namespace {
bool legacy_action_flags(MSIHANDLE db, unsigned& flags) {
    flags = 0;
    MsiHandle view;
    if (MsiDatabaseOpenViewW(db, L"SELECT `Action` FROM `InstallExecuteSequence`",
            &view.h) != ERROR_SUCCESS || MsiViewExecute(view.h, 0) != ERROR_SUCCESS)
        return false;
    unsigned rows = 0;
    for (;;) {
        MsiHandle row;
        const UINT status = MsiViewFetch(view.h, &row.h);
        if (status == ERROR_NO_MORE_ITEMS) break;
        std::wstring action;
        if (status != ERROR_SUCCESS || !record_string(row.h, 1, action) ||
            ++rows > 10000) return false;
        if (action == L"TerminateProcesses") flags |= 1;
        if (action == L"TerminateBrokers") flags |= 2;
        if (action == L"TryStopDeleteService") flags |= 4;
        // CreateStartService also has a legacy shell fallback that stops
        // and deletes the service. Do not accept it in the automatic path.
        if (action == L"CreateStartService") flags |= 8;
        // The controlled worker must never rely on an MSI launching the
        // desktop UI or tray while the administrative transaction is live.
        if (action == L"LaunchApp" || action == L"LaunchAppTray") flags |= 16;
    }
    return rows != 0;
}
}

// Read-only audit of known legacy MSI actions. This is not a general
// custom-action trust assessment. A zero bitmask is NOT authorization.
extern "C" int mrdesk_worker_legacy_actions(HANDLE held, unsigned* flags) {
    if (!flags || !elevated()) return 1;
    *flags = 0;
    Handle root, dir, file;
    if (mrdesk_staging_open(&root.h, &dir.h, &file.h) != 0 ||
        !same_regular_file(held, file.h)) return 2;
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr,
        SHGFP_TYPE_CURRENT, buffer))) return 2;
    const std::wstring path = std::wstring(buffer) + L"\\MRDesk-UpdateStaging\\MRDesk-Tecnico.msi";
    MsiHandle db;
    if (MsiOpenDatabaseW(path.c_str(), nullptr, &db.h) != ERROR_SUCCESS ||
        !legacy_action_flags(db.h, *flags)) return 3;
    return 0;
}

// Read only the exact catalog stream from the already authenticated MSI.
// Caller holds the verified stage and gate throughout. No extraction to disk,
// custom action, installation or untrusted external catalog.
extern "C" int mrdesk_worker_payload_catalog(HANDLE held, unsigned char* output,
    unsigned capacity, unsigned* written) {
    if (!output || !written || !capacity || capacity > 1024u * 1024u || !elevated())
        return 1;
    *written = 0;
    Handle root, dir, file;
    if (mrdesk_staging_open(&root.h, &dir.h, &file.h) != 0 ||
        !same_regular_file(held, file.h)) return 2;
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr,
        SHGFP_TYPE_CURRENT, buffer))) return 2;
    const std::wstring path = std::wstring(buffer) + L"\\MRDesk-UpdateStaging\\MRDesk-Tecnico.msi";
    MsiHandle db, view, row, extra;
    if (MsiOpenDatabaseW(path.c_str(), nullptr, &db.h) != ERROR_SUCCESS ||
        MsiDatabaseOpenViewW(db.h,
            L"SELECT `Data` FROM `Binary` WHERE `Name` = 'MRDeskPayloadCatalog'",
            &view.h) != ERROR_SUCCESS || MsiViewExecute(view.h, 0) != ERROR_SUCCESS ||
        MsiViewFetch(view.h, &row.h) != ERROR_SUCCESS) return 3;
    DWORD size = MsiRecordDataSize(row.h, 1);
    if (!size || size > capacity) return 4;
    DWORD count = size;
    if (MsiRecordReadStream(row.h, 1, reinterpret_cast<char*>(output), &count) != ERROR_SUCCESS ||
        count != size || MsiViewFetch(view.h, &extra.h) != ERROR_NO_MORE_ITEMS) return 4;
    *written = count;
    return 0;
}

extern "C" int mrdesk_open_cached_package(const wchar_t*, HANDLE*, HANDLE*, HANDLE*);

// Inspect the *old* MSI registered by Windows Installer. MajorUpgrade can
// execute that package's uninstall sequence even when the new MSI is safe.
// No transform, recache, replacement, uninstall, repair or install occurs.
extern "C" int mrdesk_worker_cached_actions(const wchar_t* compiled_arg, unsigned* flags) {
    if (!flags || !elevated()) return 1;
    *flags = 0;
    Version compiled = {}, installed = {}, cached_version = {};
    std::wstring product;
    if (!parse_version(compiled_arg, false, compiled) ||
        !machine_product(installed, product) || installed != compiled || !guid(product))
        return 2;
    wchar_t local[MAX_PATH] = {};
    DWORD length = MAX_PATH;
    if (MsiGetProductInfoExW(product.c_str(), nullptr, MSIINSTALLCONTEXT_MACHINE,
            L"LocalPackage", local, &length) != ERROR_SUCCESS || !length || length >= MAX_PATH)
        return 2;
    Handle windows, dir, file;
    if (mrdesk_open_cached_package(local, &windows.h, &dir.h, &file.h) != 0) return 3;
    MsiHandle db;
    std::wstring name, code, upgrade, version;
    if (MsiOpenDatabaseW(local, nullptr, &db.h) != ERROR_SUCCESS ||
        !property(db.h, L"ProductName", name) || name != L"MRDesk" ||
        !property(db.h, L"ProductCode", code) || _wcsicmp(code.c_str(), product.c_str()) != 0 ||
        !property(db.h, L"UpgradeCode", upgrade) || _wcsicmp(upgrade.c_str(), upgrade_code) != 0 ||
        !property(db.h, L"ProductVersion", version) ||
        !parse_version(version.c_str(), true, cached_version) || cached_version != installed ||
        !legacy_action_flags(db.h, *flags)) return 4;
    // Repeat registration and identity observation with both cache guards live.
    Version current = {};
    std::wstring current_product;
    wchar_t current_local[MAX_PATH] = {};
    length = MAX_PATH;
    Handle current_windows, current_dir, current_file;
    if (!machine_product(current, current_product) || current != installed ||
        _wcsicmp(current_product.c_str(), product.c_str()) != 0 ||
        MsiGetProductInfoExW(product.c_str(), nullptr, MSIINSTALLCONTEXT_MACHINE,
            L"LocalPackage", current_local, &length) != ERROR_SUCCESS ||
        !length || length >= MAX_PATH || _wcsicmp(current_local, local) != 0 ||
        mrdesk_open_cached_package(current_local, &current_windows.h, &current_dir.h,
            &current_file.h) != 0 || !same_regular_file(file.h, current_file.h)) return 5;
    return 0;
}

// Conservative compatibility observation under the caller's exclusive gate.
// Never terminates a process. A matching path is not enough: each candidate
// must respond to the existing PID-bound Gate V3 protocol. A changing or
// incomplete inventory fails closed. Not a shutdown or installation permit.
extern "C" int mrdesk_worker_processes(unsigned* count) {
    if (!count || !elevated()) return 1;
    *count = 0;
    wchar_t root[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_PROGRAM_FILES, nullptr,
            SHGFP_TYPE_CURRENT, root))) return 1;
    const std::wstring installed = std::wstring(root) + L"\\MRDesk\\MRDesk.exe";
    std::vector<DWORD> initial, final;
    if (!candidate_pids(initial)) return 1;
    *count = static_cast<unsigned>(initial.size());
    std::vector<std::unique_ptr<Handle>> pinned;
    for (const DWORD pid : initial) {
        auto process = std::make_unique<Handle>();
        process->h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
        if (!process->h || WaitForSingleObject(process->h, 0) != WAIT_TIMEOUT) return 1;
        wchar_t image[32768] = {};
        DWORD length = static_cast<DWORD>(_countof(image));
        if (!QueryFullProcessImageNameW(process->h, 0, image, &length) ||
            !length || length >= _countof(image)) return 1;
        if (_wcsicmp(image, installed.c_str()) != 0) return 2;
        if (mrdesk_gate_query_participant(pid) != 0) return 3;
        pinned.push_back(std::move(process));
    }
    if (!candidate_pids(final) || initial != final) return 1;
    for (const auto& process : pinned)
        if (WaitForSingleObject(process->h, 0) != WAIT_TIMEOUT) return 1;
    return 0;
}

namespace {
struct ServiceHandle {
    SC_HANDLE h = nullptr;
    ~ServiceHandle() { if (h) CloseServiceHandle(h); }
};

bool service_status(SC_HANDLE service, SERVICE_STATUS_PROCESS& status) {
    DWORD needed = 0;
    return QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO,
        reinterpret_cast<BYTE*>(&status), sizeof(status), &needed) != FALSE;
}

bool expected_service(SC_HANDLE service, std::wstring& image) {
    wchar_t root[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_PROGRAM_FILES, nullptr,
            SHGFP_TYPE_CURRENT, root))) return false;
    image = std::wstring(root) + L"\\MRDesk\\MRDesk.exe";
    const std::wstring command = L"\"" + image + L"\" --service";
    DWORD needed = 0;
    if (QueryServiceConfigW(service, nullptr, 0, &needed) ||
        GetLastError() != ERROR_INSUFFICIENT_BUFFER ||
        needed < sizeof(QUERY_SERVICE_CONFIGW) || needed > 65536) return false;
    std::vector<unsigned char> bytes(needed);
    auto* config = reinterpret_cast<QUERY_SERVICE_CONFIGW*>(bytes.data());
    if (!QueryServiceConfigW(service, config, needed, &needed) ||
        config->dwServiceType != SERVICE_WIN32_OWN_PROCESS ||
        config->dwStartType != SERVICE_AUTO_START ||
        !config->lpBinaryPathName || !config->lpServiceStartName ||
        _wcsicmp(config->lpBinaryPathName, command.c_str()) != 0 ||
        _wcsicmp(config->lpServiceStartName, L"LocalSystem") != 0) return false;
    return true;
}

bool running_service_participant(const SERVICE_STATUS_PROCESS& status,
                                 const std::wstring& image, Handle& process) {
    if (status.dwCurrentState != SERVICE_RUNNING || !status.dwProcessId ||
        !(status.dwControlsAccepted & SERVICE_ACCEPT_STOP)) return false;
    process.h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION,
        FALSE, status.dwProcessId);
    if (!process.h || WaitForSingleObject(process.h, 0) != WAIT_TIMEOUT) return false;
    wchar_t path[32768] = {};
    DWORD size = static_cast<DWORD>(_countof(path));
    return QueryFullProcessImageNameW(process.h, 0, path, &size) &&
        size && size < _countof(path) &&
        _wcsicmp(path, image.c_str()) == 0 &&
        mrdesk_gate_query_participant(status.dwProcessId) == 0 &&
        WaitForSingleObject(process.h, 0) == WAIT_TIMEOUT;
}
}

// Read-only service observation. The running automatic LocalSystem service
// must identify itself as the installed image and a Gate V3 participant.
// Unknown, paused, pending, altered or absent service states are rejected.
extern "C" int mrdesk_worker_service_ready() {
    if (!elevated()) return 1;
    ServiceHandle scm, svc;
    scm.h = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm.h) return 1;
    svc.h = OpenServiceW(scm.h, L"MRDesk", SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS);
    if (!svc.h) return 1;
    std::wstring image;
    SERVICE_STATUS_PROCESS before = {}, after = {};
    Handle process;
    if (!expected_service(svc.h, image) || !service_status(svc.h, before)) return 2;
    if (!running_service_participant(before, image, process) ||
        !service_status(svc.h, after) || after.dwCurrentState != SERVICE_RUNNING ||
        after.dwProcessId != before.dwProcessId ||
        WaitForSingleObject(process.h, 0) != WAIT_TIMEOUT) return 3;
    return 0;
}

// Read-only Windows Installer observation. Not a global MSI reservation.
// Never stop msiserver or terminate msiexec. Check again immediately before
// a future transaction, and treat ERROR_INSTALL_ALREADY_RUNNING as failure.
extern "C" int mrdesk_worker_installer_idle() {
    if (!elevated()) return 1;
    ServiceHandle scm, svc;
    scm.h = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm.h) return 1;
    svc.h = OpenServiceW(scm.h, L"msiserver", SERVICE_QUERY_STATUS);
    SERVICE_STATUS_PROCESS status = {};
    if (!svc.h || !service_status(svc.h, status)) return 1;
    if (status.dwCurrentState != SERVICE_STOPPED) return 2;
    Handle snapshot;
    snapshot.h = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot.h == INVALID_HANDLE_VALUE) return 1;
    PROCESSENTRY32W entry = {};
    entry.dwSize = sizeof(entry);
    if (!Process32FirstW(snapshot.h, &entry)) return 1;
    do {
        if (_wcsicmp(entry.szExeFile, L"msiexec.exe") == 0) return 2;
    } while (Process32NextW(snapshot.h, &entry));
    if (GetLastError() != ERROR_NO_MORE_FILES ||
        !service_status(svc.h, status)) return 1;
    return status.dwCurrentState == SERVICE_STOPPED ? 0 : 2;
}

// Internal transaction helper, deliberately not callable from Rust/CLI yet.
// Requires the live durable marker and the caller's exclusive Gate lease.
// The final transaction must retain the same lease and marker on every error.
// Do not use an automatic restart on failure: installer/product state may
// be unknown. Recovery must establish the installed identity first.
namespace {
[[maybe_unused]] bool stop_service_cooperatively(const mrdesk::InstallPending& pending) {
    if (!elevated() || !pending.durable() || mrdesk_worker_installer_idle() != 0)
        return false;
    unsigned candidates = 0;
    if (mrdesk_worker_processes(&candidates) != 0) return false;
    ServiceHandle scm, svc;
    scm.h = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm.h) return false;
    svc.h = OpenServiceW(scm.h, L"MRDesk",
        SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS | SERVICE_STOP);
    if (!svc.h) return false;
    std::wstring image;
    SERVICE_STATUS_PROCESS before = {}, current = {};
    Handle process;
    if (!expected_service(svc.h, image) || !service_status(svc.h, before) ||
        !running_service_participant(before, image, process) ||
        !service_status(svc.h, current) ||
        current.dwCurrentState != SERVICE_RUNNING ||
        current.dwProcessId != before.dwProcessId ||
        !pending.durable() || WaitForSingleObject(process.h, 0) != WAIT_TIMEOUT)
        return false;

    SERVICE_STATUS response = {};
    if (!ControlService(svc.h, SERVICE_CONTROL_STOP, &response)) return false;
    const ULONGLONG start = GetTickCount64();
    while (GetTickCount64() - start < 30000ULL) {
        if (!service_status(svc.h, current)) return false;
        if (current.dwCurrentState == SERVICE_STOPPED &&
            WaitForSingleObject(process.h, 0) == WAIT_OBJECT_0) break;
        if (current.dwCurrentState != SERVICE_STOP_PENDING &&
            current.dwCurrentState != SERVICE_STOPPED) return false;
        Sleep(200);
    }
    if (!service_status(svc.h, current) ||
        current.dwCurrentState != SERVICE_STOPPED ||
        WaitForSingleObject(process.h, 0) != WAIT_OBJECT_0) return false;

    // Existing service stop requests the server to close normally.
    // UI/tray processes must also exit cooperatively, never be killed.
    // RuntimeBroker_rustdesk.exe is an additional legacy MSI kill target.
    // Its absence is checked separately from the Gate participant inventory.
    const ULONGLONG drain = GetTickCount64();
    while (GetTickCount64() - drain < 15000ULL) {
        std::vector<DWORD> left;
        if (!candidate_pids(left)) return false;
        if (left.empty()) {
            Handle snapshot;
            snapshot.h = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if (snapshot.h == INVALID_HANDLE_VALUE) return false;
            PROCESSENTRY32W entry = {};
            entry.dwSize = sizeof(entry);
            if (!Process32FirstW(snapshot.h, &entry)) return false;
            do {
                if (_wcsicmp(entry.szExeFile, L"RuntimeBroker_rustdesk.exe") == 0)
                    return false;
            } while (Process32NextW(snapshot.h, &entry));
            if (GetLastError() != ERROR_NO_MORE_FILES) return false;
            return pending.durable() && service_status(svc.h, current) &&
                current.dwCurrentState == SERVICE_STOPPED &&
                mrdesk_worker_installer_idle() == 0;
        }
        Sleep(200);
    }
    // Keep the marker. Do not force termination, delete or restart services.
    return false;
}
}


namespace {
// No public entry point. This is the transaction body for later integration
// with the signed Rust manifest. Until the post-install identity/recovery
// contract is finished, no caller is allowed to activate this function.
enum class TransactionResult : int {
    refused_before_marker = 1,
    pending_recovery = 2,
    installer_completed_pending_verification = 3,
    product_and_service_confirmed_pending_integrity = 4,
    completed = 0
};

using VerifyInstalled = int (*)(void* context);

// Same isolated Windows VM boundary already used in Block 1.
// The ordinary diagnostic path has no invocation of this bridge.
bool transaction_lab_machine() {
    wchar_t machine[MAX_COMPUTERNAME_LENGTH + 1] = {};
    DWORD count = MAX_COMPUTERNAME_LENGTH + 1;
    return GetComputerNameW(machine, &count) &&
        _wcsicmp(machine, L"DESKTOP-2LPU914") == 0;
}

// Refuse to start a transaction while any named candidate runs with a
// non-System token. This is a conservative desktop/tray preflight, not
// proof of the role of a System process. The existing service stop and
// full process drain remain mandatory before MSI. Never close a process.
bool desktop_candidates_closed() {
    unsigned count = 0;
    if (mrdesk_worker_processes(&count) != 0) return false;
    std::vector<DWORD> initial, final;
    if (!candidate_pids(initial) || initial.size() != count) return false;
    std::vector<std::unique_ptr<Handle>> pinned;
    for (const DWORD pid : initial) {
        auto process = std::make_unique<Handle>();
        process->h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
        if (!process->h || WaitForSingleObject(process->h, 0) != WAIT_TIMEOUT) return false;
        Handle token;
        if (!OpenProcessToken(process->h, TOKEN_QUERY, &token.h)) return false;
        DWORD needed = 0;
        if (GetTokenInformation(token.h, TokenUser, nullptr, 0, &needed) ||
            GetLastError() != ERROR_INSUFFICIENT_BUFFER || !needed || needed > 65536)
            return false;
        std::vector<unsigned char> bytes(needed);
        if (!GetTokenInformation(token.h, TokenUser, bytes.data(), needed, &needed))
            return false;
        const auto* user = reinterpret_cast<const TOKEN_USER*>(bytes.data());
        if (!user->User.Sid || !IsValidSid(user->User.Sid) ||
            !IsWellKnownSid(user->User.Sid, WinLocalSystemSid)) return false;
        if (mrdesk_gate_query_participant(pid) != 0) return false;
        pinned.push_back(std::move(process));
    }
    if (!candidate_pids(final) || final != initial) return false;
    for (const auto& process : pinned)
        if (WaitForSingleObject(process->h, 0) != WAIT_TIMEOUT) return false;
    return true;
}

bool stopped_and_drained() {
    ServiceHandle scm, svc;
    scm.h = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm.h) return false;
    svc.h = OpenServiceW(scm.h, L"MRDesk", SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS);
    std::wstring image;
    SERVICE_STATUS_PROCESS status = {};
    if (!svc.h || !expected_service(svc.h, image) ||
        !service_status(svc.h, status) || status.dwCurrentState != SERVICE_STOPPED)
        return false;
    std::vector<DWORD> candidates;
    if (!candidate_pids(candidates) || !candidates.empty()) return false;
    Handle snapshot;
    snapshot.h = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot.h == INVALID_HANDLE_VALUE) return false;
    PROCESSENTRY32W entry = {};
    entry.dwSize = sizeof(entry);
    if (!Process32FirstW(snapshot.h, &entry)) return false;
    do {
        if (_wcsicmp(entry.szExeFile, L"RuntimeBroker_rustdesk.exe") == 0)
            return false;
    } while (Process32NextW(snapshot.h, &entry));
    return GetLastError() == ERROR_NO_MORE_FILES;
}

// Read-only post-install checks. The old product must be gone, the new
// product must be the only related machine registration, its cached MSI
// must have the expected identity, and its service must participate in
// the same Gate V3. These observations do NOT prove the installed bytes
// match the signed release and are never enough to remove the marker.
bool installed_registration_matches(const mrdesk::InstallRecord& record) {
    Version expected = {}, current = {};
    std::wstring product;
    return parse_version(record.new_version.c_str(), false, expected) &&
        guid(record.old_product) && guid(record.new_product) &&
        MsiQueryProductStateW(record.old_product.c_str()) == INSTALLSTATE_UNKNOWN &&
        machine_product(current, product) && current == expected &&
        _wcsicmp(product.c_str(), record.new_product.c_str()) == 0;
}

bool verify_completed_registration(const mrdesk::InstallRecord& record,
    const mrdesk::InstallPending& pending, HANDLE held_stage) {
    if (!pending.durable() || !installed_registration_matches(record)) return false;
    unsigned flags = 0;
    if (mrdesk_worker_cached_actions(record.new_version.c_str(), &flags) != 0 ||
        flags) return false;

    // A native ServiceControl start can return before the participant
    // thread is available. Observe for a bounded interval; never force
    // a service restart or start an unverified replacement executable.
    const ULONGLONG start = GetTickCount64();
    bool ready = false;
    do {
        if (mrdesk_worker_service_ready() == 0) { ready = true; break; }
        Sleep(200);
    } while (GetTickCount64() - start < 30000ULL);
    if (!ready) return false;

    Handle root, dir, file;
    LARGE_INTEGER size = {};
    unsigned candidates = 0;
    return mrdesk_staging_open(&root.h, &dir.h, &file.h) == 0 &&
        same_regular_file(held_stage, file.h) &&
        GetFileSizeEx(file.h, &size) && size.QuadPart > 0 &&
        static_cast<unsigned long long>(size.QuadPart) == record.size &&
        mrdesk_worker_processes(&candidates) == 0 &&
        installed_registration_matches(record) &&
        pending.durable();
}

// Only for the live transaction after MsiInstallProductW returned success
// and the signed installed payload was verified. Never use this observation
// for preflight, recovery, or starting another installation.
int post_install_ready() {
    const int strict = mrdesk_worker_installer_idle();
    if (strict != 2) return strict;

    // A resident installer service can accept STOP without being stopped.
    // Observe only; never send a service control or terminate a process.
    ServiceHandle scm, svc;
    scm.h = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm.h) return 2;
    svc.h = OpenServiceW(scm.h, L"msiserver", SERVICE_QUERY_STATUS);
    SERVICE_STATUS_PROCESS before = {}, after = {};
    // SERVICE_ACCEPT_SHUTDOWN indicates the installer service is running,
    // not that this already successful MsiInstallProductW call is pending.
    // In this post-success path only, retain all other resident checks.
    // This observation does not authorize a new MSI or prove global idleness.
    if (!svc.h || !service_status(svc.h, before) ||
        before.dwCurrentState != SERVICE_RUNNING ||
        before.dwServiceType != SERVICE_WIN32_OWN_PROCESS ||
        !(before.dwControlsAccepted & SERVICE_ACCEPT_STOP) || !before.dwProcessId)
        return 2;

    Handle process, token;
    process.h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE,
        FALSE, before.dwProcessId);
    DWORD session = 0, length = 0;
    wchar_t system[MAX_PATH] = {}, image[32768] = {};
    const UINT n = GetSystemDirectoryW(system, _countof(system));
    if (!process.h || !n || n >= _countof(system) ||
        !ProcessIdToSessionId(before.dwProcessId, &session) || session != 0 ||
        WaitForSingleObject(process.h, 0) != WAIT_TIMEOUT ||
        !OpenProcessToken(process.h, TOKEN_QUERY, &token.h)) return 2;
    length = _countof(image);
    if (!QueryFullProcessImageNameW(process.h, 0, image, &length) ||
        _wcsicmp(image, (std::wstring(system) + L"\\msiexec.exe").c_str()) != 0)
        return 2;
    alignas(TOKEN_USER) BYTE user[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE] = {};
    if (!GetTokenInformation(token.h, TokenUser, user, sizeof(user), &length) ||
        !IsWellKnownSid(reinterpret_cast<TOKEN_USER*>(user)->User.Sid, WinLocalSystemSid))
        return 2;

    Handle snapshot;
    snapshot.h = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    PROCESSENTRY32W entry = {};
    entry.dwSize = sizeof(entry);
    if (snapshot.h == INVALID_HANDLE_VALUE || !Process32FirstW(snapshot.h, &entry))
        return 2;
    bool seen = false;
    do {
        if (_wcsicmp(entry.szExeFile, L"msiexec.exe") != 0) continue;
        if (entry.th32ProcessID != before.dwProcessId || seen) return 2;
        seen = true;
    } while (Process32NextW(snapshot.h, &entry));
    if (GetLastError() != ERROR_NO_MORE_FILES || !seen) return 2;

    // The mutex covers only execution sequences, not all MSI activity.
    // Treat even an existing unowned mutex or an uncertain query as a veto.
    // Do not acquire, create, or modify Windows Installer synchronization.
    for (const auto* name : {L"Global\\_MSIExecute", L"_MSIExecute"}) {
        Handle mutex;
        mutex.h = OpenMutexW(SYNCHRONIZE, FALSE, name);
        if (mutex.h || GetLastError() != ERROR_FILE_NOT_FOUND) return 2;
    }
    // This is not a global reservation. Require consistent observations.
    if (!service_status(svc.h, after) ||
        after.dwCurrentState != SERVICE_RUNNING ||
        after.dwServiceType != before.dwServiceType ||
        after.dwProcessId != before.dwProcessId ||
        after.dwControlsAccepted != before.dwControlsAccepted ||
        WaitForSingleObject(process.h, 0) != WAIT_TIMEOUT) return 2;
    return 0;
}

// The caller must retain its live exclusive Gate, exact verified stage
// handle and signed manifest throughout this function. The digest must have
// been recomputed against that held handle by Rust immediately before entry.
// No path, options or arbitrary MSI properties cross the external CLI.
[[maybe_unused]] TransactionResult execute_prepared_transaction(
    HANDLE gate_root, HANDLE gate_dir, HANDLE held_stage,
    const mrdesk::InstallRecord& record, UINT& installer_result,
    VerifyInstalled verify_installed, void* context) {
    installer_result = ERROR_INSTALL_FAILURE;
    if (!transaction_lab_machine() || !verify_installed || !context ||
        !elevated() || mrdesk_validate_runtime_worker_self(signer) != 0 ||
        mrdesk_worker_installer_idle() != 0 || mrdesk_worker_service_ready() != 0)
        return TransactionResult::refused_before_marker;

    wchar_t old_code[39] = {}, new_code[39] = {};
    unsigned old_flags = 0, new_flags = 0, candidates = 0;
    if (mrdesk_worker_inspect_msi(held_stage, record.new_version.c_str(),
            record.old_version.c_str(), old_code, new_code) != 0 ||
        _wcsicmp(old_code, record.old_product.c_str()) != 0 ||
        _wcsicmp(new_code, record.new_product.c_str()) != 0 ||
        mrdesk_worker_cached_actions(record.old_version.c_str(), &old_flags) != 0 ||
        old_flags || mrdesk_worker_legacy_actions(held_stage, &new_flags) != 0 ||
        new_flags || mrdesk_worker_processes(&candidates) != 0)
        return TransactionResult::refused_before_marker;

    Handle root, dir, file;
    LARGE_INTEGER size = {};
    if (mrdesk_staging_open(&root.h, &dir.h, &file.h) != 0 ||
        !same_regular_file(held_stage, file.h) || !GetFileSizeEx(file.h, &size) ||
        size.QuadPart <= 0 || static_cast<unsigned long long>(size.QuadPart) != record.size)
        return TransactionResult::refused_before_marker;
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr,
            SHGFP_TYPE_CURRENT, buffer))) return TransactionResult::refused_before_marker;
    const std::wstring path = std::wstring(buffer) + L"\\MRDesk-UpdateStaging\\MRDesk-Tecnico.msi";

    if (!desktop_candidates_closed()) return TransactionResult::refused_before_marker;

    mrdesk::InstallPending pending;
    // On any create/flush error a partial marker might exist. Do not clear it.
    if (!pending.create(gate_root, gate_dir, record) || !pending.durable())
        return TransactionResult::pending_recovery;
    if (!stop_service_cooperatively(pending) || !pending.durable() ||
        !stopped_and_drained() || mrdesk_worker_installer_idle() != 0)
        return TransactionResult::pending_recovery;
    Handle check_root, check_dir, check_file;
    if (mrdesk_staging_open(&check_root.h, &check_dir.h, &check_file.h) != 0 ||
        !same_regular_file(held_stage, check_file.h) ||
        mrdesk_worker_inspect_msi(held_stage, record.new_version.c_str(),
            record.old_version.c_str(), old_code, new_code) != 0 ||
        _wcsicmp(old_code, record.old_product.c_str()) != 0 ||
        _wcsicmp(new_code, record.new_product.c_str()) != 0 ||
        mrdesk_worker_cached_actions(record.old_version.c_str(), &old_flags) != 0 ||
        old_flags || !pending.durable() || !stopped_and_drained() ||
        mrdesk_worker_installer_idle() != 0)
        return TransactionResult::pending_recovery;

    // Same API as the homologated laboratory installation. No automatic
    // reboot, retry, downgrade, or arbitrary command-line properties.
    mrdesk_worker_ui_phase(MRDESK_UI_INSTALL);
    const INSTALLUILEVEL previous = MsiSetInternalUI(INSTALLUILEVEL_NONE, nullptr);
    const ULONGLONG msi_start = GetTickCount64();
    installer_result = MsiInstallProductW(path.c_str(), L"REBOOT=ReallySuppress");
    std::fprintf(stderr, "MRDESK_WORKER_TIMING_MSI_MS=%llu\n",
        static_cast<unsigned long long>(GetTickCount64() - msi_start));
    mrdesk_worker_ui_metric(6, GetTickCount64() - msi_start);
    MsiSetInternalUI(previous, nullptr);
    mrdesk_worker_ui_metric(13, installer_result);
    if (installer_result != ERROR_SUCCESS)
        return TransactionResult::pending_recovery;
    mrdesk_worker_ui_phase(MRDESK_UI_VERIFY);
    const ULONGLONG initial_registration_start = GetTickCount64();
    if (!verify_completed_registration(record, pending, held_stage)) {
        std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_REJECTED=initial_registration\n");
        return TransactionResult::installer_completed_pending_verification;
    }
    std::fprintf(stderr, "MRDESK_WORKER_TIMING_INITIAL_REGISTRATION_MS=%llu\n",
        static_cast<unsigned long long>(GetTickCount64() - initial_registration_start));
    mrdesk_worker_ui_metric(7, GetTickCount64() - initial_registration_start);
    // The Rust verifier authenticates the held stage, compares its embedded
    // catalog to the installed tree, and retains read guards in context.
    // The temporary worker is still the old signed image; do NOT compare
    // it with the newly installed worker after MSI replacement.
    const ULONGLONG payload_start = GetTickCount64();
    if (verify_installed(context) != 0) {
        std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_REJECTED=payload_integrity\n");
        return TransactionResult::product_and_service_confirmed_pending_integrity;
    }

    std::fprintf(stderr, "MRDESK_WORKER_TIMING_PAYLOAD_MS=%llu\n",
        static_cast<unsigned long long>(GetTickCount64() - payload_start));
    mrdesk_worker_ui_metric(8, GetTickCount64() - payload_start);

    // The live MSI returned success and the signed payload matched. Allow
    // a conservatively observed resident service; otherwise retain the
    // original natural-shutdown wait. Keep every transaction guard.
    constexpr ULONGLONG installer_wait_ms = 600000ULL;
    const ULONGLONG wait_start = GetTickCount64();
    bool waiting = false;
    for (;;) {
        if (!pending.durable()) {
            std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_REJECTED=pending_marker\n");
            return TransactionResult::product_and_service_confirmed_pending_integrity;
        }
        const int idle = post_install_ready();
        if (idle == 0) break;
        if (idle != 2) {
            std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_REJECTED=installer_observation_%d\n", idle);
            return TransactionResult::product_and_service_confirmed_pending_integrity;
        }
        if (GetTickCount64() - wait_start >= installer_wait_ms) {
            std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_REJECTED=installer_idle_timeout\n");
            return TransactionResult::product_and_service_confirmed_pending_integrity;
        }
        if (!waiting) {
            std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_WAITING_FOR_INSTALLER_IDLE\n");
            waiting = true;
        }
        Sleep(1000);
    }
    std::fprintf(stderr, "MRDESK_WORKER_TIMING_INSTALLER_IDLE_WAIT_MS=%llu\n",
        static_cast<unsigned long long>(GetTickCount64() - wait_start));
    mrdesk_worker_ui_metric(9, GetTickCount64() - wait_start);
    std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_INSTALLER_POSTCHECK_CONFIRMED\n");
    if (!pending.durable()) {
        std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_REJECTED=pending_marker\n");
        return TransactionResult::product_and_service_confirmed_pending_integrity;
    }
    const ULONGLONG final_registration_start = GetTickCount64();
    if (!verify_completed_registration(record, pending, held_stage)) {
        std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_REJECTED=final_registration\n");
        return TransactionResult::product_and_service_confirmed_pending_integrity;
    }
    std::fprintf(stderr, "MRDESK_WORKER_TIMING_FINAL_REGISTRATION_MS=%llu\n",
        static_cast<unsigned long long>(GetTickCount64() - final_registration_start));
    mrdesk_worker_ui_metric(10, GetTickCount64() - final_registration_start);
    // The read-only observation is not a global MSI reservation. Recheck
    // immediately before finalization; a new busy/unknown state fails closed.
    const int final_idle = post_install_ready();
    if (final_idle != 0 || !pending.durable()) {
        std::fprintf(stderr, "MRDESK_WORKER_POSTCHECK_REJECTED=final_installer_or_marker_%d\n", final_idle);
        return TransactionResult::product_and_service_confirmed_pending_integrity;
    }

    // Release only the marker that this live transaction created, after
    // all observations have passed. The Rust caller retains its tree and
    // stage guards, and the original exclusive Gate until cleanup.
    return pending.complete_live_success()
        ? TransactionResult::completed
        : TransactionResult::pending_recovery;
}
}

// Native machine restriction is checked again inside both mutation bridges.
extern "C" int mrdesk_worker_transaction_lab() {
    return transaction_lab_machine() ? 1 : 0;
}

// Cooperative closure runs only inside the authenticated runtime after
// the Rust caller acquires its exclusive admission lease. Never terminate
// processes or stop the service here. A timeout leaves MSI untouched.
#pragma comment(lib, "User32.lib")
extern "C" int mrdesk_gate_create_close_request(HANDLE*);
extern "C" int mrdesk_worker_request_desktop_close() {
    if (!transaction_lab_machine() || !elevated() ||
        mrdesk_validate_runtime_worker_self(signer) != 0) return 1;
    if (desktop_candidates_closed()) return 0;
    unsigned count = 0;
    if (mrdesk_worker_processes(&count) != 0) return 1;
    Handle event;
    if (mrdesk_gate_create_close_request(&event.h) != 0) return 1;
    struct ResetRequest {
        HANDLE h;
        ~ResetRequest() { ResetEvent(h); }
    } reset{event.h};
    const ULONGLONG start = GetTickCount64();
    do {
        if (desktop_candidates_closed()) {
            std::fprintf(stderr, "MRDESK_WORKER_COOPERATIVE_DESKTOP_CLOSED\n");
            return 0;
        }
        Sleep(200);
    } while (GetTickCount64() - start < 30000ULL);
    std::fprintf(stderr, "MRDESK_WORKER_COOPERATIVE_CLOSE_TIMEOUT\n");
    return 1;
}

extern "C" int mrdesk_worker_desktop_closed() {
    return transaction_lab_machine() && elevated() &&
        mrdesk_validate_runtime_worker_self(signer) == 0 &&
        desktop_candidates_closed() ? 0 : 1;
}

// Independent final feedback from the runtime, AFTER run() releases the
// Gate and file guards. No user-controlled strings or success on handoff.
extern "C" void mrdesk_worker_show_ui_result(int status) {
    if (!transaction_lab_machine() || !elevated()) return;
    const wchar_t* message = status == 0
        ? L"Atualiza\u00e7\u00e3o confirmada. MRDesk reaberto."
        : status == 4
        ? L"Instala\u00e7\u00e3o validada. Reabertura n\u00e3o confirmada. Abra o MRDesk pelo menu Iniciar."
        : status == 3
        ? L"Instala\u00e7\u00e3o validada, mas a limpeza requer revis\u00e3o."
        : status == 2
        ? L"Atualiza\u00e7\u00e3o cancelada antes da instala\u00e7\u00e3o."
        : L"Atualiza\u00e7\u00e3o n\u00e3o confirmada. Verifique o estado do MRDesk "
          L"antes de tentar novamente. Se necess\u00e1rio, solicite suporte.";
    MessageBoxW(nullptr, message, L"MRDesk - Atualiza\u00e7\u00e3o",
        MB_OK | MB_SETFOREGROUND | (status == 0 ? MB_ICONINFORMATION : MB_ICONWARNING));
}

// Internal laboratory bridge. No arbitrary paths or MSI properties.
// The Rust caller must own the exclusive admission lease and verified
// manifest/stage throughout. The callback is synchronous and never retained.
extern "C" int mrdesk_worker_execute_transaction(HANDLE gate_root, HANDLE gate_dir,
    HANDLE held_stage, const wchar_t* old_product, const wchar_t* new_product,
    const wchar_t* old_version, const wchar_t* new_version, unsigned long long size,
    const unsigned char* hash, VerifyInstalled verify_installed, void* context,
    unsigned* installer_result) {
    if (!installer_result) return 1;
    *installer_result = ERROR_INSTALL_FAILURE;
    if (!old_product || !new_product || !old_version || !new_version || !hash ||
        !transaction_lab_machine() || !elevated()) return 1;
    mrdesk::InstallRecord record;
    record.old_product = old_product;
    record.new_product = new_product;
    record.old_version = old_version;
    record.new_version = new_version;
    record.size = size;
    std::copy_n(hash, record.sha256.size(), record.sha256.begin());
    UINT result = ERROR_INSTALL_FAILURE;
    const auto status = execute_prepared_transaction(gate_root, gate_dir, held_stage,
        record, result, verify_installed, context);
    *installer_result = result;
    return static_cast<int>(status);
}


// Internal Rust bridge. Not exposed by the ordinary diagnostic CLI.
// The Rust caller must already have authenticated the signed release and
// retained the exclusive raw Gate and verified payload tree guards.
// Consumes the marker handle on all returns.
extern "C" int mrdesk_worker_finish_recovery(HANDLE gate_root, HANDLE gate_dir,
    HANDLE observed, HANDLE held_stage, const wchar_t* old_product,
    const wchar_t* new_product, const wchar_t* old_version, const wchar_t* new_version,
    unsigned long long size, const unsigned char* hash) {
    Handle marker;
    marker.h = observed;
    if (!old_product || !new_product || !old_version || !new_version || !hash ||
        !transaction_lab_machine() || !elevated() || mrdesk_validate_worker_self(signer) != 0 ||
        mrdesk_worker_installer_idle() != 0) return 1;
    mrdesk::InstallRecord record;
    record.old_product = old_product;
    record.new_product = new_product;
    record.old_version = old_version;
    record.new_version = new_version;
    record.size = size;
    std::copy_n(hash, record.sha256.size(), record.sha256.begin());
    unsigned state = 0, flags = 0, candidates = 0;
    LARGE_INTEGER actual_size = {};
    if (mrdesk_worker_recovery_identity(held_stage, old_product, new_product,
            old_version, new_version, &state) != 0 || state != 2 ||
        !GetFileSizeEx(held_stage, &actual_size) || actual_size.QuadPart <= 0 ||
        static_cast<unsigned long long>(actual_size.QuadPart) != size ||
        mrdesk_worker_cached_actions(new_version, &flags) != 0 || flags ||
        mrdesk_worker_service_ready() != 0 ||
        mrdesk_worker_processes(&candidates) != 0 ||
        mrdesk_worker_installer_idle() != 0 ||
        !installed_registration_matches(record)) return 2;
    const HANDLE owned = marker.h;
    marker.h = INVALID_HANDLE_VALUE;
    return mrdesk::clear_verified_pending(gate_root, gate_dir, owned, record) ? 0 : 3;
}


extern "C" int mrdesk_cleanup_old_runtime(HANDLE, HANDLE, const unsigned char*);

// Internal housekeeping only, after confirmed completion. The installed
// worker authenticates itself again and the cleanup helper checks absence
// of the pending marker under the still-held exclusive Gate.
extern "C" int mrdesk_worker_cleanup_runtime(HANDLE gate_root, HANDLE gate_dir) {
    if (!elevated() || mrdesk_worker_installer_idle() != 0) return 1;
    return mrdesk_cleanup_old_runtime(gate_root, gate_dir, signer);
}

#endif
