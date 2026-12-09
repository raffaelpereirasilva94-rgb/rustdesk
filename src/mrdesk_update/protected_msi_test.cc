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
#endif

extern "C" int mrdesk_gate_open(HANDLE*, HANDLE*, HANDLE*);
extern "C" int mrdesk_gate_try_lock(HANDLE, int);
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

bool digest(HANDLE file, std::array<unsigned char, 32>& bytes) {
    LARGE_INTEGER size = {}, zero = {};
    if (!GetFileSizeEx(file, &size) || size.QuadPart < 0 ||
        static_cast<unsigned long long>(size.QuadPart) != expected_size ||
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
        if (total > expected_size || BCryptHashData(hash.h, buffer.data(), n, 0) < 0)
            return false;
    }
    return total == expected_size &&
        BCryptFinishHash(hash.h, bytes.data(), static_cast<ULONG>(bytes.size()), 0) >= 0 &&
        SetFilePointerEx(file, zero, nullptr, FILE_BEGIN);
}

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
    const bool install_lab = wcscmp(argv[1], L"--install-lab") == 0;
    if (!verify_only && !install_lab) return 2;
    if (install_lab) {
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
    const int locked = mrdesk_gate_try_lock(gate.file.value, 1);
    if (locked == 1) {
        std::wprintf(L"MRDESK_PROTECTED_MSI_GATE_BUSY\n");
        return 3;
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
    if (install_lab) {
        // Synchronous laboratory invocation only. Keep the existing gate and
        // staging handles alive until Windows Installer returns and recheck.
        // No arbitrary path/properties, no reboot request, no retry or recovery.
        const INSTALLUILEVEL prior = MsiSetInternalUI(INSTALLUILEVEL_NONE, nullptr);
        std::wprintf(L"MRDESK_MSI_INSTALL_BEGIN\n");
        std::fflush(stdout);
        const UINT result = MsiInstallProductW(path.c_str(), L"REBOOT=ReallySuppress");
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
        if (result == ERROR_SUCCESS) {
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
