// MRDesk: protected staging read guard and exclusive new-file preparation.
// No ACL repair, MSI launch or installation authorization.
#include <windows.h>
#include <shlobj.h>
#include <aclapi.h>
#include <sddl.h>
#include <string>
#include <cwchar>
#include <cstdio>
#include <vector>
#include <cstring>
#include "install_state.h"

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

// Reopen an existing fixed stage for recovery observation only. The
// caller must retain its exclusive Gate and authenticate the whole file
// against the independently verified release before reading MSI metadata.
extern "C" int mrdesk_recovery_stage_open(HANDLE* root_out, HANDLE* dir_out,
    HANDLE* file_out, wchar_t* path_out, unsigned capacity) {
    if (!root_out || !dir_out || !file_out || !path_out || !capacity ||
        root_out == dir_out || root_out == file_out || dir_out == file_out) return 1;
    *root_out = *dir_out = *file_out = INVALID_HANDLE_VALUE;
    path_out[0] = 0;
    std::wstring root;
    if (!administrator() || !common_root(root)) return 1;
    const std::wstring path = root + L"\\MRDesk-UpdateStaging\\MRDesk-Tecnico.msi";
    if (path.size() >= capacity || path.size() >= MAX_PATH) return 1;
    Handle r, d, f;
    if (!open_staging(L"MRDesk-UpdateStaging", L"MRDesk-Tecnico.msi", r, d, f)) return 2;
    for (size_t i = 0; i <= path.size(); ++i) path_out[i] = path.c_str()[i];
    *root_out = r.release();
    *dir_out = d.release();
    *file_out = f.release();
    return 0;
}

// Internal elevated preparation: accepts only a held source handle, never a
// user-selected destination. The Rust caller must verify signed metadata and
// retain its exclusive gate lease. No pre-existing directory/file is adopted.
// On failure leave any new protected object for explicit recovery, not a
// pathname-based recursive cleanup. No marker or MSI invocation here.
// Worker-side streaming: create the same fixed, protected directory and
// exclusive file BEFORE reading network bytes. No privileged access to a
// user-controlled TEMP path. The caller must retain the exclusive gate.
extern "C" int mrdesk_staging_begin(HANDLE* root_out, HANDLE* dir_out,
    HANDLE* writer_out, wchar_t* path_out, unsigned int capacity) {
    if (!root_out || !dir_out || !writer_out || !path_out || !capacity ||
        root_out == dir_out || root_out == writer_out || dir_out == writer_out) return 1;
    *root_out = *dir_out = *writer_out = INVALID_HANDLE_VALUE;
    path_out[0] = 0;
    std::wstring root;
    if (!administrator() || !common_root(root)) return 1;
    const std::wstring dir = root + L"\\MRDesk-UpdateStaging";
    const std::wstring path = dir + L"\\MRDesk-Tecnico.msi";
    if (path.size() >= capacity || path.size() >= MAX_PATH) return 1;
    Handle r, d, writer;
    BY_HANDLE_FILE_INFORMATION ri = {}, di = {}, wi = {};
    if (!open_dir(root, FILE_READ_ATTRIBUTES, r, ri)) return 1;
    SecurityMemory sd;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
        L"O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)", SDDL_REVISION_1,
        &sd.value, nullptr)) return 1;
    SECURITY_ATTRIBUTES sa = {sizeof(SECURITY_ATTRIBUTES), sd.value, FALSE};
    if (!CreateDirectoryW(dir.c_str(), &sa)) return 2;
    if (!open_dir(dir, FILE_READ_ATTRIBUTES | READ_CONTROL, d, di) ||
        di.dwVolumeSerialNumber != ri.dwVolumeSerialNumber ||
        !trusted_acl(d.value)) return 3;
    writer.value = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE,
        0, &sa, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT |
        FILE_FLAG_WRITE_THROUGH, nullptr);
    if (!info(writer.value, false, wi) ||
        wi.dwVolumeSerialNumber != di.dwVolumeSerialNumber ||
        !trusted_acl(writer.value)) return 3;
    for (size_t i = 0; i <= path.size(); ++i) path_out[i] = path.c_str()[i];
    *root_out = r.release();
    *dir_out = d.release();
    *writer_out = writer.release();
    return 0;
}

namespace {
int prepare_protected_copy(const wchar_t* directory, const wchar_t* filename,
    HANDLE source, unsigned long long size,
    HANDLE* root_out, HANDLE* dir_out, HANDLE* file_out,
    wchar_t* path_out, unsigned int path_capacity) {
    if (!root_out || !dir_out || !file_out || !path_out || !path_capacity ||
        root_out == dir_out || root_out == file_out || dir_out == file_out)
        return 1;
    *root_out = *dir_out = *file_out = INVALID_HANDLE_VALUE;
    path_out[0] = 0;
    std::wstring root;
    BY_HANDLE_FILE_INFORMATION source_info = {};
    LARGE_INTEGER length = {}, zero = {};
    if (!administrator() || !common_root(root) ||
        !size || size > 500ULL * 1024 * 1024 ||
        !info(source, false, source_info) || !GetFileSizeEx(source, &length) ||
        length.QuadPart < 0 || static_cast<unsigned long long>(length.QuadPart) != size ||
        !SetFilePointerEx(source, zero, nullptr, FILE_BEGIN)) return 1;
    const std::wstring dir = root + L"\\" + directory;
    const std::wstring path = dir + L"\\" + filename;
    if (path.size() >= path_capacity || path.size() >= MAX_PATH) return 1;
    Handle r, d, writer;
    BY_HANDLE_FILE_INFORMATION ri = {}, di = {}, wi = {};
    if (!open_dir(root, FILE_READ_ATTRIBUTES, r, ri)) return 1;
    SecurityMemory sd;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
        L"O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)", SDDL_REVISION_1,
        &sd.value, nullptr)) return 1;
    SECURITY_ATTRIBUTES sa = {sizeof(SECURITY_ATTRIBUTES), sd.value, FALSE};
    if (!CreateDirectoryW(dir.c_str(), &sa)) return 2;
    if (!open_dir(dir, FILE_READ_ATTRIBUTES | READ_CONTROL, d, di) ||
        di.dwVolumeSerialNumber != ri.dwVolumeSerialNumber ||
        !trusted_acl(d.value)) return 3;
    writer.value = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE,
        0, &sa, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT |
        FILE_FLAG_WRITE_THROUGH, nullptr);
    if (!info(writer.value, false, wi) ||
        wi.dwVolumeSerialNumber != di.dwVolumeSerialNumber ||
        !trusted_acl(writer.value)) return 3;
    unsigned char buffer[64 * 1024];
    unsigned long long remaining = size;
    while (remaining) {
        const DWORD want = remaining < sizeof(buffer) ?
            static_cast<DWORD>(remaining) : static_cast<DWORD>(sizeof(buffer));
        DWORD got = 0, written = 0;
        if (!ReadFile(source, buffer, want, &got, nullptr) || !got || got > want ||
            !WriteFile(writer.value, buffer, got, &written, nullptr) || written != got)
            return 3;
        remaining -= got;
    }
    DWORD extra = 0;
    if (!ReadFile(source, buffer, 1, &extra, nullptr) || extra ||
        !FlushFileBuffers(writer.value)) return 3;
    CloseHandle(writer.release());
    // Only SYSTEM/administrators can modify the pinned protected directory.
    // Reopen read-only and reject a different identity before handing off.
    Handle protected_root, protected_dir, protected_file;
    BY_HANDLE_FILE_INFORMATION fi = {}, final_dir = {}, final_root = {};
    if (!open_staging(directory, filename,
            protected_root, protected_dir, protected_file) ||
        !info(protected_file.value, false, fi) || !same_id(wi, fi) ||
        !info(protected_dir.value, true, final_dir) || !same_id(di, final_dir) ||
        !info(protected_root.value, true, final_root) || !same_id(ri, final_root))
        return 3;
    for (size_t i = 0; i <= path.size(); ++i) path_out[i] = path.c_str()[i];
    *root_out = protected_root.release();
    *dir_out = protected_dir.release();
    *file_out = protected_file.release();
    return 0;
}

}

extern "C" int mrdesk_staging_prepare(HANDLE source, unsigned long long size,
    HANDLE* root_out, HANDLE* dir_out, HANDLE* file_out,
    wchar_t* path_out, unsigned int path_capacity) {
    return prepare_protected_copy(L"MRDesk-UpdateStaging", L"MRDesk-Tecnico.msi",
        source, size, root_out, dir_out, file_out, path_out, path_capacity);
}

// Dedicated execution copy outside the MSI-managed installation directory.
// Call only with an elevated, verified installed worker and an exclusive
// gate lease. No caller-controlled path, overwrite, execution or cleanup.
extern "C" int mrdesk_worker_copy_prepare(HANDLE source,
    HANDLE* root_out, HANDLE* dir_out, HANDLE* file_out,
    wchar_t* path_out, unsigned int path_capacity) {
    LARGE_INTEGER size = {};
    if (!GetFileSizeEx(source, &size) || size.QuadPart <= 0 ||
        size.QuadPart > 500LL * 1024 * 1024) return 1;
    return prepare_protected_copy(L"MRDesk-UpdateWorkerRun", L"MRDesk-UpdateWorker.exe",
        source, static_cast<unsigned long long>(size.QuadPart),
        root_out, dir_out, file_out, path_out, path_capacity);
}

extern "C" int mrdesk_worker_copy_open(HANDLE* root_out, HANDLE* dir_out,
    HANDLE* file_out, wchar_t* path_out, unsigned int capacity) {
    if (!root_out || !dir_out || !file_out || !path_out || !capacity ||
        root_out == dir_out || root_out == file_out || dir_out == file_out) return 1;
    *root_out = *dir_out = *file_out = INVALID_HANDLE_VALUE;
    path_out[0] = 0;
    std::wstring root;
    if (!common_root(root)) return 1;
    const std::wstring path = root + L"\\MRDesk-UpdateWorkerRun\\MRDesk-UpdateWorker.exe";
    if (path.size() >= capacity || path.size() >= MAX_PATH) return 1;
    Handle r, d, f;
    if (!open_staging(L"MRDesk-UpdateWorkerRun", L"MRDesk-UpdateWorker.exe", r, d, f))
        return 2;
    for (size_t i = 0; i <= path.size(); ++i) path_out[i] = path.c_str()[i];
    *root_out = r.release();
    *dir_out = d.release();
    *file_out = f.release();
    return 0;
}

namespace {
// The root and directory must match the already pinned Gate V3 objects.
// Gate ACL validation and exclusive reservation remain the caller's job.
bool pending_path(HANDLE gate_root, HANDLE gate_dir, std::wstring& path) {
    std::wstring root;
    if (!common_root(root)) return false;
    const std::wstring dir = root + L"\\MRDesk-UpdateGate";
    Handle r, d;
    BY_HANDLE_FILE_INFORMATION ri = {}, di = {}, held_r = {}, held_d = {};
    if (!open_dir(root, FILE_READ_ATTRIBUTES, r, ri) ||
        !open_dir(dir, FILE_READ_ATTRIBUTES, d, di) ||
        !info(gate_root, true, held_r) || !info(gate_dir, true, held_d) ||
        !same_id(ri, held_r) || !same_id(di, held_d) ||
        ri.dwVolumeSerialNumber != di.dwVolumeSerialNumber) return false;
    path = dir + L"\\install.pending";
    return true;
}

bool record_guid(const std::wstring& s) {
    if (s.size() != 38 || s.front() != L'{' || s.back() != L'}') return false;
    for (size_t i = 1; i < 37; ++i) {
        const wchar_t ch = s[i];
        if (i == 9 || i == 14 || i == 19 || i == 24) {
            if (ch != L'-') return false;
        } else if (!((ch >= L'0' && ch <= L'9') ||
                     (ch >= L'A' && ch <= L'F') ||
                     (ch >= L'a' && ch <= L'f'))) return false;
    }
    return true;
}

bool record_version(const std::wstring& value, std::array<unsigned, 3>& version) {
    const wchar_t* p = value.c_str();
    for (size_t i = 0; i < version.size(); ++i) {
        if (*p < L'0' || *p > L'9' ||
            (*p == L'0' && p[1] >= L'0' && p[1] <= L'9')) return false;
        unsigned n = 0;
        while (*p >= L'0' && *p <= L'9') {
            n = n * 10 + static_cast<unsigned>(*p++ - L'0');
            if (n > (i == 2 ? 65535u : 255u)) return false;
        }
        version[i] = n;
        if (i < 2 && *p++ != L'.') return false;
    }
    return !*p && static_cast<size_t>(p - value.c_str()) == value.size() &&
        version != std::array<unsigned, 3>{0,0,0};
}

std::string ascii(const std::wstring& value) {
    // Only used after strict ASCII GUID/version validation.
    std::string out;
    for (const auto ch : value) out.push_back(static_cast<char>(ch));
    return out;
}

bool record_payload(const mrdesk::InstallRecord& record, std::string& payload) {
    std::array<unsigned, 3> old_version = {}, new_version = {};
    if (!record_guid(record.old_product) || !record_guid(record.new_product) ||
        _wcsicmp(record.old_product.c_str(), record.new_product.c_str()) == 0 ||
        !record_version(record.old_version, old_version) ||
        !record_version(record.new_version, new_version) || new_version <= old_version ||
        !record.size || record.size > 500ULL * 1024 * 1024) return false;
    constexpr char hex[] = "0123456789ABCDEF";
    std::string hash;
    for (const auto byte : record.sha256) {
        hash += hex[byte >> 4];
        hash += hex[byte & 15];
    }
    payload = "MRDESK_MSI_TRANSACTION_V1\nold_product=" + ascii(record.old_product) +
        "\nnew_product=" + ascii(record.new_product) +
        "\nold_version=" + ascii(record.old_version) +
        "\nnew_version=" + ascii(record.new_version) +
        "\nsize=" + std::to_string(record.size) + "\nsha256=" + hash + "\n";
    return true;
}
}

namespace mrdesk {
InstallPending::~InstallPending() {
    if (marker_ != INVALID_HANDLE_VALUE) CloseHandle(marker_);
}

PendingStatus pending_status(HANDLE gate_root, HANDLE gate_dir) {
    std::wstring path;
    if (!pending_path(gate_root, gate_dir, path)) return PendingStatus::unknown;
    Handle h;
    h.value = CreateFileW(path.c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
        nullptr);
    if (h.value != INVALID_HANDLE_VALUE) return PendingStatus::present;
    const DWORD error = GetLastError();
    return error == ERROR_FILE_NOT_FOUND ? PendingStatus::absent : PendingStatus::unknown;
}

// Recovery observation is distinct from InstallPending::create. Hold the
// existing marker read-only with no sharing, never adopt it for deletion.
// Caller holds the raw exclusive Gate throughout (admission rejects pending).
bool read_pending(HANDLE gate_root, HANDLE gate_dir, unsigned char* output,
    unsigned capacity, unsigned* written, HANDLE* marker_out) {
    if (!written || !marker_out) return false;
    *written = 0;
    *marker_out = INVALID_HANDLE_VALUE;
    std::wstring path;
    if (!administrator() || !output || !capacity || capacity > 1024 ||
        !pending_path(gate_root, gate_dir, path)) return false;
    Handle marker;
    marker.value = CreateFileW(path.c_str(), GENERIC_READ, 0, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    BY_HANDLE_FILE_INFORMATION m = {}, d = {};
    LARGE_INTEGER size = {};
    if (!info(marker.value, false, m) || !info(gate_dir, true, d) ||
        m.dwVolumeSerialNumber != d.dwVolumeSerialNumber ||
        !trusted_acl(marker.value) || !GetFileSizeEx(marker.value, &size) ||
        size.QuadPart <= 0 || size.QuadPart > capacity) return false;
    DWORD count = 0, extra = 0;
    unsigned char tail = 0;
    if (!ReadFile(marker.value, output, static_cast<DWORD>(size.QuadPart), &count, nullptr) ||
        count != size.QuadPart ||
        !ReadFile(marker.value, &tail, 1, &extra, nullptr) || extra ||
        !trusted_acl(marker.value)) return false;
    *written = count;
    *marker_out = marker.release();
    return true;
}

#ifdef MRDESK_WORKER_RUST_BRIDGE
namespace {
bool marker_matches(HANDLE file, const std::string& expected,
    const BY_HANDLE_FILE_INFORMATION& identity) {
    BY_HANDLE_FILE_INFORMATION actual = {};
    LARGE_INTEGER size = {}, zero = {};
    if (!info(file, false, actual) || !same_id(actual, identity) ||
        !trusted_acl(file) || !GetFileSizeEx(file, &size) ||
        size.QuadPart != static_cast<LONGLONG>(expected.size()) ||
        !SetFilePointerEx(file, zero, nullptr, FILE_BEGIN)) return false;
    std::vector<char> bytes(expected.size());
    DWORD count = 0;
    return ReadFile(file, bytes.data(), static_cast<DWORD>(bytes.size()), &count, nullptr) &&
        count == bytes.size() && std::memcmp(bytes.data(), expected.data(), count) == 0;
}

bool marker_named(const std::wstring& path,
    const BY_HANDLE_FILE_INFORMATION& expected) {
    Handle named;
    named.value = CreateFileW(path.c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    BY_HANDLE_FILE_INFORMATION actual = {};
    return info(named.value, false, actual) && same_id(actual, expected);
}
}

bool clear_verified_pending(HANDLE gate_root, HANDLE gate_dir, HANDLE observed,
    const InstallRecord& verified) {
    // Ownership is explicit even on rejection. No fallback DeleteFileW,
    // ACL repair, recursive cleanup, or adoption of a substituted pathname.
    Handle reader;
    reader.value = observed;
    std::wstring path;
    std::string expected;
    BY_HANDLE_FILE_INFORMATION identity = {}, directory = {}, anchored = {};
    if (!administrator() || !pending_path(gate_root, gate_dir, path) ||
        !record_payload(verified, expected) || !info(reader.value, false, identity) ||
        !info(gate_dir, true, directory) ||
        identity.dwVolumeSerialNumber != directory.dwVolumeSerialNumber ||
        !marker_matches(reader.value, expected, identity) ||
        !marker_named(path, identity)) return false;

    Handle anchor;
    anchor.value = ReOpenFile(reader.value, FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0);
    if (!info(anchor.value, false, anchored) || !same_id(identity, anchored))
        return false;
    CloseHandle(reader.release());

    Handle removal;
    removal.value = ReOpenFile(anchor.value, GENERIC_READ | DELETE, 0, 0);
    std::wstring final_path;
    if (!pending_path(gate_root, gate_dir, final_path) || final_path != path ||
        !marker_matches(removal.value, expected, identity) ||
        !marker_named(path, identity)) return false;

    FILE_DISPOSITION_INFO disposition = {};
    disposition.DeleteFile = TRUE;
    if (!SetFileInformationByHandle(removal.value, FileDispositionInfo,
            &disposition, sizeof(disposition))) return false;
    CloseHandle(removal.release());
    CloseHandle(anchor.release());

    // The same exclusive Gate remains held by the caller. An unknown
    // result is not success; never clear an object that replaced this one.
    return pending_status(gate_root, gate_dir) == PendingStatus::absent;
}
#endif

bool InstallPending::create(HANDLE gate_root, HANDLE gate_dir, const InstallRecord& record) {
    if (marker_ != INVALID_HANDLE_VALUE || flushed_ || !path_.empty() ||
        !administrator() || !record_payload(record, payload_) ||
        !pending_path(gate_root, gate_dir, path_)) return false;
    SecurityMemory sd;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)", SDDL_REVISION_1,
            &sd.value, nullptr)) return false;
    SECURITY_ATTRIBUTES sa = {sizeof(SECURITY_ATTRIBUTES), sd.value, FALSE};
    // Never adopt, repair or overwrite an existing pending object.
    marker_ = CreateFileW(path_.c_str(), GENERIC_READ | GENERIC_WRITE | DELETE,
        0, &sa, CREATE_NEW,
        FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_WRITE_THROUGH, nullptr);
    BY_HANDLE_FILE_INFORMATION m = {}, d = {};
    if (!info(marker_, false, m) || !info(gate_dir, true, d) ||
        m.dwVolumeSerialNumber != d.dwVolumeSerialNumber || !trusted_acl(marker_))
        return false;
    DWORD written = 0;
    const DWORD length = static_cast<DWORD>(payload_.size());
    flushed_ = WriteFile(marker_, payload_.data(), length, &written, nullptr) &&
        written == length && FlushFileBuffers(marker_);
    return flushed_;
}

bool InstallPending::durable() const {
    if (!flushed_ || !administrator() || marker_ == INVALID_HANDLE_VALUE) return false;
    BY_HANDLE_FILE_INFORMATION meta = {};
    LARGE_INTEGER size = {}, zero = {};
    const DWORD length = static_cast<DWORD>(payload_.size());
    std::vector<char> bytes(length);
    DWORD read = 0;
    if (!info(marker_, false, meta) || !trusted_acl(marker_) ||
        !GetFileSizeEx(marker_, &size) || size.QuadPart != length ||
        !SetFilePointerEx(marker_, zero, nullptr, FILE_BEGIN) ||
        !ReadFile(marker_, bytes.data(), length, &read, nullptr) ||
        read != length || std::memcmp(bytes.data(), payload_.data(), length) != 0)
        return false;
    return true;
}

bool InstallPending::complete_live_success() {
    // No general recovery/clear command.
    if (!durable()) return false;
    FILE_DISPOSITION_INFO disposition = {};
    disposition.DeleteFile = TRUE;
    if (!SetFileInformationByHandle(marker_, FileDispositionInfo,
            &disposition, sizeof(disposition))) return false;
    CloseHandle(marker_);
    marker_ = INVALID_HANDLE_VALUE;
    flushed_ = false;
    Handle check;
    check.value = CreateFileW(path_.c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
        nullptr);
    return check.value == INVALID_HANDLE_VALUE && GetLastError() == ERROR_FILE_NOT_FOUND;
}
}

#ifdef MRDESK_WORKER_RUST_BRIDGE
namespace {
bool named_object(const std::wstring& path, bool directory,
    const BY_HANDLE_FILE_INFORMATION& expected) {
    Handle named;
    named.value = CreateFileW(path.c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT |
            (directory ? FILE_FLAG_BACKUP_SEMANTICS : 0), nullptr);
    BY_HANDLE_FILE_INFORMATION current = {};
    return info(named.value, directory, current) && same_id(current, expected);
}

bool only_expected_child(const std::wstring& dir, const wchar_t* leaf) {
    WIN32_FIND_DATAW data = {};
    HANDLE search = FindFirstFileW((dir + L"\\*").c_str(), &data);
    if (search == INVALID_HANDLE_VALUE) return false;
    unsigned count = 0;
    bool valid = true;
    do {
        if (wcscmp(data.cFileName, L".") == 0 || wcscmp(data.cFileName, L"..") == 0)
            continue;
        if (_wcsicmp(data.cFileName, leaf) != 0 ||
            (data.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) ||
            ++count != 1) { valid = false; break; }
    } while (FindNextFileW(search, &data));
    const DWORD end = GetLastError();
    FindClose(search);
    return valid && count == 1 && end == ERROR_NO_MORE_FILES;
}

bool absent_object(const std::wstring& path) {
    Handle probe;
    probe.value = CreateFileW(path.c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS, nullptr);
    return probe.value == INVALID_HANDLE_VALUE && GetLastError() == ERROR_FILE_NOT_FOUND;
}

bool delete_handle(HANDLE h) {
    FILE_DISPOSITION_INFO disposition = {};
    disposition.DeleteFile = TRUE;
    return SetFileInformationByHandle(h, FileDispositionInfo,
        &disposition, sizeof(disposition)) != FALSE;
}

// The caller retains the exclusive Gate, the independently authenticated
// artifact and the ProgramData root. Only the two fixed wrappers below
// select a directory/leaf. Consumes dir and file on every return.
// 0 = file and directory absent; 1 = refused/no confirmed removal;
// 2 = file removed, directory cleanup incomplete. No recursive deletion.
int cleanup_artifact(HANDLE gate_root, HANDLE gate_dir, HANDLE held_root,
    HANDLE owned_dir, HANDLE owned_file, const wchar_t* name, const wchar_t* leaf) {
    Handle dir, file;
    dir.value = owned_dir;
    file.value = owned_file;
    std::wstring root;
    BY_HANDLE_FILE_INFORMATION ri = {}, di = {}, fi = {}, observed = {};
    if (!administrator() || mrdesk::pending_status(gate_root, gate_dir) != mrdesk::PendingStatus::absent ||
        !common_root(root) || !info(held_root, true, ri) || !info(dir.value, true, di) ||
        !info(file.value, false, fi) || !info(gate_root, true, observed) ||
        !same_id(ri, observed) || ri.dwVolumeSerialNumber != di.dwVolumeSerialNumber ||
        di.dwVolumeSerialNumber != fi.dwVolumeSerialNumber ||
        !trusted_acl(dir.value) || !trusted_acl(file.value)) return 1;
    const std::wstring directory = root + L"\\" + name;
    const std::wstring path = directory + L"\\" + leaf;
    if (!named_object(directory, true, di) || !named_object(path, false, fi) ||
        !only_expected_child(directory, leaf)) return 1;

    Handle file_anchor, dir_anchor;
    file_anchor.value = ReOpenFile(file.value, FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0);
    // ReOpenFile on a directory returns access denied on the Windows lab.
    // Open the fixed name without following reparse points while the original
    // directory is pinned, and require the same NTFS identity below.
    dir_anchor.value = CreateFileW(directory.c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (!info(file_anchor.value, false, observed) || !same_id(fi, observed) ||
        !info(dir_anchor.value, true, observed) || !same_id(di, observed)) return 1;
    CloseHandle(file.release());
    Handle removal;
    removal.value = ReOpenFile(file_anchor.value, DELETE | READ_CONTROL, 0, 0);
    if (!info(removal.value, false, observed) || !same_id(fi, observed) ||
        !trusted_acl(removal.value) || !named_object(path, false, fi) ||
        mrdesk::pending_status(gate_root, gate_dir) != mrdesk::PendingStatus::absent ||
        !delete_handle(removal.value)) return 1;
    CloseHandle(removal.release());
    CloseHandle(file_anchor.release());
    if (!absent_object(path)) return 1;

    // No directory removal until the known file is absent. NTFS refuses
    // deletion of a nonempty directory; never remove any remaining child.
    CloseHandle(dir.release());
    Handle remove_dir;
    // Keep the directory anchor alive; verify identity and ACL on the
    // exclusive handle before marking this same directory for deletion.
    remove_dir.value = CreateFileW(directory.c_str(), DELETE | READ_CONTROL, 0,
        nullptr, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (!info(remove_dir.value, true, observed) || !same_id(di, observed) ||
        !trusted_acl(remove_dir.value) || !named_object(directory, true, di) ||
        mrdesk::pending_status(gate_root, gate_dir) != mrdesk::PendingStatus::absent ||
        !delete_handle(remove_dir.value)) return 2;
    CloseHandle(remove_dir.release());
    CloseHandle(dir_anchor.release());
    return absent_object(directory) ? 0 : 2;
}
}

extern "C" int mrdesk_cleanup_verified_stage(HANDLE gate_root, HANDLE gate_dir,
    HANDLE root, HANDLE dir, HANDLE file) {
    return cleanup_artifact(gate_root, gate_dir, root, dir, file,
        L"MRDesk-UpdateStaging", L"MRDesk-Tecnico.msi");
}

// Distinguish true absence from an unsafe/inaccessible runtime object.
// No directory is created or repaired. The caller retains its Gate.
extern "C" int mrdesk_runtime_directory_absent(HANDLE gate_root, HANDLE gate_dir) {
    std::wstring root;
    Handle pinned;
    BY_HANDLE_FILE_INFORMATION actual = {}, gate = {};
    if (!administrator() || !common_root(root) ||
        mrdesk::pending_status(gate_root, gate_dir) != mrdesk::PendingStatus::absent ||
        !open_dir(root, FILE_READ_ATTRIBUTES, pinned, actual) ||
        !info(gate_root, true, gate) || !same_id(actual, gate)) return 0;
    return absent_object(root + L"\\MRDesk-UpdateWorkerRun") ? 1 : 0;
}

extern "C" int mrdesk_cleanup_verified_runtime(HANDLE gate_root, HANDLE gate_dir,
    HANDLE root, HANDLE dir, HANDLE file) {
    return cleanup_artifact(gate_root, gate_dir, root, dir, file,
        L"MRDesk-UpdateWorkerRun", L"MRDesk-UpdateWorker.exe");
}
#endif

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
