// MRDesk: protected staging read guard. No creation, ACL repair, MSI launch
// or installation authorization. The lab entry point is compiled separately.
#include <windows.h>
#include <shlobj.h>
#include <aclapi.h>
#include <string>
#include <cwchar>
#include <cstdio>

namespace {
struct Handle {
    HANDLE value = INVALID_HANDLE_VALUE;
    Handle() = default;
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    ~Handle() { if (value != INVALID_HANDLE_VALUE) CloseHandle(value); }
    HANDLE release() { HANDLE h = value; value = INVALID_HANDLE_VALUE; return h; }
};

struct SecurityMemory {
    PSECURITY_DESCRIPTOR value = nullptr;
    ~SecurityMemory() { if (value) LocalFree(value); }
};

bool administrator() {
    SID_IDENTIFIER_AUTHORITY nt = SECURITY_NT_AUTHORITY;
    PSID sid = nullptr;
    if (!AllocateAndInitializeSid(&nt, 2, SECURITY_BUILTIN_DOMAIN_RID,
            DOMAIN_ALIAS_RID_ADMINS, 0, 0, 0, 0, 0, 0, &sid)) return false;
    BOOL member = FALSE;
    const BOOL ok = CheckTokenMembership(nullptr, sid, &member);
    FreeSid(sid);
    return ok && member;
}

bool common_root(std::wstring& root) {
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_COMMON_APPDATA, nullptr,
                               SHGFP_TYPE_CURRENT, buffer))) return false;
    root = buffer;
    if (root.size() < 4 || root[1] != L':' || root[2] != L'\\' ||
        root.find_first_of(L"\\/", 3) != std::wstring::npos ||
        root.substr(3) == L"." || root.substr(3) == L"..") return false;
    const std::wstring drive = root.substr(0, 3);
    wchar_t fs[MAX_PATH] = {};
    return GetDriveTypeW(drive.c_str()) == DRIVE_FIXED &&
           GetVolumeInformationW(drive.c_str(), nullptr, 0, nullptr, nullptr,
                                 nullptr, fs, MAX_PATH) &&
           _wcsicmp(fs, L"NTFS") == 0;
}

bool info(HANDLE h, bool directory, BY_HANDLE_FILE_INFORMATION& out) {
    return h != INVALID_HANDLE_VALUE && GetFileType(h) == FILE_TYPE_DISK &&
           GetFileInformationByHandle(h, &out) &&
           !(out.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
           ((out.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) == directory &&
           (directory || out.nNumberOfLinks == 1);
}

bool trusted_acl(HANDLE h) {
    PSID owner = nullptr;
    PACL acl = nullptr;
    SecurityMemory sd;
    if (GetSecurityInfo(h, SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &owner, nullptr, &acl, nullptr, &sd.value) != ERROR_SUCCESS) return false;
    if (!owner || !IsValidSid(owner) ||
        !(IsWellKnownSid(owner, WinBuiltinAdministratorsSid) ||
          IsWellKnownSid(owner, WinLocalSystemSid))) return false;
    SECURITY_DESCRIPTOR_CONTROL control = 0;
    DWORD revision = 0;
    if (!GetSecurityDescriptorControl(sd.value, &control, &revision) ||
        !(control & SE_DACL_PROTECTED) || !acl || !IsValidAcl(acl) ||
        acl->AceCount != 2) return false;
    bool system = false, admins = false;
    for (DWORD i = 0; i < acl->AceCount; ++i) {
        void* raw = nullptr;
        if (!GetAce(acl, i, &raw)) return false;
        const auto* ace = static_cast<ACCESS_ALLOWED_ACE*>(raw);
        if (ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE ||
            ace->Header.AceFlags != 0 || ace->Mask != FILE_ALL_ACCESS) return false;
        PSID sid = const_cast<DWORD*>(&ace->SidStart);
        if (!IsValidSid(sid)) return false;
        if (IsWellKnownSid(sid, WinLocalSystemSid) && !system) system = true;
        else if (IsWellKnownSid(sid, WinBuiltinAdministratorsSid) && !admins) admins = true;
        else return false;
    }
    return system && admins;
}

bool open_dir(const std::wstring& path, DWORD access, Handle& h,
              BY_HANDLE_FILE_INFORMATION& metadata) {
    // Attribute-only handles do not participate in read/write/delete sharing.
    h.value = CreateFileW(path.c_str(), access | FILE_LIST_DIRECTORY, FILE_SHARE_READ | FILE_SHARE_WRITE,
        nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS |
        FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    return info(h.value, true, metadata);
}

bool same_id(const BY_HANDLE_FILE_INFORMATION& a, const BY_HANDLE_FILE_INFORMATION& b) {
    return a.dwVolumeSerialNumber == b.dwVolumeSerialNumber &&
           a.nFileIndexHigh == b.nFileIndexHigh && a.nFileIndexLow == b.nFileIndexLow;
}

// Both ancestors stay open without delete sharing. The final file stays
// read-only without write/delete sharing. Never follow a reparse point.
bool open_staging(const std::wstring& name, const std::wstring& filename,
                  Handle& root_h, Handle& dir_h, Handle& file_h) {
    std::wstring root;
    if (!administrator() || !common_root(root)) return false;
    const std::wstring dir = root + L"\\" + name;
    const std::wstring path = dir + L"\\" + filename;
    BY_HANDLE_FILE_INFORMATION ri = {}, di = {}, fi = {}, named_info = {};
    if (!open_dir(root, FILE_READ_ATTRIBUTES, root_h, ri) ||
        !open_dir(dir, FILE_READ_ATTRIBUTES | READ_CONTROL, dir_h, di) ||
        ri.dwVolumeSerialNumber != di.dwVolumeSerialNumber ||
        !trusted_acl(dir_h.value)) return false;
    file_h.value = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (!info(file_h.value, false, fi) ||
        fi.dwVolumeSerialNumber != di.dwVolumeSerialNumber ||
        !trusted_acl(file_h.value)) return false;
    Handle named;
    named.value = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    return info(named.value, false, named_info) && same_id(fi, named_info);
}
} // namespace

// Fixed production-shaped path only. Not wired into the updater yet.
// Caller owns all returned handles and must retain them, reverify signed
// metadata/bytes/Authenticode and acquire the exclusive gate before any MSI launch.
extern "C" int mrdesk_staging_open(HANDLE* root, HANDLE* dir, HANDLE* file) {
    if (!root || !dir || !file || root == dir || root == file || dir == file) return 1;
    *root = *dir = *file = INVALID_HANDLE_VALUE;
    Handle r, d, f;
    if (!open_staging(L"MRDesk-UpdateStaging", L"MRDesk-Tecnico.msi", r, d, f)) return 1;
    *root = r.release();
    *dir = d.release();
    *file = f.release();
    return 0;
}

#ifdef MRDESK_STAGING_TOOL
int wmain(int argc, wchar_t** argv) {
    if (argc != 3 || wcscmp(argv[1], L"--check-lab") != 0 ||
        wcslen(argv[2]) != 32) return 2;
    for (const wchar_t* p = argv[2]; *p; ++p) {
        if (!((*p >= L'0' && *p <= L'9') || (*p >= L'a' && *p <= L'f') ||
              (*p >= L'A' && *p <= L'F'))) return 2;
    }
    Handle r, d, f;
    if (!open_staging(std::wstring(L"MRDesk-UpdateStaging-Lab-") + argv[2],
                      L"validation.bin", r, d, f)) {
        std::fwprintf(stderr, L"MRDESK_STAGING_NATIVE_REJECTED\n");
        return 1;
    }
    std::wprintf(L"MRDESK_STAGING_NATIVE_VALIDATED\n");
    return 0;
}
#endif
