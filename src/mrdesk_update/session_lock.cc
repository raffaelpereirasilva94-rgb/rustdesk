// Machine-wide, nonblocking file-range locks. Only a separately invoked
// administrator provisioning tool may create the gate. The updater never
// creates, repairs, replaces, or changes ACLs on existing gate objects.
#include <windows.h>
#include <shlobj.h>
#include <aclapi.h>
#include <sddl.h>
#include <string>
#include <cwchar>

namespace {
struct Handle {
    HANDLE value = INVALID_HANDLE_VALUE;
    ~Handle() { if (value != INVALID_HANDLE_VALUE) CloseHandle(value); }
    HANDLE release() { HANDLE h = value; value = INVALID_HANDLE_VALUE; return h; }
    Handle() = default;
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
};

struct LocalMemory {
    HLOCAL value = nullptr;
    ~LocalMemory() { if (value) LocalFree(value); }
};

constexpr DWORD kShare = FILE_SHARE_READ | FILE_SHARE_WRITE;
constexpr wchar_t kDirAcl[] =
    L"O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FRFX;;;AU)";
constexpr wchar_t kFileAcl[] =
    L"O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;AU)";

// Restrict this experimental gate to a direct child of a local fixed NTFS
// drive. Holding the CommonAppData and gate directory handles without delete
// sharing prevents parent rename/removal while checking or holding the gate.
bool paths(std::wstring& root, std::wstring& dir, std::wstring& file) {
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr,
                              SHGFP_TYPE_CURRENT, buffer))) return false;
    root = buffer;
    if (root.size() < 4 || root[1] != L':' || root[2] != L'\\' ||
        root.find_first_of(L"\\/", 3) != std::wstring::npos ||
        root.substr(3) == L"." || root.substr(3) == L"..") return false;
    const std::wstring drive = root.substr(0, 3);
    wchar_t fs[MAX_PATH] = {};
    if (GetDriveTypeW(drive.c_str()) != DRIVE_FIXED ||
        !GetVolumeInformationW(drive.c_str(), nullptr, 0, nullptr, nullptr,
                               nullptr, fs, MAX_PATH) ||
        _wcsicmp(fs, L"NTFS") != 0) return false;
    dir = root + L"\\MRDesk-UpdateGate";
    file = dir + L"\\admission.lock";
    return true;
}

bool info(HANDLE handle, bool directory, BY_HANDLE_FILE_INFORMATION& out) {
    return handle != INVALID_HANDLE_VALUE &&
           GetFileType(handle) == FILE_TYPE_DISK &&
           GetFileInformationByHandle(handle, &out) &&
           !(out.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
           ((out.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) == directory &&
           (directory || out.nNumberOfLinks == 1);
}

bool trusted_acl(HANDLE h, bool directory) {
    PSID owner = nullptr;
    PACL acl = nullptr;
    PSECURITY_DESCRIPTOR sd = nullptr;
    if (GetSecurityInfo(h, SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &owner, nullptr, &acl, nullptr, &sd) != ERROR_SUCCESS) return false;
    LocalMemory memory;
    memory.value = sd;
    if (!owner || !IsValidSid(owner) ||
        !(IsWellKnownSid(owner, WinBuiltinAdministratorsSid) ||
          IsWellKnownSid(owner, WinLocalSystemSid))) return false;
    SECURITY_DESCRIPTOR_CONTROL control = 0;
    DWORD revision = 0;
    if (!GetSecurityDescriptorControl(sd, &control, &revision) ||
        !(control & SE_DACL_PROTECTED) || !acl || !IsValidAcl(acl) ||
        acl->AceCount != 3) return false;
    bool system = false, admins = false, users = false;
    const DWORD user_mask = directory
        ? FILE_GENERIC_READ | FILE_GENERIC_EXECUTE : FILE_GENERIC_READ;
    for (DWORD i = 0; i < acl->AceCount; ++i) {
        void* raw = nullptr;
        if (!GetAce(acl, i, &raw)) return false;
        auto* ace = static_cast<ACCESS_ALLOWED_ACE*>(raw);
        if (ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE ||
            ace->Header.AceFlags != 0) return false;
        PSID sid = &ace->SidStart;
        if (!IsValidSid(sid)) return false;
        if (IsWellKnownSid(sid, WinLocalSystemSid) &&
            ace->Mask == FILE_ALL_ACCESS && !system) system = true;
        else if (IsWellKnownSid(sid, WinBuiltinAdministratorsSid) &&
                 ace->Mask == FILE_ALL_ACCESS && !admins) admins = true;
        else if (IsWellKnownSid(sid, WinAuthenticatedUserSid) &&
                 ace->Mask == user_mask && !users) users = true;
        else return false;
    }
    return system && admins && users;
}

bool open_directory(const std::wstring& path, DWORD access, Handle& out,
                    BY_HANDLE_FILE_INFORMATION& metadata) {
    out.value = CreateFileW(path.c_str(), access, kShare, nullptr, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    return info(out.value, true, metadata);
}

bool open_gate(const std::wstring& root, const std::wstring& dir,
               const std::wstring& file, Handle& root_h, Handle& dir_h,
               Handle& file_h) {
    BY_HANDLE_FILE_INFORMATION root_info = {}, dir_info = {}, file_info = {};
    if (!open_directory(root, FILE_READ_ATTRIBUTES, root_h, root_info) ||
        !open_directory(dir, FILE_READ_ATTRIBUTES | READ_CONTROL, dir_h, dir_info) ||
        dir_info.dwVolumeSerialNumber != root_info.dwVolumeSerialNumber ||
        !trusted_acl(dir_h.value, true)) return false;
    file_h.value = CreateFileW(file.c_str(), GENERIC_READ, kShare, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    return info(file_h.value, false, file_info) &&
           file_info.dwVolumeSerialNumber == dir_info.dwVolumeSerialNumber &&
           trusted_acl(file_h.value, false);
}

#ifdef MRDESK_GATE_TOOL
bool attributes(const wchar_t* sddl, LocalMemory& memory, SECURITY_ATTRIBUTES& sa) {
    PSECURITY_DESCRIPTOR sd = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl, SDDL_REVISION_1, &sd, nullptr)) return false;
    memory.value = sd;
    sa.nLength = sizeof(sa);
    sa.lpSecurityDescriptor = sd;
    sa.bInheritHandle = FALSE;
    return true;
}

bool provision() {
    BOOL elevated = FALSE;
    SID_IDENTIFIER_AUTHORITY nt = SECURITY_NT_AUTHORITY;
    PSID administrators = nullptr;
    if (!AllocateAndInitializeSid(&nt, 2, SECURITY_BUILTIN_DOMAIN_RID,
            DOMAIN_ALIAS_RID_ADMINS, 0, 0, 0, 0, 0, 0, &administrators))
        return false;
    const BOOL member = CheckTokenMembership(nullptr, administrators, &elevated);
    FreeSid(administrators);
    if (!member || !elevated) return false;

    std::wstring root, dir, file;
    Handle root_h, dir_h, file_h;
    BY_HANDLE_FILE_INFORMATION root_info = {}, dir_info = {}, file_info = {};
    if (!paths(root, dir, file) ||
        !open_directory(root, FILE_READ_ATTRIBUTES, root_h, root_info)) return false;

    LocalMemory dir_sd, file_sd;
    SECURITY_ATTRIBUTES dir_sa = {}, file_sa = {};
    if (!attributes(kDirAcl, dir_sd, dir_sa) ||
        !attributes(kFileAcl, file_sd, file_sa)) return false;

    // Never repair or complete a pre-existing directory. A second run may
    // only validate an already complete gate, without mutating it.
    if (!CreateDirectoryW(dir.c_str(), &dir_sa)) {
        if (GetLastError() != ERROR_ALREADY_EXISTS) return false;
        Handle existing_root, existing_dir, existing_file;
        return open_gate(root, dir, file, existing_root, existing_dir, existing_file);
    }
    if (!open_directory(dir, FILE_READ_ATTRIBUTES | READ_CONTROL, dir_h, dir_info) ||
        dir_info.dwVolumeSerialNumber != root_info.dwVolumeSerialNumber ||
        !trusted_acl(dir_h.value, true)) return false;

    file_h.value = CreateFileW(file.c_str(), GENERIC_READ | GENERIC_WRITE, kShare,
        &file_sa, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    return info(file_h.value, false, file_info) &&
        file_info.dwVolumeSerialNumber == dir_info.dwVolumeSerialNumber &&
        trusted_acl(file_h.value, false);
}
#endif
} // namespace

// Ownership of all three noninheritable handles passes to the Rust lease.
// Close file before directory handles. No ordinary process can replace the
// file, and no handle is opened by following a reparse point.
extern "C" int mrdesk_gate_open(HANDLE* root_out, HANDLE* dir_out, HANDLE* file_out) {
    if (!root_out || !dir_out || !file_out) return 1;
    *root_out = *dir_out = *file_out = INVALID_HANDLE_VALUE;
    std::wstring root, dir, file;
    Handle root_h, dir_h, file_h;
    if (!paths(root, dir, file) ||
        !open_gate(root, dir, file, root_h, dir_h, file_h)) return 1;
    *root_out = root_h.release();
    *dir_out = dir_h.release();
    *file_out = file_h.release();
    return 0;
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
}

#ifdef MRDESK_GATE_TOOL
#include <cstdio>
int wmain(int argc, wchar_t** argv) {
    if (argc != 2) return 2;
    if (wcscmp(argv[1], L"--provision") == 0) {
        if (!provision()) {
            std::fwprintf(stderr, L"MRDESK_GATE_PROVISION_FAILED: do not repair or replace existing objects automatically.\n");
            return 1;
        }
    } else if (wcscmp(argv[1], L"--check") != 0) {
        return 2;
    }
    HANDLE root, dir, file;
    if (mrdesk_gate_open(&root, &dir, &file) != 0) {
        std::fwprintf(stderr, L"MRDESK_GATE_VALIDATION_FAILED\n");
        return 1;
    }
    CloseHandle(file);
    CloseHandle(dir);
    CloseHandle(root);
    std::wprintf(L"MRDESK_GATE_VALIDATED\n");
    return 0;
}
#endif
