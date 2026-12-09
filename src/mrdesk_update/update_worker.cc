// Standalone MRDesk worker, preflight only. Build with static CRT and
// /DEPENDENTLOADFLAG:0x800 (system directory for static DLL imports).
// No Flutter DLL, UI, service, network, marker mutation or MSI invocation.
// Future install implementation must preserve this fail-closed boundary.
#include <windows.h>
#include <msi.h>
#include <msiquery.h>
#include <array>
#include <string>
#include <cwchar>
#include <cstdio>
#include "install_state.h"

extern "C" int mrdesk_validate_worker_self(const unsigned char*);
extern "C" int mrdesk_gate_open(HANDLE*, HANDLE*, HANDLE*);
extern "C" int mrdesk_gate_try_admission(HANDLE, int);
extern "C" void mrdesk_gate_unlock(HANDLE);

namespace {
struct Handle {
    HANDLE h = INVALID_HANDLE_VALUE;
    ~Handle() { if (h != INVALID_HANDLE_VALUE && h != nullptr) CloseHandle(h); }
};
struct Gate {
    Handle root, dir, file;
    bool held = false;
    ~Gate() { if (held) mrdesk_gate_unlock(file.h); }
};

#if defined(MRDESK_UPDATE_WORKER_HOMOLOGATION) || defined(MRDESK_WORKER_RUST_BRIDGE)
constexpr unsigned char signer[32] = {
    0x90,0x37,0xa3,0x42,0xab,0x6a,0x32,0x5b,0x61,0xce,0x69,0x7e,0x25,0x08,0xe2,0xff,
    0x49,0x33,0xf7,0x97,0x4b,0xac,0x87,0x1a,0x1d,0x39,0xe7,0x2a,0x10,0xd6,0x39,0x3c
};
constexpr wchar_t upgrade_code[] = L"{5647C299-605B-5472-8FBC-183CD4249004}";

bool elevated() {
    Handle token;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token.h)) return false;
    TOKEN_ELEVATION elevation = {};
    DWORD length = 0;
    if (!GetTokenInformation(token.h, TokenElevation, &elevation,
            sizeof(elevation), &length) || !elevation.TokenIsElevated) return false;
    SID_IDENTIFIER_AUTHORITY nt = SECURITY_NT_AUTHORITY;
    PSID sid = nullptr;
    if (!AllocateAndInitializeSid(&nt, 2, SECURITY_BUILTIN_DOMAIN_RID,
            DOMAIN_ALIAS_RID_ADMINS, 0, 0, 0, 0, 0, 0, &sid)) return false;
    BOOL member = FALSE;
    const BOOL ok = CheckTokenMembership(nullptr, sid, &member);
    FreeSid(sid);
    return ok && member;
}

using Version = std::array<unsigned, 3>;
// MSI identity uses the existing package convention x.y.z.0; commands
// accept only x.y.z. Never use the upstream executable FileVersion.
bool parse_version(const wchar_t* p, bool msi, Version& result) {
    if (!p) return false;
    for (unsigned part = 0; part < 3; ++part) {
        if (*p < L'0' || *p > L'9' ||
            (*p == L'0' && p[1] >= L'0' && p[1] <= L'9')) return false;
        unsigned n = 0;
        while (*p >= L'0' && *p <= L'9') {
            n = n * 10 + static_cast<unsigned>(*p++ - L'0');
            if (n > (part == 2 ? 65535u : 255u)) return false;
        }
        result[part] = n;
        if (part < 2 && *p++ != L'.') return false;
    }
    return (msi ? wcscmp(p, L".0") == 0 : *p == 0) &&
        result != Version{0,0,0};
}

bool machine_product(Version& installed, std::wstring& product) {
    wchar_t code[39] = {}, next[39] = {};
    // Exactly one related registered machine installation. An absent,
    // duplicate, advertised, per-user or unknown product is not accepted.
    if (MsiEnumRelatedProductsW(upgrade_code, 0, 0, code) != ERROR_SUCCESS ||
        MsiEnumRelatedProductsW(upgrade_code, 0, 1, next) != ERROR_NO_MORE_ITEMS ||
        MsiQueryProductStateW(code) != INSTALLSTATE_DEFAULT) return false;
    wchar_t version[64] = {}, name[64] = {};
    DWORD length = 64;
    if (MsiGetProductInfoExW(code, nullptr, MSIINSTALLCONTEXT_MACHINE,
            L"VersionString", version, &length) != ERROR_SUCCESS ||
        !parse_version(version, true, installed)) return false;
    length = 64;
    if (MsiGetProductInfoExW(code, nullptr, MSIINSTALLCONTEXT_MACHINE,
            L"InstalledProductName", name, &length) != ERROR_SUCCESS ||
        wcscmp(name, L"MRDesk") != 0) return false;
    product = code;
    return true;
}
#endif
}

#ifndef MRDESK_WORKER_RUST_BRIDGE
int wmain(int argc, wchar_t** argv) {
    // No working-directory or PATH-based DLL discovery after startup.
    // The linker restriction is required for imports before wmain.
    if (!SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32)) return 1;
#if !defined(MRDESK_UPDATE_WORKER_HOMOLOGATION) || !defined(MRDESK_WORKER_VERSION)
    (void)argc; (void)argv;
    std::wprintf(L"MRDESK_WORKER_DISABLED\n");
    return 2;
#else
    Version requested = {}, compiled = {}, installed = {};
    if (argc != 3 || wcscmp(argv[1], L"--mrdesk-update-version") != 0 ||
        !parse_version(argv[2], false, requested) ||
        !parse_version(MRDESK_WORKER_VERSION, false, compiled) ||
        requested <= compiled) {
        std::wprintf(L"MRDESK_WORKER_REQUEST_REJECTED\n");
        return 2;
    }
    if (!elevated() || mrdesk_validate_worker_self(signer) != 0) {
        std::wprintf(L"MRDESK_WORKER_IDENTITY_REJECTED\n");
        return 3;
    }
    Gate gate;
    if (mrdesk_gate_open(&gate.root.h, &gate.dir.h, &gate.file.h) != 0) {
        std::wprintf(L"MRDESK_WORKER_GATE_INVALID\n");
        return 4;
    }
    const int admission = mrdesk_gate_try_admission(gate.file.h, 1);
    if (admission != 0) {
        std::wprintf(L"MRDESK_WORKER_GATE_REJECTED=%d\n", admission);
        if (admission == 3) {
            // No raw lock or marker deletion from the ordinary install path.
            // The admission function has already released its reservation.
            const auto pending = mrdesk::pending_status(gate.root.h, gate.dir.h);
            if (pending == mrdesk::PendingStatus::present)
                std::wprintf(L"MRDESK_WORKER_RECOVERY_REQUIRED\n");
            else
                std::wprintf(L"MRDESK_WORKER_RECOVERY_STATE_UNKNOWN\n");
        }
        return 5;
    }
    gate.held = true;
    std::wstring product;
    if (!machine_product(installed, product) || installed != compiled ||
        requested <= installed) {
        std::wprintf(L"MRDESK_WORKER_INSTALLED_VERSION_REJECTED\n");
        return 6;
    }
    std::wprintf(L"MRDESK_WORKER_PRODUCT=%ls\n", product.c_str());
    std::wprintf(L"MRDESK_WORKER_PREFLIGHT_OK\n");
    // Do not return installation success. In this build a verified preflight
    // is deliberately the end of the operation, and the gate is released.
    std::wprintf(L"MRDESK_WORKER_INSTALL_NOT_IMPLEMENTED\n");
    return 20;
#endif
}

#else
// Standalone Rust worker owns all three handles and releases the exclusive
// lock only after the protected staging guard is dropped. No second lease.
extern "C" int mrdesk_worker_preflight(const wchar_t* requested_arg,
    const wchar_t* compiled_arg, HANDLE* root, HANDLE* dir, HANDLE* file) {
    if (!root || !dir || !file || root == dir || root == file || dir == file) return 2;
    *root = *dir = *file = INVALID_HANDLE_VALUE;
    Version requested = {}, compiled = {}, installed = {};
    if (!parse_version(requested_arg, false, requested) ||
        !parse_version(compiled_arg, false, compiled) || requested <= compiled) return 2;
    if (!elevated() || mrdesk_validate_worker_self(signer) != 0) return 3;
    Gate gate;
    if (mrdesk_gate_open(&gate.root.h, &gate.dir.h, &gate.file.h) != 0) return 4;
    const int admission = mrdesk_gate_try_admission(gate.file.h, 1);
    if (admission != 0) return admission == 3 ? 7 : 5;
    gate.held = true;
    std::wstring product;
    if (!machine_product(installed, product) || installed != compiled || requested <= installed)
        return 6;
    *root = gate.root.h; gate.root.h = INVALID_HANDLE_VALUE;
    *dir = gate.dir.h; gate.dir.h = INVALID_HANDLE_VALUE;
    *file = gate.file.h; gate.file.h = INVALID_HANDLE_VALUE;
    gate.held = false;
    return 0;
}
#endif
