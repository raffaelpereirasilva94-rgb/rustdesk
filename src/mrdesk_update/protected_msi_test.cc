// Isolated homologation only: combine the approved native modules with the
// exact previously approved laboratory MSI size, digest and signer.
// Default build is verification only; separate opt-in lab build can invoke MSI.
// Never provision trust or authorize a production release.
#ifdef MRDESK_PROTECTED_MSI_TEST
#include "staging.cc"
#include <bcrypt.h>
#include <array>
#include <vector>
#include <cstring>
#ifdef MRDESK_CONTROLLED_MSI_INSTALL_TEST
#include <msi.h>
#include <sddl.h>
#ifdef MRDESK_MSI_RECOVERY_TEST
#include <tlhelp32.h>
#include <winsvc.h>
#endif
#ifdef MRDESK_MSI_INTERRUPT_TEST
#include <msiquery.h>
#endif
#endif

extern "C" int mrdesk_gate_open(HANDLE*, HANDLE*, HANDLE*);
extern "C" int mrdesk_gate_try_admission(HANDLE, int);
#if defined(MRDESK_CONTROLLED_MSI_INSTALL_TEST) && defined(MRDESK_MSI_RECOVERY_TEST)
extern "C" int mrdesk_gate_try_lock(HANDLE, int);
#endif
extern "C" void mrdesk_gate_unlock(HANDLE);
extern "C" int mrdesk_verify_authenticode(const wchar_t*, HANDLE, unsigned char*);

namespace {
constexpr unsigned long long expected_size = 27410432ULL;
constexpr wchar_t expected_hash[] =
    L"113AE93443F41B090073D70651C302161DA9380A19D3A742A5FA2D512945CD79";
constexpr wchar_t expected_signer[] =
    L"9037A342AB6A325B61CE697E2508E2FF4933F7974BAC871A1D39E72A10D6393C";

struct Reservation {
    Handle root, dir, file;
    bool locked = false;
    ~Reservation() { if (locked) mrdesk_gate_unlock(file.value); }
};
struct Algorithm {
    BCRYPT_ALG_HANDLE h = nullptr;
    ~Algorithm() { if (h) BCryptCloseAlgorithmProvider(h, 0); }
};
struct Hash {
    BCRYPT_HASH_HANDLE h = nullptr;
    ~Hash() { if (h) BCryptDestroyHash(h); }
};

bool valid_id(const wchar_t* id) {
    if (wcslen(id) != 32) return false;
    for (; *id; ++id)
        if (!((*id >= L'0' && *id <= L'9') ||
              (*id >= L'a' && *id <= L'f') ||
              (*id >= L'A' && *id <= L'F'))) return false;
    return true;
}

std::wstring hex(const std::array<unsigned char, 32>& bytes) {
    const wchar_t digits[] = L"0123456789ABCDEF";
    std::wstring out;
    for (auto b : bytes) { out += digits[b >> 4]; out += digits[b & 15]; }
    return out;
}

bool digest(HANDLE file, std::array<unsigned char, 32>& bytes,
            unsigned long long required_size = expected_size) {
    LARGE_INTEGER size = {}, zero = {};
    if (!GetFileSizeEx(file, &size) || size.QuadPart < 0 ||
        static_cast<unsigned long long>(size.QuadPart) != required_size ||
        !SetFilePointerEx(file, zero, nullptr, FILE_BEGIN)) return false;
    Algorithm alg;
    if (BCryptOpenAlgorithmProvider(&alg.h, BCRYPT_SHA256_ALGORITHM, nullptr, 0) < 0)
        return false;
    DWORD object_size = 0, written = 0;
    if (BCryptGetProperty(alg.h, BCRYPT_OBJECT_LENGTH,
            reinterpret_cast<PUCHAR>(&object_size), sizeof(object_size), &written, 0) < 0 ||
        written != sizeof(object_size) || !object_size || object_size > 1024 * 1024)
        return false;
    std::vector<unsigned char> object(object_size), buffer(64 * 1024);
    Hash hash;
    if (BCryptCreateHash(alg.h, &hash.h, object.data(), object_size, nullptr, 0, 0) < 0)
        return false;
    unsigned long long total = 0;
    for (;;) {
        DWORD n = 0;
        if (!ReadFile(file, buffer.data(), static_cast<DWORD>(buffer.size()), &n, nullptr))
            return false;
        if (!n) break;
        total += n;
        if (total > required_size || BCryptHashData(hash.h, buffer.data(), n, 0) < 0)
            return false;
    }
    return total == required_size &&
        BCryptFinishHash(hash.h, bytes.data(), static_cast<ULONG>(bytes.size()), 0) >= 0 &&
        SetFilePointerEx(file, zero, nullptr, FILE_BEGIN);
}

#ifdef MRDESK_CONTROLLED_MSI_INSTALL_TEST
constexpr wchar_t product_code[] = L"{B982D2BB-A19C-4523-9580-39D7A8691F47}";
constexpr wchar_t product_version[] = L"0.2.1.0";

// Fixed protected path, laboratory payload only. Call with the validated
// exclusive gate and its ancestors held. Never overwrite a pending marker.
bool create_install_marker(const std::wstring& path, const std::string& payload,
                           HANDLE gate_dir, Handle& marker) {
    SecurityMemory sd;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)", SDDL_REVISION_1,
            &sd.value, nullptr)) return false;
    SECURITY_ATTRIBUTES sa = {sizeof(SECURITY_ATTRIBUTES), sd.value, FALSE};
    marker.value = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE | DELETE,
        0, &sa, CREATE_NEW,
        FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_WRITE_THROUGH, nullptr);
    BY_HANDLE_FILE_INFORMATION meta = {}, parent = {};
    if (!info(marker.value, false, meta) ||
        !info(gate_dir, true, parent) ||
        meta.dwVolumeSerialNumber != parent.dwVolumeSerialNumber ||
        !trusted_acl(marker.value)) return false;
    DWORD written = 0;
    const DWORD length = static_cast<DWORD>(payload.size());
    return WriteFile(marker.value, payload.data(), length, &written, nullptr) &&
        written == length && FlushFileBuffers(marker.value);
}

// Delete only an exact validated payload, by its held handle. Normal
// installation uses its own marker; the opt-in VM recovery test below must
// independently establish the completed fixture state before calling this.
bool clear_install_marker(HANDLE marker, const std::string& payload) {
    BY_HANDLE_FILE_INFORMATION meta = {};
    LARGE_INTEGER size = {}, zero = {};
    const DWORD length = static_cast<DWORD>(payload.size());
    std::vector<char> bytes(length);
    DWORD read = 0;
    if (!info(marker, false, meta) || !trusted_acl(marker) ||
        !GetFileSizeEx(marker, &size) || size.QuadPart != length ||
        !SetFilePointerEx(marker, zero, nullptr, FILE_BEGIN) ||
        !ReadFile(marker, bytes.data(), length, &read, nullptr) ||
        read != length || std::memcmp(bytes.data(), payload.data(), length) != 0)
        return false;
    FILE_DISPOSITION_INFO disposition = {};
    disposition.DeleteFile = TRUE;
    return SetFileInformationByHandle(marker, FileDispositionInfo,
        &disposition, sizeof(disposition)) != FALSE;
}

bool marker_absent(const std::wstring& path) {
    Handle h;
    h.value = CreateFileW(path.c_str(), FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS,
        nullptr);
    return h.value == INVALID_HANDLE_VALUE && GetLastError() == ERROR_FILE_NOT_FOUND;
}

#ifdef MRDESK_MSI_INTERRUPT_TEST
// Deliberate interruption mode for the pinned fixture in the test VM only.
// ACTIONSTART reports an actual installer action, not just the outer call.
// Stop at the beginning of InstallFiles/InstallFinalize, before completion;
// this proves an in-flight transaction, not that a particular file was changed.
struct InterruptContext {
    volatile LONG reached = 0;
};

bool record_action_is(MSIHANDLE record, const wchar_t* action) {
    if (!record) return false;
    // The formatted ACTIONSTART message documents the action name in field 2.
    // Also accept the unformatted record's exact action name in field 1.
    for (DWORD field : {2UL, 1UL}) {
        wchar_t value[128] = {};
        DWORD length = static_cast<DWORD>(sizeof(value) / sizeof(value[0]));
        if (MsiRecordGetStringW(record, field, value, &length) == ERROR_SUCCESS &&
            wcscmp(value, action) == 0) return true;
    }
    return false;
}

INT CALLBACK interrupt_ui(LPVOID context, UINT type, MSIHANDLE record) {
    if ((type & 0xff000000u) != INSTALLMESSAGE_ACTIONSTART || !context) return 0;
    const wchar_t* action = record_action_is(record, L"InstallFiles") ? L"InstallFiles" :
        (record_action_is(record, L"InstallFinalize") ? L"InstallFinalize" : nullptr);
    if (!action) return 0;
    auto* state = static_cast<InterruptContext*>(context);
    if (InterlockedCompareExchange(&state->reached, 1, 0) != 0) return 0;
    std::wprintf(L"MRDESK_MSI_INTERRUPT_ACTION=%ls\n", action);
    std::wprintf(L"MRDESK_MSI_INTERRUPT_POINT_REACHED\n");
    std::fflush(stdout);
    // Give the supervising lab script a bounded window to terminate only this
    // helper. If it does not, request normal cancellation, never kill msiserver.
    Sleep(60000);
    std::wprintf(L"MRDESK_MSI_INTERRUPT_WINDOW_EXPIRED\n");
    std::fflush(stdout);
    return IDCANCEL;
}
#endif

std::string install_payload(const wchar_t* lab_id) {
    std::string ascii_id;
    for (const wchar_t* p = lab_id; *p; ++p)
        ascii_id.push_back(static_cast<char>(*p)); // validated hex ASCII
    return "MRDESK_MSI_LAB_V1\n"
        "product={B982D2BB-A19C-4523-9580-39D7A8691F47}\n"
        "version=0.2.1.0\n"
        "sha256=113AE93443F41B090073D70651C302161DA9380A19D3A742A5FA2D512945CD79\n"
        "lab=" + ascii_id + "\n";
}

bool installed_expected_product() {
    if (MsiQueryProductStateW(product_code) != INSTALLSTATE_DEFAULT) return false;
    wchar_t version[64] = {};
    DWORD length = static_cast<DWORD>(sizeof(version) / sizeof(version[0]));
    return MsiGetProductInfoExW(product_code, nullptr, MSIINSTALLCONTEXT_MACHINE,
        L"VersionString", version, &length) == ERROR_SUCCESS &&
        wcscmp(version, product_version) == 0;
}
#ifdef MRDESK_MSI_RECOVERY_TEST
// Explicit completed-install recovery test only. The supervising lab script
// must separately review matching MSI transaction start/end and success events.
// These checks do not authorize recovery of an arbitrary installed version.
struct ServiceHandle {
    SC_HANDLE h = nullptr;
    ~ServiceHandle() { if (h) CloseServiceHandle(h); }
};

bool installer_idle() {
    ServiceHandle manager, service;
    manager.h = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!manager.h) return false;
    service.h = OpenServiceW(manager.h, L"msiserver", SERVICE_QUERY_STATUS);
    SERVICE_STATUS_PROCESS status = {};
    DWORD needed = 0;
    if (!service.h || !QueryServiceStatusEx(service.h, SC_STATUS_PROCESS_INFO,
            reinterpret_cast<LPBYTE>(&status), sizeof(status), &needed) ||
        status.dwCurrentState != SERVICE_STOPPED) return false;
    Handle snapshot;
    snapshot.value = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot.value == INVALID_HANDLE_VALUE) return false;
    PROCESSENTRY32W entry = {};
    entry.dwSize = sizeof(entry);
    if (!Process32FirstW(snapshot.value, &entry)) return false;
    do {
        if (_wcsicmp(entry.szExeFile, L"msiexec.exe") == 0) return false;
    } while (Process32NextW(snapshot.value, &entry));
    return GetLastError() == ERROR_NO_MORE_FILES;
}

bool exact_file(const std::wstring& path, unsigned long long size,
                const wchar_t* hash, Handle& file) {
    file.value = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    BY_HANDLE_FILE_INFORMATION metadata = {};
    std::array<unsigned char, 32> bytes = {};
    return info(file.value, false, metadata) &&
        digest(file.value, bytes, size) && hex(bytes) == hash;
}

bool completed_fixture(Handle& cache, Handle& installed,
                       Handle& windows, Handle& installer_dir,
                       Handle& program_files, Handle& product_dir) {
    if (!installed_expected_product()) return false;
    wchar_t local[MAX_PATH] = {};
    DWORD length = MAX_PATH;
    if (MsiGetProductInfoExW(product_code, nullptr, MSIINSTALLCONTEXT_MACHINE,
            L"LocalPackage", local, &length) != ERROR_SUCCESS) return false;
    const std::wstring path(local);
    const std::wstring prefix = L"C:\\Windows\\Installer\\";
    if (path.size() <= prefix.size() ||
        _wcsnicmp(path.c_str(), prefix.c_str(), prefix.size()) != 0)
        return false;
    const std::wstring leaf = path.substr(prefix.size());
    if (leaf.size() < 5 || leaf.find_first_not_of(L"0123456789abcdefABCDEF") !=
            leaf.size() - 4 || _wcsicmp(leaf.c_str() + leaf.size() - 4, L".msi") != 0)
        return false;
    BY_HANDLE_FILE_INFORMATION a = {}, b = {};
    if (!open_dir(L"C:\\Windows", FILE_READ_ATTRIBUTES, windows, a) ||
        !open_dir(L"C:\\Windows\\Installer", FILE_READ_ATTRIBUTES, installer_dir, b) ||
        !open_dir(L"C:\\Program Files", FILE_READ_ATTRIBUTES, program_files, a) ||
        !open_dir(L"C:\\Program Files\\MRDesk", FILE_READ_ATTRIBUTES, product_dir, b))
        return false;
    if (!exact_file(path, expected_size, expected_hash, cache) ||
        !exact_file(L"C:\\Program Files\\MRDesk\\MRDesk.exe", 380928ULL,
            L"3EEC79AC71EF5ECF31FB6B281BC07469C76E6870A7DE863096EBC23EE8CE6509",
            installed)) return false;
    ServiceHandle manager, service;
    manager.h = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!manager.h) return false;
    service.h = OpenServiceW(manager.h, L"MRDesk", SERVICE_QUERY_STATUS);
    SERVICE_STATUS_PROCESS status = {};
    DWORD needed = 0;
    return service.h && QueryServiceStatusEx(service.h, SC_STATUS_PROCESS_INFO,
        reinterpret_cast<LPBYTE>(&status), sizeof(status), &needed) &&
        status.dwCurrentState == SERVICE_RUNNING;
}

int recover_completed_lab(const std::wstring& pending, const wchar_t* lab_id,
                          HANDLE gate_dir) {
    Handle marker;
    marker.value = CreateFileW(pending.c_str(), GENERIC_READ | DELETE, 0,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    BY_HANDLE_FILE_INFORMATION m = {}, d = {};
    if (!info(marker.value, false, m) || !info(gate_dir, true, d) ||
        m.dwVolumeSerialNumber != d.dwVolumeSerialNumber ||
        !trusted_acl(marker.value)) {
        std::wprintf(L"MRDESK_MSI_RECOVERY_MARKER_REJECTED\n");
        return 16;
    }
    if (!installer_idle()) {
        std::wprintf(L"MRDESK_MSI_RECOVERY_INSTALLER_NOT_IDLE\n");
        return 17;
    }
    Handle cache, installed, windows, installer_dir, program_files, product_dir;
    if (!completed_fixture(cache, installed, windows, installer_dir,
            program_files, product_dir)) {
        std::wprintf(L"MRDESK_MSI_RECOVERY_PRODUCT_REVIEW_REQUIRED\n");
        return 18;
    }
    std::wprintf(L"MRDESK_MSI_RECOVERY_EXPECTED_FIXTURE_CONFIRMED\n");
    // Recheck under the same exclusive gate. The lab must not run any other
    // installations concurrently. SCM/process snapshots are conservative
    // checks, not a general Windows Installer transaction lock.
    if (!installer_idle() || !installed_expected_product()) {
        std::wprintf(L"MRDESK_MSI_RECOVERY_INSTALLER_NOT_IDLE\n");
        return 17;
    }
    if (!clear_install_marker(marker.value, install_payload(lab_id))) {
        std::wprintf(L"MRDESK_MSI_RECOVERY_MARKER_REJECTED\n");
        return 16;
    }
    CloseHandle(marker.release());
    if (!marker_absent(pending)) return 13;
    std::wprintf(L"MRDESK_MSI_RECOVERY_MARKER_CLEARED\n");
    std::wprintf(L"MRDESK_MSI_COMPLETED_RECOVERY_OK\n");
    return 0;
}
#endif
#endif

bool same_path(const std::wstring& path, HANDLE file) {
    BY_HANDLE_FILE_INFORMATION a = {}, b = {};
    Handle named;
    named.value = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    return info(file, false, a) && info(named.value, false, b) && same_id(a, b);
}
}

int wmain(int argc, wchar_t** argv) {
    if (argc != 3 || !valid_id(argv[2])) return 2;
    const bool verify_only = wcscmp(argv[1], L"--verify-lab") == 0;
#ifdef MRDESK_CONTROLLED_MSI_INSTALL_TEST
#ifdef MRDESK_MSI_INTERRUPT_TEST
    const bool interrupt_lab = wcscmp(argv[1], L"--interrupt-lab") == 0;
#else
    const bool interrupt_lab = false;
#endif
    const bool install_lab = wcscmp(argv[1], L"--install-lab") == 0 || interrupt_lab;
#ifdef MRDESK_MSI_RECOVERY_TEST
    const bool recover_lab = wcscmp(argv[1], L"--recover-completed-lab") == 0;
#else
    const bool recover_lab = false;
#endif
    if (!verify_only && !install_lab && !recover_lab) return 2;
    if (install_lab || recover_lab) {
        wchar_t machine[MAX_COMPUTERNAME_LENGTH + 1] = {};
        DWORD count = MAX_COMPUTERNAME_LENGTH + 1;
        if (!GetComputerNameW(machine, &count) ||
            _wcsicmp(machine, L"DESKTOP-2LPU914") != 0) return 2;
    }
#else
    if (!verify_only) return 2;
#endif
    std::wstring root;
    if (!administrator() || !common_root(root)) return 1;
    const std::wstring name = std::wstring(L"MRDesk-UpdateStaging-Lab-") + argv[2];
    const std::wstring filename = L"MRDesk-Tecnico.msi";
    const std::wstring path = root + L"\\" + name + L"\\" + filename;
    Reservation gate;
    if (mrdesk_gate_open(&gate.root.value, &gate.dir.value, &gate.file.value) != 0)
        return 1;
#if defined(MRDESK_CONTROLLED_MSI_INSTALL_TEST) && defined(MRDESK_MSI_RECOVERY_TEST)
    const int locked = recover_lab ? mrdesk_gate_try_lock(gate.file.value, 1) :
        mrdesk_gate_try_admission(gate.file.value, 1);
#else
    const int locked = mrdesk_gate_try_admission(gate.file.value, 1);
#endif
    if (locked == 1) {
        std::wprintf(L"MRDESK_PROTECTED_MSI_GATE_BUSY\n");
        return 3;
    }
    if (locked == 3) {
        std::wprintf(L"MRDESK_PROTECTED_MSI_PENDING_BLOCKED\n");
        return 9;
    }
    if (locked != 0) return 1;
    gate.locked = true;
    Handle r, d, f;
    if (!open_staging(name, filename, r, d, f)) {
        std::wprintf(L"MRDESK_PROTECTED_MSI_STAGING_REJECTED\n");
        return 4;
    }
    std::wprintf(L"MRDESK_PROTECTED_MSI_GATE_AND_HANDLES_HELD\n");
    std::array<unsigned char, 32> before = {}, after = {}, signer = {};
    if (!digest(f.value, before) || hex(before) != expected_hash) {
        std::wprintf(L"MRDESK_PROTECTED_MSI_DIGEST_REJECTED\n");
        return 5;
    }
    std::wprintf(L"MSI_SHA256=%ls\n", hex(before).c_str());
    const int native = mrdesk_verify_authenticode(path.c_str(), f.value, signer.data());
    std::wprintf(L"NATIVE_AUTHENTICODE_RESULT=%d\n", native);
    if (native != 0) {
        std::wprintf(L"MRDESK_PROTECTED_MSI_AUTH_REJECTED\n");
        return 6;
    }
    std::wprintf(L"SIGNER_SHA256=%ls\n", hex(signer).c_str());
    if (hex(signer) != expected_signer) {
        std::wprintf(L"MRDESK_PROTECTED_MSI_SIGNER_REJECTED\n");
        return 7;
    }
    if (!same_path(path, f.value) || !trusted_acl(d.value) ||
        !trusted_acl(f.value) || !digest(f.value, after) || before != after) {
        std::wprintf(L"MRDESK_PROTECTED_MSI_RECHECK_REJECTED\n");
        return 8;
    }
    std::wprintf(L"MRDESK_PROTECTED_MSI_REVALIDATED\n");
#ifdef MRDESK_CONTROLLED_MSI_INSTALL_TEST
#ifdef MRDESK_MSI_RECOVERY_TEST
    if (recover_lab)
        return recover_completed_lab(root + L"\\MRDesk-UpdateGate\\install.pending",
            argv[2], gate.dir.value);
#endif
    if (install_lab) {
        // Synchronous laboratory invocation only. Keep the existing gate and
        // staging handles alive until Windows Installer returns and recheck.
        // No arbitrary path/properties, no reboot request, no retry or recovery.
        // This fixture is a clean-install test only, never an upgrade.
        if (MsiQueryProductStateW(product_code) != INSTALLSTATE_UNKNOWN) {
            std::wprintf(L"MRDESK_MSI_CLEAN_INSTALL_REQUIRED\n");
            return 10;
        }
        const std::wstring pending = root + L"\\MRDesk-UpdateGate\\install.pending";
        const std::string payload = install_payload(argv[2]);
        Handle marker;
        if (!create_install_marker(pending, payload, gate.dir.value, marker)) {
            std::wprintf(L"MRDESK_MSI_PENDING_CREATE_FAILED\n");
            return 11;
        }
        std::wprintf(L"MRDESK_MSI_PENDING_MARKER_FLUSHED\n");
        std::fflush(stdout);
        const INSTALLUILEVEL prior = MsiSetInternalUI(INSTALLUILEVEL_NONE, nullptr);
#ifdef MRDESK_MSI_INTERRUPT_TEST
        InterruptContext interruption;
        if (interrupt_lab) {
            const UINT configured = MsiSetExternalUIRecord(interrupt_ui,
                INSTALLLOGMODE_ACTIONSTART, &interruption, nullptr);
            if (configured != ERROR_SUCCESS) {
                MsiSetInternalUI(prior, nullptr);
                std::wprintf(L"MRDESK_MSI_INTERRUPT_SETUP_FAILED=%u\n", configured);
                return 14;
            }
        }
#endif
        std::wprintf(L"MRDESK_MSI_INSTALL_BEGIN\n");
        std::fflush(stdout);
        const UINT result = MsiInstallProductW(path.c_str(), L"REBOOT=ReallySuppress");
#ifdef MRDESK_MSI_INTERRUPT_TEST
        if (interrupt_lab) MsiSetExternalUIRecord(nullptr, 0, nullptr, nullptr);
#endif
        MsiSetInternalUI(prior, nullptr);
        std::wprintf(L"WINDOWS_INSTALLER_RESULT=%u\n", result);
        std::fflush(stdout);
        std::array<unsigned char, 32> final_digest = {};
        if (!same_path(path, f.value) || !trusted_acl(d.value) ||
            !trusted_acl(f.value) || !digest(f.value, final_digest) ||
            before != final_digest) {
            std::wprintf(L"MRDESK_MSI_POST_INSTALL_RECHECK_FAILED\n");
            return 8;
        }
        std::wprintf(L"MRDESK_MSI_POST_INSTALL_IDENTITY_PRESERVED\n");
        if (interrupt_lab) {
            // In interruption mode a returned MSI call is not proof that the
            // intended abrupt termination occurred. Retain the marker even
            // if Windows Installer returned success. Never clear or retry.
            std::wprintf(L"MRDESK_MSI_INTERRUPT_TEST_RETURNED_REVIEW_REQUIRED\n");
            return 15;
        }
        if (result == ERROR_SUCCESS) {
            if (!installed_expected_product()) {
                std::wprintf(L"MRDESK_MSI_PRODUCT_REVIEW_REQUIRED\n");
                return 12;
            }
            std::wprintf(L"MRDESK_MSI_EXPECTED_PRODUCT_CONFIRMED\n");
            if (!clear_install_marker(marker.value, payload)) {
                std::wprintf(L"MRDESK_MSI_PENDING_CLEAR_FAILED\n");
                return 13;
            }
            CloseHandle(marker.release());
            if (!marker_absent(pending)) {
                std::wprintf(L"MRDESK_MSI_PENDING_CLEAR_FAILED\n");
                return 13;
            }
            std::wprintf(L"MRDESK_MSI_PENDING_MARKER_CLEARED\n");
            std::wprintf(L"MRDESK_MSI_INSTALL_RETURNED_SUCCESS\n");
        } else if (result == ERROR_SUCCESS_REBOOT_REQUIRED) {
            std::wprintf(L"MRDESK_MSI_INSTALL_REBOOT_REQUIRED\n");
        } else {
            std::wprintf(L"MRDESK_MSI_INSTALL_REVIEW_REQUIRED\n");
        }
        return static_cast<int>(result);
    }
#endif
    return 0;
}
#endif
