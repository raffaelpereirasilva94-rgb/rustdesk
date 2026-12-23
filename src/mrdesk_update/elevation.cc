// Internal UAC launcher for the dedicated MRDesk update worker.
// No caller-controlled executable, directory, command, URL or MSI path.
// The worker is not packaged yet. Never invoke an unsigned/untrusted worker.
#include <windows.h>
#include <shlobj.h>
#include <shellapi.h>
#include <aclapi.h>
#include <sddl.h>
#include <string>
#include <cwchar>
#include <cstring>
#include <vector>
#include <memory>
#include "update_deployment.h"
#ifdef MRDESK_WORKER_RUST_BRIDGE
#include <objbase.h>
#include <oleauto.h>
#include <exdisp.h>
#include <shldisp.h>
#include <shobjidl.h>
#include <shlguid.h>
#include <servprov.h>
#include "worker_ui.h"
#pragma comment(lib, "Ole32.lib")
#pragma comment(lib, "OleAut32.lib")
#pragma comment(lib, "Uuid.lib")
#endif

extern "C" int mrdesk_verify_authenticode(const wchar_t*, HANDLE, unsigned char*);

namespace {
struct Handle {
    HANDLE h = INVALID_HANDLE_VALUE;
    ~Handle() { if (h != INVALID_HANDLE_VALUE && h != nullptr) CloseHandle(h); }
};
struct LocalMemory {
    HLOCAL p = nullptr;
    ~LocalMemory() { if (p) LocalFree(p); }
};

bool trusted_sid(PSID sid, PSID installer) {
    return sid && IsValidSid(sid) &&
        (IsWellKnownSid(sid, WinLocalSystemSid) ||
         IsWellKnownSid(sid, WinBuiltinAdministratorsSid) ||
         EqualSid(sid, installer));
}

// Accept ordinary inherited Program Files read/execute permissions. Reject
// unknown ACE types and any effective write/delete/ACL control for other SIDs.
// Inherit-only ACEs are not effective on the object being checked; each actual
// ancestor and the executable is independently checked.
bool protected_acl(HANDLE h) {
    PSECURITY_DESCRIPTOR sd = nullptr;
    PSID owner = nullptr, installer = nullptr;
    PACL acl = nullptr;
    LocalMemory memory, sid_memory;
    if (!ConvertStringSidToSidW(
        L"S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464",
        &installer)) return false;
    sid_memory.p = installer;
    if (GetSecurityInfo(h, SE_FILE_OBJECT,
        OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
        &owner, nullptr, &acl, nullptr, &sd) != ERROR_SUCCESS) return false;
    memory.p = sd;
    if (!trusted_sid(owner, installer) || !acl || !IsValidAcl(acl)) return false;
    GENERIC_MAPPING mapping = { FILE_GENERIC_READ, FILE_GENERIC_WRITE,
        FILE_GENERIC_EXECUTE, FILE_ALL_ACCESS };
    constexpr DWORD readonly = FILE_GENERIC_READ | FILE_GENERIC_EXECUTE | SYNCHRONIZE;
    for (DWORD i = 0; i < acl->AceCount; ++i) {
        void* raw = nullptr;
        if (!GetAce(acl, i, &raw)) return false;
        const auto* ace = static_cast<ACCESS_ALLOWED_ACE*>(raw);
        if (ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE &&
            ace->Header.AceType != ACCESS_DENIED_ACE_TYPE) return false;
        if (ace->Header.AceFlags & INHERIT_ONLY_ACE) continue;
        PSID sid = const_cast<DWORD*>(&ace->SidStart);
        if (!IsValidSid(sid)) return false;
        if (ace->Header.AceType == ACCESS_DENIED_ACE_TYPE) continue;
        DWORD mask = ace->Mask;
        MapGenericMask(&mask, &mapping);
        if (!trusted_sid(sid, installer) && (mask & ~readonly)) return false;
    }
    return true;
}

bool open_protected(const std::wstring& path, bool dir, Handle& out,
                    DWORD& volume) {
    out.h = CreateFileW(path.c_str(),
        dir ? (FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | READ_CONTROL) : GENERIC_READ,
        dir ? FILE_SHARE_READ | FILE_SHARE_WRITE : FILE_SHARE_READ,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT |
            (dir ? FILE_FLAG_BACKUP_SEMANTICS : 0), nullptr);
    BY_HANDLE_FILE_INFORMATION i = {};
    if (out.h == INVALID_HANDLE_VALUE || GetFileType(out.h) != FILE_TYPE_DISK ||
        !GetFileInformationByHandle(out.h, &i) ||
        (i.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) ||
        ((i.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) != dir ||
        (!dir && i.nNumberOfLinks != 1) ||
        (volume != 0 && i.dwVolumeSerialNumber != volume) ||
        !protected_acl(out.h)) return false;
    volume = i.dwVolumeSerialNumber;
    return true;
}

bool version_arg(const wchar_t* value) {
    if (value == nullptr) return false;

    unsigned parts[3] = {};
    const wchar_t* p = value;

    for (unsigned i = 0; i < 3; ++i) {
        if (*p < L'0' || *p > L'9') return false;

        const bool leading_zero = (*p == L'0');
        const unsigned limit = i == 2 ? 65535u : 255u;
        unsigned number = 0;
        unsigned digits = 0;

        while (*p >= L'0' && *p <= L'9') {
            const unsigned digit = static_cast<unsigned>(*p - L'0');

            if (leading_zero && digits != 0) return false;
            if (number > (limit - digit) / 10u) return false;

            number = number * 10u + digit;
            ++digits;
            ++p;
        }

        parts[i] = number;

        if (i < 2) {
            if (*p != L'.') return false;
            ++p;
        } else {
            if (*p != L'\0') return false;
        }
    }

    return parts[0] != 0 || parts[1] != 0 || parts[2] != 0;
}

// The normal UAC path requires a non-elevated interactive token.
// Never use the elevated Worker's token or an arbitrary caller PID.
bool ordinary_token(HANDLE token) {
    TOKEN_ELEVATION elevation = {};
    DWORD bytes = 0;
    if (!GetTokenInformation(token, TokenElevation, &elevation, sizeof(elevation), &bytes)
        || elevation.TokenIsElevated) return false;
    alignas(DWORD) BYTE integrity[sizeof(TOKEN_MANDATORY_LABEL) + SECURITY_MAX_SID_SIZE] = {};
    if (!GetTokenInformation(token, TokenIntegrityLevel, integrity, sizeof(integrity), &bytes))
        return false;
    PSID sid = reinterpret_cast<TOKEN_MANDATORY_LABEL*>(integrity)->Label.Sid;
    if (!IsValidSid(sid) || !*GetSidSubAuthorityCount(sid)) return false;
    DWORD rid = *GetSidSubAuthority(sid, *GetSidSubAuthorityCount(sid)-1);
    if (rid < SECURITY_MANDATORY_MEDIUM_RID || rid >= SECURITY_MANDATORY_HIGH_RID) return false;
    if (GetTokenInformation(token, TokenGroups, nullptr, 0, &bytes) ||
        GetLastError() != ERROR_INSUFFICIENT_BUFFER || !bytes || bytes > 65536) return false;
    std::vector<BYTE> storage(bytes);
    if (!GetTokenInformation(token, TokenGroups, storage.data(), bytes, &bytes)) return false;
    auto* groups = reinterpret_cast<TOKEN_GROUPS*>(storage.data());
    for (DWORD i = 0; i < groups->GroupCount; ++i)
        if (IsWellKnownSid(groups->Groups[i].Sid, WinBuiltinAdministratorsSid) &&
            (groups->Groups[i].Attributes & SE_GROUP_ENABLED)) return false;
    alignas(TOKEN_USER) BYTE user[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE] = {};
    if (!GetTokenInformation(token, TokenUser, user, sizeof(user), &bytes)) return false;
    sid = reinterpret_cast<TOKEN_USER*>(user)->User.Sid;
    return IsValidSid(sid) && !IsWellKnownSid(sid, WinLocalSystemSid) &&
        !IsWellKnownSid(sid, WinLocalServiceSid) && !IsWellKnownSid(sid, WinNetworkServiceSid);
}
// With Admin Approval Mode disabled, an interactive administrator can already
// have a full, unlinked token. This is NOT an elevation path. Require explicit
// system policy, actual token properties, and a matching Explorer logon.
constexpr bool accepts_existing_admin(DWORD enable_lua, TOKEN_ELEVATION_TYPE type,
    bool elevated, DWORD integrity, bool admin_member, bool interactive) {
    return enable_lua == 0 && type == TokenElevationTypeDefault && elevated &&
        integrity == SECURITY_MANDATORY_HIGH_RID && admin_member && interactive;
}

static_assert(accepts_existing_admin(0, TokenElevationTypeDefault, true,
    SECURITY_MANDATORY_HIGH_RID, true, true), "existing unlinked interactive admin");
static_assert(!accepts_existing_admin(1, TokenElevationTypeDefault, true,
    SECURITY_MANDATORY_HIGH_RID, true, true) &&
    !accepts_existing_admin(0, TokenElevationTypeFull, true,
    SECURITY_MANDATORY_HIGH_RID, true, true), "UAC on or split token denied");
static_assert(!accepts_existing_admin(0, TokenElevationTypeDefault, false,
    SECURITY_MANDATORY_HIGH_RID, true, true) &&
    !accepts_existing_admin(0, TokenElevationTypeDefault, true,
    SECURITY_MANDATORY_MEDIUM_RID, true, true) &&
    !accepts_existing_admin(0, TokenElevationTypeDefault, true,
    SECURITY_MANDATORY_HIGH_RID, false, true) &&
    !accepts_existing_admin(0, TokenElevationTypeDefault, true,
    SECURITY_MANDATORY_HIGH_RID, true, false) &&
    !accepts_existing_admin(0, TokenElevationTypeDefault, true,
    SECURITY_MANDATORY_SYSTEM_RID, true, true), "non-admin, noninteractive or wrong integrity denied");

bool existing_admin_token(HANDLE token) {
    DWORD enable_lua = 1, bytes = sizeof(enable_lua);
    if (RegGetValueW(HKEY_LOCAL_MACHINE,
        L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\System",
        L"EnableLUA", RRF_RT_REG_DWORD | RRF_SUBKEY_WOW6464KEY, nullptr,
        &enable_lua, &bytes) != ERROR_SUCCESS || bytes != sizeof(enable_lua) ||
        enable_lua != 0) return false;

    TOKEN_ELEVATION_TYPE type = TokenElevationTypeLimited;
    TOKEN_ELEVATION elevation = {};
    if (!GetTokenInformation(token, TokenElevationType, &type, sizeof(type), &bytes) ||
        !GetTokenInformation(token, TokenElevation, &elevation, sizeof(elevation), &bytes))
        return false;
    alignas(TOKEN_MANDATORY_LABEL) BYTE integrity[
        sizeof(TOKEN_MANDATORY_LABEL) + SECURITY_MAX_SID_SIZE] = {};
    if (!GetTokenInformation(token, TokenIntegrityLevel, integrity, sizeof(integrity), &bytes))
        return false;
    PSID sid = reinterpret_cast<TOKEN_MANDATORY_LABEL*>(integrity)->Label.Sid;
    if (!IsValidSid(sid) || !*GetSidSubAuthorityCount(sid)) return false;
    const DWORD rid = *GetSidSubAuthority(sid, *GetSidSubAuthorityCount(sid)-1);

    if (GetTokenInformation(token, TokenGroups, nullptr, 0, &bytes) ||
        GetLastError() != ERROR_INSUFFICIENT_BUFFER || !bytes || bytes > 65536)
        return false;
    std::vector<BYTE> storage(bytes);
    if (!GetTokenInformation(token, TokenGroups, storage.data(), bytes, &bytes)) return false;
    auto* groups = reinterpret_cast<TOKEN_GROUPS*>(storage.data());
    bool admin_member = false, interactive = false;
    for (DWORD i = 0; i < groups->GroupCount; ++i) {
        const auto& group = groups->Groups[i];
        if (!IsValidSid(group.Sid)) return false;
        if (!(group.Attributes & SE_GROUP_ENABLED) ||
            (group.Attributes & SE_GROUP_USE_FOR_DENY_ONLY)) continue;
        if (IsWellKnownSid(group.Sid, WinBuiltinAdministratorsSid)) admin_member = true;
        if (IsWellKnownSid(group.Sid, WinInteractiveSid)) interactive = true;
    }
    if (!accepts_existing_admin(enable_lua, type, elevation.TokenIsElevated != 0,
        rid, admin_member, interactive)) return false;

    alignas(TOKEN_USER) BYTE user[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE] = {};
    if (!GetTokenInformation(token, TokenUser, user, sizeof(user), &bytes)) return false;
    sid = reinterpret_cast<TOKEN_USER*>(user)->User.Sid;
    return IsValidSid(sid) && !IsWellKnownSid(sid, WinLocalSystemSid) &&
        !IsWellKnownSid(sid, WinLocalServiceSid) && !IsWellKnownSid(sid, WinNetworkServiceSid) &&
        !IsWellKnownSid(sid, WinAnonymousSid);
}

enum class ShellContext { rejected, ordinary, existing_admin };

ShellContext shell_context(HANDLE token) {
    if (ordinary_token(token)) return ShellContext::ordinary;
    if (existing_admin_token(token)) return ShellContext::existing_admin;
    return ShellContext::rejected;
}

bool same_interactive_identity(HANDLE a, HANDLE b) {
    alignas(TOKEN_USER) BYTE ua[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE] = {},
        ub[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE] = {};
    DWORD n = 0, sa = 0, sb = 0;
    TOKEN_STATISTICS ta = {}, tb = {};
    return GetTokenInformation(a, TokenUser, ua, sizeof(ua), &n) &&
        GetTokenInformation(b, TokenUser, ub, sizeof(ub), &n) &&
        EqualSid(reinterpret_cast<TOKEN_USER*>(ua)->User.Sid,
                 reinterpret_cast<TOKEN_USER*>(ub)->User.Sid) &&
        GetTokenInformation(a, TokenSessionId, &sa, sizeof(sa), &n) &&
        GetTokenInformation(b, TokenSessionId, &sb, sizeof(sb), &n) &&
        sa != 0 && sa == sb &&
        GetTokenInformation(a, TokenStatistics, &ta, sizeof(ta), &n) &&
        GetTokenInformation(b, TokenStatistics, &tb, sizeof(tb), &n) &&
        ta.AuthenticationId.HighPart == tb.AuthenticationId.HighPart &&
        ta.AuthenticationId.LowPart == tb.AuthenticationId.LowPart;
}
bool same_shell_context(HANDLE a, HANDLE b) {
    const auto mode = shell_context(a);
    return mode != ShellContext::rejected && shell_context(b) == mode &&
        same_interactive_identity(a, b);
}

bool shell_token(Handle& token, DWORD access) {
    DWORD pid = 0, shell_session = 0, our_session = 0;
    HWND shell = GetShellWindow();
    if (!shell || !GetWindowThreadProcessId(shell, &pid) || !pid ||
        !ProcessIdToSessionId(pid, &shell_session) ||
        !ProcessIdToSessionId(GetCurrentProcessId(), &our_session) ||
        !our_session || shell_session != our_session) return false;
    Handle process;
    process.h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, pid);
    if (!process.h || WaitForSingleObject(process.h, 0) != WAIT_TIMEOUT) return false;
    wchar_t image[MAX_PATH] = {}, windows[MAX_PATH] = {};
    DWORD length = MAX_PATH;
    UINT count = GetWindowsDirectoryW(windows, MAX_PATH);
    if (!count || count >= MAX_PATH ||
        !QueryFullProcessImageNameW(process.h, 0, image, &length) ||
        _wcsicmp(image, (std::wstring(windows)+L"\\explorer.exe").c_str()) != 0 ||
        !OpenProcessToken(process.h, access, &token.h) ||
        shell_context(token.h) == ShellContext::rejected)
        return false;
    DWORD session = 0, bytes = 0;
    DWORD current_pid = 0;
    return GetTokenInformation(token.h, TokenSessionId, &session, sizeof(session), &bytes) &&
        session == our_session && GetWindowThreadProcessId(GetShellWindow(), &current_pid) &&
        current_pid == pid && WaitForSingleObject(process.h, 0) == WAIT_TIMEOUT;
}
ShellContext origin_shell_context() {
    Handle own, shell;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &own.h))
        return ShellContext::rejected;
    const auto mode = shell_context(own.h);
    return mode != ShellContext::rejected && shell_token(shell, TOKEN_QUERY) &&
        shell_context(shell.h) == mode && same_interactive_identity(own.h, shell.h)
        ? mode : ShellContext::rejected;
}

struct WorkerFiles {
    std::wstring dir, exe;
    Handle root_h, app_h, dir_h, exe_h;
};

bool open_signed_worker(const unsigned char* expected_signer, WorkerFiles& files) {
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_PROGRAM_FILES, nullptr,
                               SHGFP_TYPE_CURRENT, buffer))) return false;
    const std::wstring root(buffer);
    if (root.size() < 4 || root[1] != L':' || root[2] != L'\\' ||
        root.find_first_of(L"\\/", 3) != std::wstring::npos ||
        root.substr(3) == L"." || root.substr(3) == L"..") return false;
    const std::wstring drive = root.substr(0, 3);
    wchar_t fs[MAX_PATH] = {};
    if (GetDriveTypeW(drive.c_str()) != DRIVE_FIXED ||
        !GetVolumeInformationW(drive.c_str(), nullptr, 0, nullptr, nullptr,
                               nullptr, fs, MAX_PATH) || _wcsicmp(fs, L"NTFS") != 0)
        return false;
    const std::wstring app = root + L"\\MRDesk";
    files.dir = app + L"\\Updater";
    files.exe = files.dir + L"\\MRDesk-UpdateWorker.exe";
    DWORD volume = 0;
    if (!open_protected(root, true, files.root_h, volume) ||
        !open_protected(app, true, files.app_h, volume) ||
        !open_protected(files.dir, true, files.dir_h, volume) ||
        !open_protected(files.exe, false, files.exe_h, volume)) return false;
    unsigned char actual[32] = {};
    if (mrdesk_verify_authenticode(files.exe.c_str(), files.exe_h.h, actual) != 0 ||
        std::memcmp(actual, expected_signer, sizeof(actual)) != 0) return false;
    return true;
}

}

// Read-only UI readiness observation. No UAC, process creation, gate
// admission or installation authorization. Use the existing publisher
// check and fixed installed path, never accept a UI-provided file name.
extern "C" int mrdesk_worker_ui_probe(const unsigned char* expected_signer) {
    if (!expected_signer) return 1;
    if (!mrdesk::update_deployment::machine_allowed()) return 2;
    WorkerFiles files;
    return open_signed_worker(expected_signer, files) ? 0 : 3;
}

// Returns zero and a real process handle only on successful launch.
// The caller must keep the handle for the worker result; no process-name lookup.
// 2 = cancelled, 1 = refused/unknown. No installation permission is conveyed.
extern "C" int mrdesk_elevate_worker(const wchar_t* version,
    const unsigned char* expected_signer, HANDLE* process) {
    if (!process) return 1;
    *process = nullptr;
    if (!version_arg(version) || !expected_signer) return 3;
    const auto origin = origin_shell_context();
    if (origin == ShellContext::rejected) return 3;
    WorkerFiles files;
    if (!open_signed_worker(expected_signer, files)) return 4;
    // Only a canonical numeric version crosses the privilege boundary.
    // The eventual worker must independently fetch/verify the signed release.
    const std::wstring args = std::wstring(L"--mrdesk-ui-version ") + version;
    if (origin == ShellContext::existing_admin) {
        // No additional privilege or alternate token: the fixed, verified
        // worker inherits the already administrative interactive caller.
        // Recheck after the potentially slow signature validation.
        if (origin_shell_context() != ShellContext::existing_admin) return 3;
        std::wstring command = L"\"" + files.exe + L"\" " + args;
        STARTUPINFOW startup = {};
        startup.cb = sizeof(startup);
        startup.dwFlags = STARTF_USESHOWWINDOW;
        startup.wShowWindow = SW_HIDE;
        PROCESS_INFORMATION child = {};
        if (!CreateProcessW(files.exe.c_str(), &command[0], nullptr, nullptr,
                FALSE, CREATE_NO_WINDOW, nullptr, files.dir.c_str(),
                &startup, &child)) {
            const DWORD error = GetLastError();
            return error && error <= 0x7fffffffUL ? -static_cast<int>(error) : 5;
        }
        CloseHandle(child.hThread);
        *process = child.hProcess;
        return 0;
    }
    SHELLEXECUTEINFOW launch = {};
    launch.cbSize = sizeof(launch);
    launch.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
    launch.lpVerb = L"runas";
    launch.lpFile = files.exe.c_str();
    launch.lpParameters = args.c_str();
    launch.lpDirectory = files.dir.c_str();
    // Interactive launcher has no useful console; runtime owns its UI.
    launch.nShow = SW_HIDE;
    if (!ShellExecuteExW(&launch)) {
        const DWORD error = GetLastError();
        if (error == ERROR_CANCELLED) return 2;
        // Diagnostic build only: carry the original Win32 error across RAII cleanup.
        return error && error <= 0x7fffffffUL ? -static_cast<int>(error) : 5;
    }
    if (!launch.hProcess || launch.hProcess == INVALID_HANDLE_VALUE) return 6;
    *process = launch.hProcess;
    return 0;
}

// Additional worker-side check. The launcher's held file signature check
// precedes process creation; this verifies the worker's own protected path
// and current on-disk publisher again, not arbitrary caller-supplied paths.
extern "C" int mrdesk_validate_worker_self(const unsigned char* expected_signer) {
    if (!expected_signer) return 1;
    WorkerFiles files;
    if (!open_signed_worker(expected_signer, files)) return 1;
    wchar_t module[MAX_PATH] = {};
    const DWORD length = GetModuleFileNameW(nullptr, module, MAX_PATH);
    if (!length || length >= MAX_PATH ||
        _wcsicmp(module, files.exe.c_str()) != 0) return 1;
    return 0;
}


// Read-only diagnostic guard for the Windows Installer cache. A registered
// LocalPackage value is not inherently trusted: allow only the fixed system
// Windows\Installer directory and a hexadecimal MSI leaf. No repair, copying,
// execution or ACL modification. A cached MSI is not an approved release.
extern "C" int mrdesk_open_cached_package(const wchar_t* registered,
    HANDLE* windows_out, HANDLE* dir_out, HANDLE* file_out) {
    if (!registered || !windows_out || !dir_out || !file_out ||
        windows_out == dir_out || windows_out == file_out || dir_out == file_out)
        return 1;
    *windows_out = *dir_out = *file_out = INVALID_HANDLE_VALUE;
    wchar_t buffer[MAX_PATH] = {};
    const UINT len = GetSystemWindowsDirectoryW(buffer, MAX_PATH);
    if (!len || len >= MAX_PATH) return 1;
    const std::wstring root(buffer), path(registered);
    if (root.size() < 4 || root[1] != L':' || root[2] != L'\\' ||
        root.find_first_of(L"\\/", 3) != std::wstring::npos) return 1;
    const std::wstring drive = root.substr(0, 3);
    wchar_t fs[MAX_PATH] = {};
    if (GetDriveTypeW(drive.c_str()) != DRIVE_FIXED ||
        !GetVolumeInformationW(drive.c_str(), nullptr, 0, nullptr, nullptr,
            nullptr, fs, MAX_PATH) || _wcsicmp(fs, L"NTFS") != 0) return 1;
    const std::wstring dir = root + L"\\Installer", prefix = dir + L"\\";
    if (path.size() <= prefix.size() || path.size() >= MAX_PATH ||
        _wcsnicmp(path.c_str(), prefix.c_str(), prefix.size()) != 0) return 1;
    const std::wstring leaf = path.substr(prefix.size());
    if (leaf.size() < 5 || leaf.size() > 36 ||
        leaf.find_first_not_of(L"0123456789abcdefABCDEF") != leaf.size() - 4 ||
        _wcsicmp(leaf.c_str() + leaf.size() - 4, L".msi") != 0) return 1;
    Handle windows, installer, file;
    DWORD volume = 0;
    if (!open_protected(root, true, windows, volume) ||
        !open_protected(dir, true, installer, volume) ||
        !open_protected(prefix + leaf, false, file, volume)) return 2;
    LARGE_INTEGER size = {};
    if (!GetFileSizeEx(file.h, &size) || size.QuadPart <= 0 ||
        size.QuadPart > 500LL * 1024 * 1024) return 2;
    *windows_out = windows.h; windows.h = INVALID_HANDLE_VALUE;
    *dir_out = installer.h; installer.h = INVALID_HANDLE_VALUE;
    *file_out = file.h; file.h = INVALID_HANDLE_VALUE;
    return 0;
}


extern "C" int mrdesk_worker_copy_prepare(HANDLE, HANDLE*, HANDLE*, HANDLE*,
    wchar_t*, unsigned int);
extern "C" int mrdesk_worker_copy_open(HANDLE*, HANDLE*, HANDLE*, wchar_t*, unsigned int);

namespace {
bool same_bytes(HANDLE a, HANDLE b) {
    LARGE_INTEGER x = {}, y = {}, zero = {};
    if (!GetFileSizeEx(a, &x) || !GetFileSizeEx(b, &y) ||
        x.QuadPart <= 0 || x.QuadPart != y.QuadPart ||
        x.QuadPart > 500LL * 1024 * 1024 ||
        !SetFilePointerEx(a, zero, nullptr, FILE_BEGIN) ||
        !SetFilePointerEx(b, zero, nullptr, FILE_BEGIN)) return false;
    unsigned char left[32768], right[32768];
    LONGLONG remaining = x.QuadPart;
    while (remaining > 0) {
        const DWORD want = remaining < sizeof(left) ?
            static_cast<DWORD>(remaining) : static_cast<DWORD>(sizeof(left));
        DWORD n = 0, m = 0;
        if (!ReadFile(a, left, want, &n, nullptr) || n != want ||
            !ReadFile(b, right, want, &m, nullptr) || m != want ||
            std::memcmp(left, right, want) != 0) return false;
        remaining -= want;
    }
    return SetFilePointerEx(a, zero, nullptr, FILE_BEGIN) &&
        SetFilePointerEx(b, zero, nullptr, FILE_BEGIN);
}

bool approved_copy(const wchar_t* path, HANDLE file, const unsigned char* signer) {
    unsigned char actual[32] = {};
    return signer && mrdesk_verify_authenticode(path, file, actual) == 0 &&
        std::memcmp(actual, signer, sizeof(actual)) == 0;
}
}

// Preparation only: no subprocess, gate transfer, MSI or deletion.
// Caller must already own the exclusive Gate V3 lease and supply the
// compile-time approved publisher. Never copy an arbitrary caller path.
extern "C" int mrdesk_prepare_worker_runtime(const unsigned char* signer,
    HANDLE* root_out, HANDLE* dir_out, HANDLE* file_out,
    wchar_t* path_out, unsigned int capacity) {
    if (!signer || !root_out || !dir_out || !file_out || !path_out || !capacity ||
        root_out == dir_out || root_out == file_out || dir_out == file_out) return 1;
    *root_out = *dir_out = *file_out = INVALID_HANDLE_VALUE;
    path_out[0] = 0;
    WorkerFiles installed;
    if (!open_signed_worker(signer, installed)) return 1;
    wchar_t module[MAX_PATH] = {};
    const DWORD length = GetModuleFileNameW(nullptr, module, MAX_PATH);
    if (!length || length >= MAX_PATH || _wcsicmp(module, installed.exe.c_str()) != 0)
        return 1;
    Handle root, dir, file;
    wchar_t runtime[MAX_PATH] = {};
    if (mrdesk_worker_copy_prepare(installed.exe_h.h, &root.h, &dir.h,
        &file.h, runtime, MAX_PATH) != 0) return 2;
    if (!same_bytes(installed.exe_h.h, file.h) ||
        !approved_copy(runtime, file.h, signer)) return 3;
    const size_t n = wcslen(runtime);
    if (!n || n >= capacity) return 3;
    for (size_t i = 0; i <= n; ++i) path_out[i] = runtime[i];
    *root_out = root.h; root.h = INVALID_HANDLE_VALUE;
    *dir_out = dir.h; dir.h = INVALID_HANDLE_VALUE;
    *file_out = file.h; file.h = INVALID_HANDLE_VALUE;
    return 0;
}

// Independent runtime identity diagnostic for a future handoff. Does not
// authorize an installation and does not adopt a preexisting run directory.
extern "C" int mrdesk_validate_runtime_worker_self(const unsigned char* signer) {
    if (!signer) return 1;
    Handle root, dir, file;
    wchar_t runtime[MAX_PATH] = {}, module[MAX_PATH] = {};
    if (mrdesk_worker_copy_open(&root.h, &dir.h, &file.h,
            runtime, MAX_PATH) != 0) return 1;
    const DWORD length = GetModuleFileNameW(nullptr, module, MAX_PATH);
    if (!length || length >= MAX_PATH || _wcsicmp(module, runtime) != 0 ||
        !approved_copy(runtime, file.h, signer)) return 1;
    WorkerFiles installed;
    if (!open_signed_worker(signer, installed) ||
        !same_bytes(installed.exe_h.h, file.h)) return 1;
    return 0;
}


#ifdef MRDESK_WORKER_RUST_BRIDGE
extern "C" int mrdesk_cleanup_verified_runtime(HANDLE, HANDLE, HANDLE, HANDLE, HANDLE);
extern "C" int mrdesk_runtime_directory_absent(HANDLE, HANDLE);

// Cleanup can be attempted only by the authenticated installed Worker,
// not by the executing temporary copy. The fixed old runtime must still
// have an approved publisher. The native cleanup primitive also requires
// an absent marker and an exclusive file reopen, which can fail while the
// executable is in use. Never kill or schedule deletion of a process.
extern "C" int mrdesk_cleanup_old_runtime(HANDLE gate_root, HANDLE gate_dir,
    const unsigned char* signer) {
    if (!signer || mrdesk_validate_worker_self(signer) != 0) return 1;
    Handle root, dir, file;
    wchar_t path[MAX_PATH] = {}, module[MAX_PATH] = {};
    if (mrdesk_runtime_directory_absent(gate_root, gate_dir) == 1) return 0;
    if (mrdesk_worker_copy_open(&root.h, &dir.h, &file.h, path, MAX_PATH) != 0)
        return 1;
    const DWORD length = GetModuleFileNameW(nullptr, module, MAX_PATH);
    if (!length || length >= MAX_PATH || _wcsicmp(module, path) == 0 ||
        !approved_copy(path, file.h, signer)) return 1;
    HANDLE owned_dir = dir.h, owned_file = file.h;
    dir.h = file.h = INVALID_HANDLE_VALUE;
    return mrdesk_cleanup_verified_runtime(gate_root, gate_dir, root.h,
        owned_dir, owned_file);
}
#endif

// Diagnostic handoff only. The parent holds its exclusive gate until launch
// returns, then exits. The child waits on an inherited process handle and
// acquires its OWN exclusive admission before repeating all checks. Windows
// byte-range locks are not transferred to the child. No transaction marker,
// service stop or installer action is permitted during this handoff.
extern "C" int mrdesk_launch_worker_runtime(const wchar_t* requested,
    const unsigned char* signer, int interactive) {
    if (!version_arg(requested) || !signer) return 1;
    Handle root, dir, file;
    wchar_t path[MAX_PATH] = {};
    if (mrdesk_prepare_worker_runtime(signer, &root.h, &dir.h, &file.h,
            path, MAX_PATH) != 0) return 2;
    Handle parent;
    const HANDLE self = GetCurrentProcess();
    if (!DuplicateHandle(self, self, self, &parent.h,
            SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, TRUE, 0)) return 3;
    SIZE_T bytes = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &bytes);
    if (!bytes || bytes > 65536) return 3;
    std::vector<unsigned char> storage(bytes);
    auto* attrs = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage.data());
    if (!InitializeProcThreadAttributeList(attrs, 1, 0, &bytes)) return 3;
    struct AttrGuard {
        LPPROC_THREAD_ATTRIBUTE_LIST p;
        ~AttrGuard() { DeleteProcThreadAttributeList(p); }
    } cleanup{attrs};
    if (!UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
            &parent.h, sizeof(parent.h), nullptr, nullptr)) return 3;

    const std::wstring executable(path);
    const auto slash = executable.find_last_of(L'\\');
    if (slash == std::wstring::npos) return 3;
    const std::wstring directory = executable.substr(0, slash);
    std::wstring args = L"\"" + executable + (interactive == 1 ?
        L"\" --mrdesk-runtime-ui-version " : L"\" --mrdesk-runtime-version ") +
        requested + L" " + std::to_wstring(
            static_cast<unsigned long long>(reinterpret_cast<ULONG_PTR>(parent.h)));
    STARTUPINFOEXW startup = {};
    startup.StartupInfo.cb = sizeof(startup);
    startup.lpAttributeList = attrs;
    PROCESS_INFORMATION process = {};
    if (!CreateProcessW(executable.c_str(), &args[0], nullptr, nullptr, TRUE,
            EXTENDED_STARTUPINFO_PRESENT | (interactive == 1 ? CREATE_NO_WINDOW : 0),
            nullptr, directory.c_str(),
            &startup.StartupInfo, &process)) return 4;
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    // The parent must exit immediately on success. A success here only means
    // process creation; no child verification or update result is conveyed.
    return 0;
}

// The handle is a synchronization input, not a credential. The child must
// independently authenticate itself, re-acquire the gate and re-fetch the
// signed manifest. No caller-provided PID or path is used.
extern "C" int mrdesk_wait_worker_origin(ULONG_PTR inherited) {
    const HANDLE parent = reinterpret_cast<HANDLE>(inherited);
    if (!parent || parent == INVALID_HANDLE_VALUE) return 1;
    const DWORD pid = GetProcessId(parent);
    if (!pid || pid == GetCurrentProcessId()) return 1;
    if (WaitForSingleObject(parent, 30000) != WAIT_OBJECT_0) return 2;
    CloseHandle(parent);
    return 0;
}


namespace {
// Keep every ancestor and the original read-only file handle pinned until
// the caller finishes hashing. No writable handle or directory traversal
// outside the fixed technician installation is returned.
struct PayloadReadGuard {
    std::vector<std::unique_ptr<Handle>> directories;
    Handle file;
};

bool safe_payload_part(const std::wstring& part) {
    if (part.empty() || part.size() > 255 || part == L"." || part == L".." ||
        part.back() == L' ' || part.back() == L'.') return false;
    for (wchar_t ch : part)
        if (ch < 32 || ch > 126 || wcschr(L"<>:\"/\\|?*", ch)) return false;
    std::wstring base = part.substr(0, part.find(L'.'));
    while (!base.empty() && base.back() == L' ') base.pop_back();
    if (_wcsicmp(base.c_str(), L"CON") == 0 || _wcsicmp(base.c_str(), L"PRN") == 0 ||
        _wcsicmp(base.c_str(), L"AUX") == 0 || _wcsicmp(base.c_str(), L"NUL") == 0)
        return false;
    return !(base.size() == 4 &&
        (_wcsnicmp(base.c_str(), L"COM", 3) == 0 ||
         _wcsnicmp(base.c_str(), L"LPT", 3) == 0) &&
        base[3] >= L'1' && base[3] <= L'9');
}

bool exact_leaf(const std::wstring& path, const std::wstring& leaf) {
    WIN32_FIND_DATAW data = {};
    HANDLE search = FindFirstFileW(path.c_str(), &data);
    if (search == INVALID_HANDLE_VALUE) return false;
    FindClose(search);
    // Reject an alternate 8.3 name rather than hash a different catalog path.
    return _wcsicmp(data.cFileName, leaf.c_str()) == 0;
}

bool pin_directory(PayloadReadGuard& guard, const std::wstring& path, DWORD& volume) {
    auto h = std::make_unique<Handle>();
    if (!open_protected(path, true, *h, volume)) return false;
    guard.directories.push_back(std::move(h));
    return true;
}
}

// Input comes only from the parsed authenticated catalog, never from an
// external command. Validate it again at the native boundary. Returned file
// is a duplicate owned by Rust; guard owns the original and every ancestor.
extern "C" int mrdesk_open_installed_payload(const wchar_t* relative,
    HANDLE* file_out, void** guard_out) {
    if (!file_out || !guard_out) return 1;
    *file_out = INVALID_HANDLE_VALUE;
    *guard_out = nullptr;
    if (!relative) return 1;
    const size_t length = wcsnlen_s(relative, 221);
    if (!length || length > 220) return 1;
    const std::wstring rel(relative, length);
    std::vector<std::wstring> parts;
    size_t start = 0;
    for (;;) {
        const size_t end = rel.find(L'/', start);
        auto part = rel.substr(start, end == std::wstring::npos ? end : end - start);
        if (!safe_payload_part(part) || parts.size() >= 17) return 1;
        parts.push_back(std::move(part));
        if (end == std::wstring::npos) break;
        start = end + 1;
    }

    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_PROGRAM_FILES, nullptr,
            SHGFP_TYPE_CURRENT, buffer))) return 2;
    std::wstring path(buffer);
    if (path.size() < 4 || path[1] != L':' || path[2] != L'\\' ||
        path.find_first_of(L"\\/", 3) != std::wstring::npos) return 2;
    const std::wstring drive = path.substr(0, 3);
    wchar_t fs[MAX_PATH] = {};
    if (GetDriveTypeW(drive.c_str()) != DRIVE_FIXED ||
        !GetVolumeInformationW(drive.c_str(), nullptr, 0, nullptr, nullptr,
            nullptr, fs, MAX_PATH) || _wcsicmp(fs, L"NTFS") != 0) return 2;
    auto guard = std::make_unique<PayloadReadGuard>();
    DWORD volume = 0;
    if (!pin_directory(*guard, path, volume)) return 2;
    path += L"\\MRDesk";
    if (!pin_directory(*guard, path, volume) || !exact_leaf(path, L"MRDesk")) return 2;
    for (size_t i = 0; i < parts.size(); ++i) {
        path += L"\\" + parts[i];
        if (path.size() >= MAX_PATH) return 2;
        if (i + 1 < parts.size()) {
            if (!pin_directory(*guard, path, volume) || !exact_leaf(path, parts[i])) return 2;
        } else if (!open_protected(path, false, guard->file, volume) ||
                   !exact_leaf(path, parts[i])) return 2;
    }
    HANDLE duplicate = INVALID_HANDLE_VALUE;
    if (!DuplicateHandle(GetCurrentProcess(), guard->file.h, GetCurrentProcess(),
            &duplicate, 0, FALSE, DUPLICATE_SAME_ACCESS)) return 3;
    *file_out = duplicate;
    *guard_out = guard.release();
    return 0;
}

extern "C" void mrdesk_close_installed_payload(void* guard) {
    delete static_cast<PayloadReadGuard*>(guard);
}


namespace {
struct PayloadTreeGuard {
    std::vector<std::unique_ptr<Handle>> objects;
};
struct FindGuard {
    HANDLE h = INVALID_HANDLE_VALUE;
    ~FindGuard() { if (h != INVALID_HANDLE_VALUE) FindClose(h); }
};

bool tree_pin(PayloadTreeGuard& guard, const std::wstring& path,
    bool directory, DWORD& volume) {
    if (guard.objects.size() >= 16386) return false;
    auto h = std::make_unique<Handle>();
    if (!open_protected(path, directory, *h, volume)) return false;
    guard.objects.push_back(std::move(h));
    return true;
}

bool scan_payload_tree(const std::wstring& path, const std::wstring& relative,
    unsigned depth, DWORD volume, PayloadTreeGuard& guard,
    std::wstring& listing, unsigned capacity, unsigned& files) {
    if (depth > 17 || path.size() + 2 >= MAX_PATH) return false;
    WIN32_FIND_DATAW data = {};
    FindGuard search;
    search.h = FindFirstFileW((path + L"\\*").c_str(), &data);
    if (search.h == INVALID_HANDLE_VALUE)
        return GetLastError() == ERROR_FILE_NOT_FOUND;
    do {
        const std::wstring leaf(data.cFileName);
        if (leaf == L"." || leaf == L"..") continue;
        if (!safe_payload_part(leaf) ||
            (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) return false;
        const bool directory = (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        const std::wstring child = path + L"\\" + leaf;
        const std::wstring rel = relative.empty() ? leaf : relative + L"/" + leaf;
        if (rel.size() > 220 || child.size() >= MAX_PATH ||
            (!directory && ++files > 8192) ||
            !tree_pin(guard, child, directory, volume) ||
            !exact_leaf(child, leaf)) return false;
        // Newline is impossible in safe_payload_part. Trailing slash denotes
        // directories, including empty directories. Reject unknown nodes.
        const size_t need = rel.size() + (directory ? 2 : 1);
        if (listing.size() + need > capacity) return false;
        listing += rel;
        if (directory) listing += L'/';
        listing += L'\n';
        if (directory && !scan_payload_tree(child, rel, depth + 1, volume,
                guard, listing, capacity, files)) return false;
    } while (FindNextFileW(search.h, &data));
    return GetLastError() == ERROR_NO_MORE_FILES;
}
}

// Read-only inventory under the fixed installation root. The caller owns
// the returned guard until the integrity decision is complete. This denies
// ordinary write/delete access to opened files; it is not a filesystem
// snapshot or protection against a privileged administrator adding files.
extern "C" int mrdesk_scan_installed_payload(wchar_t* output, unsigned capacity,
    unsigned* written, void** guard_out) {
    if (!written || !guard_out) return 1;
    *written = 0;
    *guard_out = nullptr;
    if (!output || !capacity || capacity > 4u * 1024u * 1024u) return 1;
    wchar_t buffer[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_PROGRAM_FILES, nullptr,
            SHGFP_TYPE_CURRENT, buffer))) return 2;
    std::wstring root(buffer);
    if (root.size() < 4 || root[1] != L':' || root[2] != L'\\' ||
        root.find_first_of(L"\\/", 3) != std::wstring::npos) return 2;
    const std::wstring drive = root.substr(0, 3);
    wchar_t fs[MAX_PATH] = {};
    if (GetDriveTypeW(drive.c_str()) != DRIVE_FIXED ||
        !GetVolumeInformationW(drive.c_str(), nullptr, 0, nullptr, nullptr,
            nullptr, fs, MAX_PATH) || _wcsicmp(fs, L"NTFS") != 0) return 2;
    auto guard = std::make_unique<PayloadTreeGuard>();
    DWORD volume = 0;
    const std::wstring app = root + L"\\MRDesk";
    if (!tree_pin(*guard, root, true, volume) ||
        !tree_pin(*guard, app, true, volume) || !exact_leaf(app, L"MRDesk")) return 2;
    std::wstring listing;
    unsigned files = 0;
    if (!scan_payload_tree(app, L"", 0, volume, *guard, listing, capacity, files) ||
        !files || listing.empty()) return 3;
    for (size_t i = 0; i < listing.size(); ++i) output[i] = listing[i];
    *written = static_cast<unsigned>(listing.size());
    *guard_out = guard.release();
    return 0;
}

extern "C" void mrdesk_close_payload_tree(void* guard) {
    delete static_cast<PayloadTreeGuard*>(guard);
}


#ifdef MRDESK_WORKER_RUST_BRIDGE
extern "C" int mrdesk_worker_transaction_lab();
extern "C" int mrdesk_gate_query_ui_ready(DWORD);
extern "C" int mrdesk_gate_query_participant(DWORD);

namespace {
// Preserve the original ordinary-shell path, including credential elevation
// under UAC. In the disabled-policy case the worker must already be running
// in the very same administrative interactive logon as the shell.
bool reopen_context_allowed(HANDLE token) {
    const auto mode = shell_context(token);
    if (mode == ShellContext::ordinary) return true;
    if (mode != ShellContext::existing_admin) return false;
    Handle own;
    return OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &own.h) &&
        same_shell_context(token, own.h);
}
}

// Capture before closing any UI. No token handle or account name comes from
// the caller. The shell must still have the same logon identity at relaunch.
extern "C" int mrdesk_worker_capture_reopen_token(HANDLE* output) {
    if (!output) return 1;
    *output = INVALID_HANDLE_VALUE;
    if (mrdesk_worker_transaction_lab() != 1) return 1;
    // Identity observation only; no right to assign or duplicate this token.
    Handle shell;
    if (!shell_token(shell, TOKEN_QUERY) || !reopen_context_allowed(shell.h)) return 2;
    *output = shell.h;
    shell.h = INVALID_HANDLE_VALUE;
    return 0;
}

namespace {
// Use the desktop shell's automation object, not ShellExecute in the
// elevated worker. No caller-supplied program, arguments or verb.
template<class T> struct ComRef {
    T* p = nullptr;
    ~ComRef() { if (p) p->Release(); }
};
struct AutoVariant {
    VARIANT v = {};
    ~AutoVariant() { VariantClear(&v); }
    bool set(const wchar_t* s) {
        v.vt = VT_BSTR;
        v.bstrVal = SysAllocString(s);
        return v.bstrVal != nullptr;
    }
};
HRESULT request_shell_open(HANDLE token, const std::wstring& exe,
    const std::wstring& dir, FILETIME& not_before) {
    const HRESULT initialized = CoInitializeEx(nullptr,
        COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    if (FAILED(initialized)) return initialized;
    struct Apartment { ~Apartment() { CoUninitialize(); } } apartment;
    ComRef<IShellWindows> windows;
    HRESULT hr = CoCreateInstance(CLSID_ShellWindows, nullptr,
        CLSCTX_LOCAL_SERVER, IID_PPV_ARGS(&windows.p));
    if (FAILED(hr) || !windows.p) return FAILED(hr) ? hr : E_NOINTERFACE;
    VARIANT location = {}, root = {};
    location.vt = VT_I4;
    location.lVal = CSIDL_DESKTOP;
    long desktop_hwnd = 0;
    ComRef<IDispatch> desktop;
    hr = windows.p->FindWindowSW(&location, &root, SWC_DESKTOP,
        &desktop_hwnd, SWFO_NEEDDISPATCH, &desktop.p);
    if (FAILED(hr) || !desktop.p) return FAILED(hr) ? hr : E_FAIL;
    DWORD desktop_pid = 0, shell_pid = 0;
    const HWND desktop_window = reinterpret_cast<HWND>(LongToHandle(desktop_hwnd));
    if (!GetWindowThreadProcessId(desktop_window, &desktop_pid) ||
        !GetWindowThreadProcessId(GetShellWindow(), &shell_pid) ||
        !desktop_pid || desktop_pid != shell_pid) return E_ACCESSDENIED;
    ComRef<IServiceProvider> provider;
    hr = desktop.p->QueryInterface(IID_PPV_ARGS(&provider.p));
    if (FAILED(hr) || !provider.p) return FAILED(hr) ? hr : E_NOINTERFACE;
    ComRef<IShellBrowser> browser;
    hr = provider.p->QueryService(SID_STopLevelBrowser, IID_PPV_ARGS(&browser.p));
    if (FAILED(hr) || !browser.p) return FAILED(hr) ? hr : E_NOINTERFACE;
    ComRef<IShellView> view;
    hr = browser.p->QueryActiveShellView(&view.p);
    if (FAILED(hr) || !view.p) return FAILED(hr) ? hr : E_NOINTERFACE;
    ComRef<IDispatch> background;
    hr = view.p->GetItemObject(SVGIO_BACKGROUND, IID_PPV_ARGS(&background.p));
    if (FAILED(hr) || !background.p) return FAILED(hr) ? hr : E_NOINTERFACE;
    ComRef<IShellFolderViewDual> folder;
    hr = background.p->QueryInterface(IID_PPV_ARGS(&folder.p));
    if (FAILED(hr) || !folder.p) return FAILED(hr) ? hr : E_NOINTERFACE;
    ComRef<IDispatch> application;
    hr = folder.p->get_Application(&application.p);
    if (FAILED(hr) || !application.p) return FAILED(hr) ? hr : E_NOINTERFACE;
    ComRef<IShellDispatch2> dispatch;
    hr = application.p->QueryInterface(IID_PPV_ARGS(&dispatch.p));
    if (FAILED(hr) || !dispatch.p) return FAILED(hr) ? hr : E_NOINTERFACE;
    AutoVariant file, arguments, directory, operation;
    if (!file.set(exe.c_str()) || !arguments.set(L"") ||
        !directory.set(dir.c_str()) || !operation.set(L"open")) return E_OUTOFMEMORY;
    VARIANT show = {};
    show.vt = VT_I4;
    show.lVal = SW_SHOWNORMAL;
    // Recheck the original shell identity and token mode before the request.
    Handle current;
    DWORD current_pid = 0;
    if (!shell_token(current, TOKEN_QUERY) || !same_shell_context(token, current.h) ||
        !GetWindowThreadProcessId(GetShellWindow(), &current_pid) || current_pid != desktop_pid)
        return E_ACCESSDENIED;
    GetSystemTimeAsFileTime(&not_before);
    return dispatch.p->ShellExecute(file.v.bstrVal, arguments.v, directory.v,
        operation.v, show);
}

// ShellExecute returns no trusted process handle. Observe a newly created
// window owner, pin its process and independently verify identity and readiness.
struct VisibleWindow {
    HANDLE token;
    const std::wstring* exe;
    FILETIME not_before;
    bool found;
};
BOOL CALLBACK find_reopened_window(HWND hwnd, LPARAM param) {
    auto* state = reinterpret_cast<VisibleWindow*>(param);
    DWORD pid = 0;
    if (!GetWindowThreadProcessId(hwnd, &pid) || !pid ||
        !IsWindowVisible(hwnd) || GetWindow(hwnd, GW_OWNER)) return TRUE;
    wchar_t title[128] = {};
    if (GetWindowTextW(hwnd, title, _countof(title)) <= 0 ||
        _wcsicmp(title, L"MRDesk") != 0) return TRUE;
    Handle process, actual;
    process.h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, pid);
    if (!process.h || WaitForSingleObject(process.h, 0) != WAIT_TIMEOUT) return TRUE;
    FILETIME created = {}, exited = {}, kernel = {}, user = {};
    wchar_t image[MAX_PATH] = {};
    DWORD length = MAX_PATH;
    if (!GetProcessTimes(process.h, &created, &exited, &kernel, &user) ||
        CompareFileTime(&created, &state->not_before) < 0 ||
        !QueryFullProcessImageNameW(process.h, 0, image, &length) ||
        _wcsicmp(image, state->exe->c_str()) != 0 ||
        !OpenProcessToken(process.h, TOKEN_QUERY, &actual.h) ||
        !same_shell_context(state->token, actual.h))
        return TRUE;
    DWORD current_pid = 0;
    if (mrdesk_gate_query_participant(pid) == 0 && mrdesk_gate_query_ui_ready(pid) == 0 &&
        GetWindowThreadProcessId(hwnd, &current_pid) && current_pid == pid &&
        IsWindowVisible(hwnd) && WaitForSingleObject(process.h, 0) == WAIT_TIMEOUT) {
        state->found = true;
        return FALSE;
    }
    return TRUE;
}
}

// Caller retains the authenticated installed payload tree and releases its
// Gate before this presentation-only action. No fallback to the Worker's token.
extern "C" int mrdesk_worker_reopen(HANDLE token) {
    if (mrdesk_worker_transaction_lab() != 1 || !token || token == INVALID_HANDLE_VALUE ||
        !reopen_context_allowed(token)) return 1;
    Handle shell;
    if (!shell_token(shell, TOKEN_QUERY) || !same_shell_context(token, shell.h)) return 2;
    wchar_t root[MAX_PATH] = {};
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_PROGRAM_FILES, nullptr,
        SHGFP_TYPE_CURRENT, root))) return 3;
    const std::wstring dir = std::wstring(root)+L"\\MRDesk";
    const std::wstring exe = dir+L"\\MRDesk.exe";
    Handle file;
    DWORD volume = 0;
    if (!open_protected(exe, false, file, volume)) return 3;
    FILETIME not_before = {};
    const HRESULT requested = request_shell_open(token, exe, dir, not_before);
    mrdesk_worker_ui_metric(18, static_cast<DWORD>(requested));
    if (requested != S_OK) return 5;
    const ULONGLONG start_time = GetTickCount64();
    do {
        Handle current;
        if (!shell_token(current, TOKEN_QUERY) ||
            !same_shell_context(token, current.h)) return 2;
        VisibleWindow visible{token, &exe, not_before, false};
        EnumWindows(find_reopened_window, reinterpret_cast<LPARAM>(&visible));
        if (visible.found) return 0;
        Sleep(200);
    } while (GetTickCount64() - start_time < 30000ULL);
    // Do not kill or retry the new process. It may become ready later.
    return 8;
}
#endif
