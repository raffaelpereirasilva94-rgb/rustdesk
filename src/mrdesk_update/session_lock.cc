// Nonblocking OS file-range locks. The protected lock file must be provisioned
// separately from MSI installation and must never be replaced during upgrades.
#include <windows.h>
#include <shlobj.h>

extern "C" int mrdesk_gate_common_appdata(wchar_t* buffer) {
    if (!buffer) return 1;
    return SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr,
        SHGFP_TYPE_CURRENT, buffer)) ? 0 : 1;
}

extern "C" int mrdesk_gate_try_lock(HANDLE file, int exclusive) {
    OVERLAPPED offset = {};
    DWORD flags = LOCKFILE_FAIL_IMMEDIATELY;
    if (exclusive) flags |= LOCKFILE_EXCLUSIVE_LOCK;
    if (LockFileEx(file, flags, 0, 1, 0, &offset)) return 0;
    return GetLastError() == ERROR_LOCK_VIOLATION ? 1 : 2;
}

extern "C" void mrdesk_gate_unlock(HANDLE file) {
    OVERLAPPED offset = {};
    UnlockFileEx(file, 0, 1, 0, &offset);
    // Rust closes the noninheritable handle even if explicit unlock fails.
}
