// Laboratory-only persistent interlock experiment. No MSI is launched.
// Use the existing gate unchanged. A separate LAB marker is deliberately
// ignored by existing MRDesk binaries: this is not production integration.
// Build this translation unit only (it includes the approved session_lock.cc).
#ifdef MRDESK_RECOVERY_GATE_TEST
#include "session_lock.cc"
#include <cstring>

namespace {
constexpr wchar_t marker_name[] = L"install.pending.lab";
constexpr char marker_payload[] = "MRDESK_RECOVERY_LAB_NO_MSI_V1";

struct RecoveryLease {
    Handle root, dir, file;
    bool locked = false;
    ~RecoveryLease() {
        if (locked) mrdesk_gate_unlock(file.value);
    }
};

// Called only after acquiring a shared/exclusive lease on the validated
// gate. Any existing object or error other than FILE_NOT_FOUND blocks.
bool marker_absent(const std::wstring& path) {
    Handle h;
    h.value = CreateFileW(path.c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
        nullptr);
    if (h.value != INVALID_HANDLE_VALUE) return false;
    return GetLastError() == ERROR_FILE_NOT_FOUND;
}

bool create_marker(const std::wstring& path, Handle& marker) {
    LocalMemory sd;
    SECURITY_ATTRIBUTES sa = {};
    if (!attributes(kFileAcl, sd, sa)) return false;
    marker.value = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE | DELETE,
        0, &sa, CREATE_NEW, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_WRITE_THROUGH,
        nullptr);
    BY_HANDLE_FILE_INFORMATION meta = {};
    if (!info(marker.value, false, meta) || !trusted_acl(marker.value, false))
        return false;
    DWORD written = 0;
    const DWORD length = static_cast<DWORD>(sizeof(marker_payload) - 1);
    return WriteFile(marker.value, marker_payload, length, &written, nullptr) &&
        written == length && FlushFileBuffers(marker.value);
}

// Only for a known laboratory marker, with no MSI transaction ever started.
// Never clear an unknown or malformed marker, and never delete by pathname.
bool clear_marker(HANDLE h) {
    BY_HANDLE_FILE_INFORMATION meta = {};
    LARGE_INTEGER size = {}, zero = {};
    const DWORD length = static_cast<DWORD>(sizeof(marker_payload) - 1);
    char bytes[sizeof(marker_payload)] = {};
    DWORD read = 0;
    if (!info(h, false, meta) || !trusted_acl(h, false) ||
        !GetFileSizeEx(h, &size) || size.QuadPart != length ||
        !SetFilePointerEx(h, zero, nullptr, FILE_BEGIN) ||
        !ReadFile(h, bytes, length, &read, nullptr) || read != length ||
        std::memcmp(bytes, marker_payload, length) != 0) return false;
    FILE_DISPOSITION_INFO disposition = {};
    disposition.DeleteFile = TRUE;
    return SetFileInformationByHandle(h, FileDispositionInfo,
        &disposition, sizeof(disposition)) != FALSE;
}
}

int wmain(int argc, wchar_t** argv) {
    if (argc != 2) return 2;
    const bool shared = wcscmp(argv[1], L"--shared-probe") == 0;
    const bool exclusive = wcscmp(argv[1], L"--exclusive-probe") == 0;
    const bool hold = wcscmp(argv[1], L"--hold-lab") == 0;
    const bool complete = wcscmp(argv[1], L"--complete-lab") == 0;
    const bool clear = wcscmp(argv[1], L"--clear-lab-no-msi") == 0;
    if (!shared && !exclusive && !hold && !complete && !clear) return 2;
    if (!shared && !administrator()) return 1;
    wchar_t machine[MAX_COMPUTERNAME_LENGTH + 1] = {};
    DWORD count = MAX_COMPUTERNAME_LENGTH + 1;
    if (!GetComputerNameW(machine, &count) ||
        _wcsicmp(machine, L"DESKTOP-2LPU914") != 0) return 2;
    std::wstring root, dir, file;
    if (!paths(root, dir, file)) return 1;
    RecoveryLease gate;
    if (mrdesk_gate_open(&gate.root.value, &gate.dir.value, &gate.file.value) != 0)
        return 1;
    const int locked = mrdesk_gate_try_lock(gate.file.value, shared ? 0 : 1);
    if (locked == 1) {
        std::wprintf(L"MRDESK_RECOVERY_LAB_GATE_BUSY\n");
        return 3;
    }
    if (locked != 0) return 1;
    gate.locked = true;
    const std::wstring path = dir + L"\\" + marker_name;
    if (clear) {
        {
            Handle marker;
            marker.value = CreateFileW(path.c_str(), GENERIC_READ | DELETE, 0,
                nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
            if (!clear_marker(marker.value)) return 1;
        }
        if (!marker_absent(path)) return 1;
        std::wprintf(L"MRDESK_RECOVERY_LAB_MARKER_CLEARED\n");
        return 0;
    }
    if (!marker_absent(path)) {
        std::wprintf(L"MRDESK_RECOVERY_LAB_PENDING_BLOCKED\n");
        return 4;
    }
    if (shared || exclusive) {
        std::wprintf(L"MRDESK_RECOVERY_LAB_ADMISSION_ALLOWED\n");
        return 0;
    }
    {
        Handle marker;
        if (!create_marker(path, marker)) return 1;
        std::wprintf(L"MRDESK_RECOVERY_LAB_MARKER_FLUSHED\n");
        std::fflush(stdout);
        if (hold) {
            Sleep(60000);
            // Deliberately leave marker on any unfinished lab operation.
            return 9;
        }
        if (!clear_marker(marker.value)) return 1;
    }
    if (!marker_absent(path)) return 1;
    std::wprintf(L"MRDESK_RECOVERY_LAB_NORMAL_COMPLETION\n");
    return 0;
}
#endif
