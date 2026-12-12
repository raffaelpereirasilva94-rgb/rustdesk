// Machine-wide, nonblocking file-range locks. Only a separately invoked
// administrator provisioning tool may create the gate. The updater never
// creates, repairs, replaces, or changes ACLs on existing gate objects.
#include <windows.h>
#include <shlobj.h>
#include <aclapi.h>
#include <sddl.h>
#include <string>
#include <cwchar>
#include <cstdio>
#include <cstdlib>
#include <cerrno>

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
    // Include directory data access so omitting FILE_SHARE_DELETE is effective.
    out.value = CreateFileW(path.c_str(), access | FILE_LIST_DIRECTORY, kShare, nullptr, OPEN_EXISTING,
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

bool administrator() {
    BOOL elevated = FALSE;
    SID_IDENTIFIER_AUTHORITY nt = SECURITY_NT_AUTHORITY;
    PSID administrators = nullptr;
    if (!AllocateAndInitializeSid(&nt, 2, SECURITY_BUILTIN_DOMAIN_RID,
            DOMAIN_ALIAS_RID_ADMINS, 0, 0, 0, 0, 0, 0, &administrators))
        return false;
    const BOOL member = CheckTokenMembership(nullptr, administrators, &elevated);
    FreeSid(administrators);
    return member && elevated;
}

#ifdef MRDESK_GATE_TOOL
bool provision() {
    if (!administrator()) return false;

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

// Admission callers must own the root, directory and file handles returned
// by mrdesk_gate_open throughout this call and throughout the resulting lease.
// Check the fixed marker only AFTER taking the range lock. An installer must
// create its marker while holding the exclusive lease, before invoking MSI.
// Unknown state fails closed. Raw try_lock remains for isolated fixture tests
// and future explicitly elevated recovery (not an installation permit).
extern "C" int mrdesk_gate_try_admission(HANDLE file, int exclusive) {
    const int result = mrdesk_gate_try_lock(file, exclusive);
    if (result != 0) return result;
    std::wstring root, dir, lock_path;
    if (paths(root, dir, lock_path)) {
        const std::wstring pending = dir + L"\\install.pending";
        Handle marker;
        marker.value = CreateFileW(pending.c_str(), FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
            OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT |
            FILE_FLAG_BACKUP_SEMANTICS, nullptr);
        if (marker.value == INVALID_HANDLE_VALUE &&
            GetLastError() == ERROR_FILE_NOT_FOUND) return 0;
        // A present object (including a directory or reparse point), access
        // denied, or any ambiguous result is never treated as absence.
    }
    mrdesk_gate_unlock(file);
    return 3;
}

namespace {
// Diagnostic protocol only. A local process may deny availability, but no
// response grants an installation permit. Each reply contains the identity of
// the gate file actually opened and validated by the responding process.
struct GateReply {
    DWORD protocol;
    DWORD volume;
    DWORD index_high;
    DWORD index_low;
};

std::wstring participant_pipe(DWORD pid) {
    return L"\\\\.\\pipe\\MRDesk-UpdateGate-v2-" + std::to_wstring(pid);
}

bool gate_reply(Handle& root, Handle& dir, Handle& file, GateReply& reply) {
    if (mrdesk_gate_open(&root.value, &dir.value, &file.value) != 0) return false;
    BY_HANDLE_FILE_INFORMATION metadata = {};
    if (!GetFileInformationByHandle(file.value, &metadata)) return false;
    reply = {2, metadata.dwVolumeSerialNumber, metadata.nFileIndexHigh,
        metadata.nFileIndexLow};
    return true;
}

bool same_reply(const GateReply& a, const GateReply& b) {
    return a.protocol == b.protocol && a.volume == b.volume &&
        a.index_high == b.index_high && a.index_low == b.index_low;
}

template <typename Reply>
bool read_reply(HANDLE pipe, Reply& reply) {
    Handle event;
    event.value = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!event.value) { event.value = INVALID_HANDLE_VALUE; return false; }
    OVERLAPPED io = {};
    io.hEvent = event.value;
    DWORD bytes = 0;
    if (!ReadFile(pipe, &reply, sizeof(reply), &bytes, &io)) {
        if (GetLastError() != ERROR_IO_PENDING) return false;
        if (WaitForSingleObject(event.value, 250) != WAIT_OBJECT_0) {
            CancelIoEx(pipe, &io);
            // Keep OVERLAPPED and its buffer alive until cancellation completes.
            GetOverlappedResult(pipe, &io, &bytes, TRUE);
            return false;
        }
        if (!GetOverlappedResult(pipe, &io, &bytes, FALSE)) return false;
    }
    return bytes == sizeof(reply);
}
} // namespace

// Called on a dedicated Rust thread, never on the session or UI thread.
// Installed technician participants running as LocalSystem must be observable
// by the interactive UI. Grant only the two rights already required by the
// PID-bound checks, on this process object, not on its token, executable,
// service, gate files or named pipes. Preserve the existing DACL and denies.
// Do not apply this to ordinary user processes or the standalone lab tool.
#ifndef MRDESK_GATE_TOOL
namespace {
DWORD allow_interactive_process_observation() {
    Handle token;
    HANDLE raw_token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw_token))
        return GetLastError();
    token.value = raw_token;
    alignas(TOKEN_USER) BYTE user_buffer[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE] = {};
    DWORD size = 0;
    if (!GetTokenInformation(token.value, TokenUser, user_buffer,
                             sizeof(user_buffer), &size))
        return GetLastError();
    const auto* user = reinterpret_cast<const TOKEN_USER*>(user_buffer);
    if (!IsValidSid(user->User.Sid)) return ERROR_INVALID_SID;
    if (!IsWellKnownSid(user->User.Sid, WinLocalSystemSid)) return ERROR_SUCCESS;

    Handle process;
    process.value = OpenProcess(READ_CONTROL | WRITE_DAC, FALSE, GetCurrentProcessId());
    if (!process.value) {
        process.value = INVALID_HANDLE_VALUE;
        return GetLastError();
    }

    PACL existing = nullptr;
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    DWORD status = GetSecurityInfo(process.value, SE_KERNEL_OBJECT,
        DACL_SECURITY_INFORMATION, nullptr, nullptr, &existing, nullptr, &descriptor);
    LocalMemory old_memory;
    old_memory.value = descriptor;
    if (status != ERROR_SUCCESS) return status;
    if (!existing || !IsValidAcl(existing)) return ERROR_INVALID_ACL;

    alignas(DWORD) BYTE sid[SECURITY_MAX_SID_SIZE] = {};
    DWORD sid_size = sizeof(sid);
    if (!CreateWellKnownSid(WinInteractiveSid, nullptr, sid, &sid_size))
        return GetLastError();
    EXPLICIT_ACCESSW access = {};
    access.grfAccessPermissions = PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE;
    access.grfAccessMode = GRANT_ACCESS;
    access.grfInheritance = NO_INHERITANCE;
    access.Trustee.TrusteeForm = TRUSTEE_IS_SID;
    access.Trustee.TrusteeType = TRUSTEE_IS_WELL_KNOWN_GROUP;
    access.Trustee.ptstrName = reinterpret_cast<LPWSTR>(sid);

    PACL updated = nullptr;
    status = SetEntriesInAclW(1, &access, existing, &updated);
    LocalMemory new_memory;
    new_memory.value = updated;
    if (status != ERROR_SUCCESS) return status;
    if (!updated || !IsValidAcl(updated)) return ERROR_INVALID_ACL;

    return SetSecurityInfo(process.value, SE_KERNEL_OBJECT,
        DACL_SECURITY_INFORMATION, nullptr, nullptr, updated, nullptr);
}
} // namespace
#endif

// A pipe instance is not recreated under a new name. Squatting or an
// unresponsive reader may deny diagnostics, never permit installation.
extern "C" int mrdesk_gate_serve_participant() {
#ifndef MRDESK_GATE_TOOL
    const DWORD observation_status = allow_interactive_process_observation();
    if (observation_status != ERROR_SUCCESS)
        return static_cast<int>(observation_status);
#endif
    LocalMemory sd;
    SECURITY_ATTRIBUTES sa = {};
    // Read-only authenticated local clients; no remote connections or commands.
    if (!attributes(L"D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;OW)(A;;GR;;;AU)", sd, sa)) return 1;
    Handle pipe;
    const auto name = participant_pipe(GetCurrentProcessId());
    pipe.value = CreateNamedPipeW(name.c_str(),
        PIPE_ACCESS_OUTBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
        1, 256, 0, 250, &sa);
    if (pipe.value == INVALID_HANDLE_VALUE) return 1;
    for (;;) {
        if (!ConnectNamedPipe(pipe.value, nullptr) &&
            GetLastError() != ERROR_PIPE_CONNECTED) return 1;
        {
            Handle root, dir, file;
            GateReply reply = {};
            if (gate_reply(root, dir, file, reply)) {
                DWORD written = 0;
                if (WriteFile(pipe.value, &reply, sizeof(reply), &written, nullptr)
                    && written == sizeof(reply)) {
                    // A malicious local reader can delay this diagnostic thread.
                    // Session admission uses the file lock independently.
                    FlushFileBuffers(pipe.value);
                }
            }
        }
        DisconnectNamedPipe(pipe.value);
    }
}

extern "C" int mrdesk_gate_query_participant(DWORD pid) {
    if (!pid) return 1;
    // Pin the process object and verify it is still live before and after
    // the exchange. PID from the kernel must match, not a payload claim.
    Handle process;
    process.value = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION,
        FALSE, pid);
    if (!process.value) { process.value = INVALID_HANDLE_VALUE; return 1; }
    if (WaitForSingleObject(process.value, 0) != WAIT_TIMEOUT) return 1;
    Handle root, dir, file;
    GateReply expected = {}, actual = {};
    if (!gate_reply(root, dir, file, expected)) return 1;
    Handle pipe;
    const auto name = participant_pipe(pid);
    pipe.value = CreateFileW(name.c_str(), GENERIC_READ, 0, nullptr, OPEN_EXISTING,
        FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr);
    if (pipe.value == INVALID_HANDLE_VALUE) return 1;
    ULONG actual_pid = 0;
    if (!GetNamedPipeServerProcessId(pipe.value, &actual_pid) || actual_pid != pid ||
        !read_reply(pipe.value, actual) || !same_reply(expected, actual) ||
        WaitForSingleObject(process.value, 0) != WAIT_TIMEOUT) return 1;
    return 0;
}

// Independent, read-only activity protocol. The v2 participation pipe and
// Gate lock range remain unchanged for existing Workers and GateTool.
namespace {
volatile LONG session_activity = 0;
volatile LONG main_ui_ready = 0;
struct ActivityReply {
    GateReply gate;
    DWORD protocol;
    LONG sessions;
    LONG ui_ready;
};
std::wstring activity_pipe(DWORD pid) {
    return L"\\\\.\\pipe\\MRDesk-UpdateActivity-v2-" + std::to_wstring(pid);
}
}

extern "C" void mrdesk_gate_mark_ui_ready() {
    InterlockedExchange(&main_ui_ready, 1);
}
extern "C" void mrdesk_gate_activity_enter() {
    InterlockedIncrement(&session_activity);
}
extern "C" void mrdesk_gate_activity_leave() {
    InterlockedDecrement(&session_activity);
}
extern "C" int mrdesk_gate_serve_activity() {
    LocalMemory sd;
    SECURITY_ATTRIBUTES sa = {};
    if (!attributes(L"D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GA;;;OW)(A;;GR;;;AU)", sd, sa)) return 1;
    Handle pipe;
    const auto name = activity_pipe(GetCurrentProcessId());
    pipe.value = CreateNamedPipeW(name.c_str(),
        PIPE_ACCESS_OUTBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
        1, 256, 0, 250, &sa);
    if (pipe.value == INVALID_HANDLE_VALUE) return 1;
    for (;;) {
        if (!ConnectNamedPipe(pipe.value, nullptr) &&
            GetLastError() != ERROR_PIPE_CONNECTED) return 1;
        {
            Handle root, dir, file;
            ActivityReply reply = {};
            if (gate_reply(root, dir, file, reply.gate)) {
                reply.protocol = 2;
                reply.sessions = InterlockedCompareExchange(&session_activity, 0, 0);
                reply.ui_ready = InterlockedCompareExchange(&main_ui_ready, 0, 0);
                DWORD written = 0;
                if (WriteFile(pipe.value, &reply, sizeof(reply), &written, nullptr) &&
                    written == sizeof(reply)) {
                    FlushFileBuffers(pipe.value);
                }
            }
        }
        DisconnectNamedPipe(pipe.value);
    }
}

// 0 = observed idle, 2 = active/admission underway, 1 = unknown.
// This result controls optional background work only, never installation.
static int query_activity(DWORD pid, bool readiness) {
    if (!pid) return 1;
    Handle process;
    process.value = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION,
        FALSE, pid);
    if (!process.value) { process.value = INVALID_HANDLE_VALUE; return 1; }
    if (WaitForSingleObject(process.value, 0) != WAIT_TIMEOUT) return 1;
    Handle root, dir, file;
    GateReply expected = {};
    ActivityReply actual = {};
    if (!gate_reply(root, dir, file, expected)) return 1;
    Handle pipe;
    const auto name = activity_pipe(pid);
    pipe.value = CreateFileW(name.c_str(), GENERIC_READ, 0, nullptr, OPEN_EXISTING,
        FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr);
    if (pipe.value == INVALID_HANDLE_VALUE) return 1;
    ULONG actual_pid = 0;
    if (!GetNamedPipeServerProcessId(pipe.value, &actual_pid) || actual_pid != pid ||
        !read_reply(pipe.value, actual) || !same_reply(expected, actual.gate) ||
        actual.protocol != 2 || actual.sessions < 0 ||
        (actual.ui_ready != 0 && actual.ui_ready != 1) ||
        WaitForSingleObject(process.value, 0) != WAIT_TIMEOUT) return 1;
    return readiness ? (actual.ui_ready == 1 ? 0 : 2) : (actual.sessions == 0 ? 0 : 2);
}
extern "C" int mrdesk_gate_query_activity(DWORD pid) { return query_activity(pid, false); }
extern "C" int mrdesk_gate_query_ui_ready(DWORD pid) { return query_activity(pid, true); }

// Ephemeral, session-local close request. Ordinary users may observe but
// cannot signal or create a trusted request. No persisted shutdown command.
namespace {
constexpr wchar_t close_event_name[] = L"Local\\MRDesk-UpdateClose-v1";
bool trusted_close_event(HANDLE event) {
    PSID owner = nullptr;
    PACL acl = nullptr;
    PSECURITY_DESCRIPTOR sd = nullptr;
    if (GetSecurityInfo(event, SE_KERNEL_OBJECT,
        OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
        &owner, nullptr, &acl, nullptr, &sd) != ERROR_SUCCESS) return false;
    LocalMemory memory;
    memory.value = sd;
    SECURITY_DESCRIPTOR_CONTROL control = 0;
    DWORD revision = 0;
    if (!owner || !IsValidSid(owner) ||
        !(IsWellKnownSid(owner, WinBuiltinAdministratorsSid) ||
          IsWellKnownSid(owner, WinLocalSystemSid)) ||
        !GetSecurityDescriptorControl(sd, &control, &revision) ||
        !(control & SE_DACL_PROTECTED) || !acl || !IsValidAcl(acl) ||
        acl->AceCount != 3) return false;
    bool system = false, admins = false, users = false;
    for (DWORD i = 0; i < acl->AceCount; ++i) {
        void* raw = nullptr;
        if (!GetAce(acl, i, &raw)) return false;
        auto* ace = static_cast<ACCESS_ALLOWED_ACE*>(raw);
        if (ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE || ace->Header.AceFlags != 0)
            return false;
        PSID sid = &ace->SidStart;
        if (!IsValidSid(sid)) return false;
        if (IsWellKnownSid(sid, WinLocalSystemSid) &&
            ace->Mask == EVENT_ALL_ACCESS && !system) system = true;
        else if (IsWellKnownSid(sid, WinBuiltinAdministratorsSid) &&
            ace->Mask == EVENT_ALL_ACCESS && !admins) admins = true;
        else if (IsWellKnownSid(sid, WinAuthenticatedUserSid) &&
            ace->Mask == (READ_CONTROL | SYNCHRONIZE) && !users) users = true;
        else return false;
    }
    return system && admins && users;
}
}

extern "C" int mrdesk_gate_close_requested() {
    // Never close an admitted session, even if the request is genuine.
    if (InterlockedCompareExchange(&session_activity, 0, 0) != 0) return 0;
    Handle event;
    event.value = OpenEventW(READ_CONTROL | SYNCHRONIZE, FALSE, close_event_name);
    if (!event.value) { event.value = INVALID_HANDLE_VALUE; return 0; }
    return trusted_close_event(event.value) &&
        WaitForSingleObject(event.value, 0) == WAIT_OBJECT_0 &&
        InterlockedCompareExchange(&session_activity, 0, 0) == 0 ? 1 : 0;
}

#ifdef MRDESK_WORKER_RUST_BRIDGE
// Only the verified runtime invokes this while holding its exclusive Gate.
// A pre-existing named object is never adopted, even if its ACL matches.
extern "C" int mrdesk_gate_create_close_request(HANDLE* output) {
    if (!output || !administrator()) return 1;
    *output = INVALID_HANDLE_VALUE;
    LocalMemory sd;
    SECURITY_ATTRIBUTES sa = {};
    if (!attributes(L"O:BAD:P(A;;0x1f0003;;;SY)(A;;0x1f0003;;;BA)(A;;0x120000;;;AU)",
        sd, sa)) return 1;
    Handle event;
    SetLastError(ERROR_SUCCESS);
    event.value = CreateEventW(&sa, TRUE, FALSE, close_event_name);
    const DWORD error = GetLastError();
    if (!event.value) { event.value = INVALID_HANDLE_VALUE; return 1; }
    if (error == ERROR_ALREADY_EXISTS || !trusted_close_event(event.value) ||
        !SetEvent(event.value)) return 1;
    *output = event.release();
    return 0;
}
#endif

#ifdef MRDESK_GATE_TOOL
int wmain(int argc, wchar_t** argv) {
    if (argc == 3 && wcscmp(argv[1], L"--participant-query") == 0) {
        wchar_t* end = nullptr;
        errno = 0;
        unsigned long pid = wcstoul(argv[2], &end, 10);
        if (errno || !pid || end == argv[2] || *end) return 2;
        const int result = mrdesk_gate_query_participant(static_cast<DWORD>(pid));
        std::wprintf(result == 0 ? L"MRDESK_PARTICIPANT_CONFIRMED\n" :
                                   L"MRDESK_PARTICIPANT_UNCONFIRMED\n");
        return result;
    }
    if (argc != 2) return 2;
    if (wcscmp(argv[1], L"--participant-serve") == 0)
        return mrdesk_gate_serve_participant();
    if (wcscmp(argv[1], L"--provision") == 0) {
        if (!provision()) {
            std::fwprintf(stderr, L"MRDESK_GATE_PROVISION_FAILED: do not repair or replace existing objects automatically.\n");
            return 1;
        }
    } else if (wcscmp(argv[1], L"--check") != 0 &&
               wcscmp(argv[1], L"--reserve-test") != 0 &&
               wcscmp(argv[1], L"--shared-test") != 0 &&
               wcscmp(argv[1], L"--shared-try") != 0 &&
               wcscmp(argv[1], L"--exclusive-try") != 0) {
        return 2;
    }
    const bool reserve = wcscmp(argv[1], L"--reserve-test") == 0;
    const bool shared = wcscmp(argv[1], L"--shared-test") == 0;
    const bool exclusive_try = wcscmp(argv[1], L"--exclusive-try") == 0;
    const bool shared_try = wcscmp(argv[1], L"--shared-try") == 0;
    if ((reserve || exclusive_try) && !administrator()) return 1;
    HANDLE root, dir, file;
    if (mrdesk_gate_open(&root, &dir, &file) != 0) {
        std::fwprintf(stderr, L"MRDESK_GATE_VALIDATION_FAILED\n");
        return 1;
    }
    if (reserve || shared || exclusive_try || shared_try) {
        const int result = mrdesk_gate_try_admission(file, reserve || exclusive_try ? 1 : 0);
        if (result != 0) {
            CloseHandle(file); CloseHandle(dir); CloseHandle(root);
            if (result == 3) {
                std::fwprintf(stderr, L"MRDESK_GATE_PENDING_BLOCKED\n");
                return 4;
            }
            std::fwprintf(stderr, L"MRDESK_GATE_RESERVATION_BLOCKED\n");
            return result == 1 ? 3 : 1;
        }
        if (reserve) std::wprintf(L"MRDESK_GATE_RESERVATION_HELD_5_SECONDS\n");
        else if (shared) std::wprintf(L"MRDESK_GATE_SHARED_HELD_30_SECONDS\n");
        else std::wprintf(L"MRDESK_GATE_TRY_ACQUIRED\n");
        std::fflush(stdout);
        if (reserve) Sleep(5000);
        if (shared) Sleep(30000);
        mrdesk_gate_unlock(file);
        std::wprintf(L"MRDESK_GATE_RESERVATION_RELEASED\n");
    }
    CloseHandle(file);
    CloseHandle(dir);
    CloseHandle(root);
    std::wprintf(L"MRDESK_GATE_VALIDATED\n");
    return 0;
}
#endif
