// Standalone laboratory harness, never part of a release build.
// Compile this translation unit (which includes staging.cc) with session_lock.cc.
// No MSI, no ACL changes, no installer invocation.
#ifdef MRDESK_STAGING_GATE_TEST
#include "staging.cc"

extern "C" int mrdesk_gate_open(HANDLE*, HANDLE*, HANDLE*);
extern "C" int mrdesk_gate_try_lock(HANDLE, int);
extern "C" void mrdesk_gate_unlock(HANDLE);

namespace {
struct Reservation {
    Handle root, dir, file;
    bool locked = false;
    ~Reservation() { if (locked) mrdesk_gate_unlock(file.value); }
};

bool valid_id(const wchar_t* id) {
    if (wcslen(id) != 32) return false;
    for (; *id; ++id) {
        if (!((*id >= L'0' && *id <= L'9') ||
              (*id >= L'a' && *id <= L'f') ||
              (*id >= L'A' && *id <= L'F'))) return false;
    }
    return true;
}

DWORD probe(const std::wstring& path, DWORD access, bool directory) {
    Handle h;
    h.value = CreateFileW(path.c_str(), access,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT |
        (directory ? FILE_FLAG_BACKUP_SEMANTICS : 0), nullptr);
    return h.value == INVALID_HANDLE_VALUE ? GetLastError() : ERROR_SUCCESS;
}

bool sharing_denied(const wchar_t* name, const std::wstring& path,
                    DWORD access, bool directory) {
    const DWORD result = probe(path, access, directory);
    std::wprintf(L"%ls_WIN32=%lu\n", name, result);
    return result == ERROR_SHARING_VIOLATION;
}
}

int wmain(int argc, wchar_t** argv) {
    if (argc != 3 || wcscmp(argv[1], L"--reserve-lab") != 0 ||
        !valid_id(argv[2])) return 2;
    if (!administrator()) return 1;
    std::wstring root;
    if (!common_root(root)) return 1;
    const std::wstring name = std::wstring(L"MRDesk-UpdateStaging-Lab-") + argv[2];
    const std::wstring dir = root + L"\\" + name;
    const std::wstring path = dir + L"\\validation.bin";
    Reservation gate;
    if (mrdesk_gate_open(&gate.root.value, &gate.dir.value, &gate.file.value) != 0)
        return 1;
    const int result = mrdesk_gate_try_lock(gate.file.value, 1);
    if (result == 1) {
        std::wprintf(L"MRDESK_STAGING_GATE_BUSY\n");
        return 3;
    }
    if (result != 0) return 1;
    gate.locked = true;
    Handle r, d, f;
    if (!open_staging(name, L"validation.bin", r, d, f)) {
        std::wprintf(L"MRDESK_STAGING_GATE_REJECTED\n");
        return 1;
    }
    // A valid ACL alone is not sufficient to prove share-mode protection.
    // Probe only OPEN_EXISTING; never write, rename, or delete anything.
    bool ok = true;
    ok = sharing_denied(L"FILE_WRITE", path, FILE_WRITE_DATA, false) && ok;
    ok = sharing_denied(L"FILE_APPEND", path, FILE_APPEND_DATA, false) && ok;
    ok = sharing_denied(L"FILE_DELETE", path, DELETE, false) && ok;
    ok = sharing_denied(L"STAGING_DIRECTORY_DELETE", dir, DELETE, true) && ok;
    ok = sharing_denied(L"PROGRAMDATA_DELETE", root, DELETE, true) && ok;
    ok = sharing_denied(L"GATE_DIRECTORY_DELETE", root + L"\\MRDesk-UpdateGate", DELETE, true) && ok;
    if (!ok) {
        std::wprintf(L"MRDESK_STAGING_SHARE_REVIEW_REQUIRED\n");
        return 1;
    }
    std::wprintf(L"MRDESK_STAGING_GATE_HELD\n");
    std::fflush(stdout);
    Sleep(15000);
    // Validate the original held file and a fresh opening of the same path.
    BY_HANDLE_FILE_INFORMATION original = {}, named_info = {};
    Handle named;
    named.value = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (!info(f.value, false, original) || !info(named.value, false, named_info) ||
        !same_id(original, named_info) || !trusted_acl(f.value) ||
        !trusted_acl(d.value)) return 1;
    std::wprintf(L"MRDESK_STAGING_GATE_IDENTITY_PRESERVED\n");
    return 0;
}
#endif
