// Stable technician installer only. This file is compiled by the opt-in
// staging transformation, never into the desktop, Worker or client.
#include "pch.h"
#include <windows.h>
#include <wincrypt.h>
#include <msiquery.h>
#include <objbase.h>
#include <cwchar>
#include <cstring>
#include "MRDeskProductionCertificate.h"

#pragma comment(lib, "Crypt32.lib")
#pragma comment(lib, "Ole32.lib")

namespace {
constexpr wchar_t kConsent[] = L"MRDESK_TRUST_PRODUCTION";
constexpr wchar_t kTrust[] = L"MRDeskBootstrapTrust";
constexpr wchar_t kRollback[] = L"MRDeskBootstrapRollback";
constexpr wchar_t kPrefix[] = L"MRDesk Producao (MSI transaction) ";
constexpr BYTE kPin[] = {
    0xbb,0x59,0xfb,0x9e,0x67,0x0d,0xe2,0x27,0x8a,0x78,0xe4,0x8a,0x4c,0x4c,0x3e,0x2c,
    0xcc,0x02,0x9f,0x53,0x82,0x00,0xaa,0xed,0xb8,0x3f,0xcb,0x32,0x74,0xd8,0x7e,0xa4
};

void log(MSIHANDLE install, const wchar_t* msg) {
    const MSIHANDLE record = MsiCreateRecord(0);
    if (record) {
        MsiRecordSetStringW(record, 0, msg);
        MsiProcessMessage(install, INSTALLMESSAGE_INFO, record);
        MsiCloseHandle(record);
    }
}
UINT fail(MSIHANDLE install, const wchar_t* msg) {
    log(install, msg);
    const MSIHANDLE record = MsiCreateRecord(0);
    if (record) {
        MsiRecordSetStringW(record, 0, msg);
        MsiProcessMessage(install, INSTALLMESSAGE_ERROR, record);
        MsiCloseHandle(record);
    }
    return ERROR_INSTALL_FAILURE;
}
template <size_t N>
bool property(MSIHANDLE install, const wchar_t* key, wchar_t (&value)[N]) {
    DWORD count = static_cast<DWORD>(N);
    return MsiGetPropertyW(install, key, value, &count) == ERROR_SUCCESS;
}
struct Cert {
    PCCERT_CONTEXT value = nullptr;
    ~Cert() { if (value) CertFreeCertificateContext(value); }
};
struct Store {
    HCERTSTORE value = nullptr;
    ~Store() { if (value) CertCloseStore(value, 0); }
};
bool exact(PCCERT_CONTEXT cert) {
    return cert && cert->cbCertEncoded == sizeof(kMRDeskProductionDer) &&
        std::memcmp(cert->pbCertEncoded, kMRDeskProductionDer, sizeof(kMRDeskProductionDer)) == 0;
}
bool fixed_identity() {
    BYTE hash[32] = {};
    DWORD size = sizeof(hash);
    return CryptHashCertificate2(L"SHA256", 0, nullptr, kMRDeskProductionDer,
        static_cast<DWORD>(sizeof(kMRDeskProductionDer)), hash, &size) &&
        size == sizeof(kPin) && std::memcmp(hash, kPin, sizeof(kPin)) == 0;
}
bool open_root(Store& store) {
    store.value = CertOpenStore(CERT_STORE_PROV_SYSTEM_W, 0, 0,
        CERT_SYSTEM_STORE_LOCAL_MACHINE | CERT_STORE_OPEN_EXISTING_FLAG, L"ROOT");
    return store.value != nullptr;
}
// CertEnum frees the previous context. Never use a subject/name-only match.
bool find_exact(HCERTSTORE store, Cert& result) {
    PCCERT_CONTEXT item = nullptr;
    while ((item = CertEnumCertificatesInStore(store, item)) != nullptr) {
        if (exact(item)) {
            result.value = item;
            return true;
        }
    }
    return GetLastError() == static_cast<DWORD>(CRYPT_E_NOT_FOUND) ||
           GetLastError() == ERROR_NO_MORE_FILES;
}
bool marker(MSIHANDLE install, wchar_t (&name)[96], bool& consent) {
    wchar_t data[64] = {};
    if (!property(install, L"CustomActionData", data) ||
        (data[0] != L'0' && data[0] != L'1') || data[1] != L':' ||
        std::wcslen(data + 2) != 38) return false;
    GUID guid = {};
    wchar_t canonical[40] = {};
    if (FAILED(CLSIDFromString(data + 2, &guid)) ||
        !StringFromGUID2(guid, canonical, 40) ||
        std::wcscmp(canonical, data + 2) != 0) return false;
    consent = data[0] == L'1';
    return swprintf_s(name, L"%ls%ls", kPrefix, canonical) > 0;
}
bool owned(PCCERT_CONTEXT cert, const wchar_t* name) {
    wchar_t actual[96] = {};
    DWORD bytes = sizeof(actual);
    const size_t expected = (std::wcslen(name) + 1) * sizeof(wchar_t);
    return CertGetCertificateContextProperty(cert, CERT_FRIENDLY_NAME_PROP_ID, actual, &bytes) &&
        bytes == expected && std::memcmp(actual, name, expected) == 0;
}
} // namespace

// Read-only immediate action: pass only a bounded, internally generated nonce
// and explicit full-UI consent. No caller supplied paths or certificate bytes.
UINT __stdcall MRDeskBootstrapPrepare(MSIHANDLE install) {
    wchar_t ui[16] = {}, consent[16] = {}, disabled[16] = {};
    if (!property(install, L"UILevel", ui) ||
        !property(install, kConsent, consent) ||
        !property(install, L"RollbackDisabled", disabled))
        return fail(install, L"MRDesk: cannot read installer security state.");
    if (disabled[0]) return fail(install, L"MRDesk: rollback must be enabled.");
    GUID nonce = {};
    wchar_t guid[40] = {}, data[64] = {};
    if (FAILED(CoCreateGuid(&nonce)) || !StringFromGUID2(nonce, guid, 40) ||
        swprintf_s(data, L"%lc:%ls",
            (std::wcscmp(ui, L"5") == 0 && std::wcscmp(consent, L"1") == 0) ? L'1' : L'0', guid) <= 0 ||
        MsiSetPropertyW(install, kRollback, data) != ERROR_SUCCESS ||
        MsiSetPropertyW(install, kTrust, data) != ERROR_SUCCESS)
        return fail(install, L"MRDesk: cannot prepare certificate transaction.");
    return ERROR_SUCCESS;
}

// SYSTEM/deferred, before provisioning the Gate or starting the service.
UINT __stdcall MRDeskBootstrapTrust(MSIHANDLE install) {
    wchar_t name[96] = {};
    bool consent = false;
    Store store;
    Cert found, public_cert, added;
    if (!MsiGetMode(install, MSIRUNMODE_SCHEDULED) ||
        !marker(install, name, consent) || !fixed_identity() ||
        !open_root(store) || !find_exact(store.value, found))
        return fail(install, L"MRDesk: production certificate validation failed.");
    public_cert.value = CertCreateCertificateContext(X509_ASN_ENCODING, kMRDeskProductionDer,
        static_cast<DWORD>(sizeof(kMRDeskProductionDer)));
    if (!public_cert.value || CertVerifyTimeValidity(nullptr, public_cert.value->pCertInfo) != 0)
        return fail(install, L"MRDesk: production certificate expired or invalid.");
    if (found.value) {
        log(install, L"MRDESK_BOOTSTRAP_ROOT_PRESERVED");
        return ERROR_SUCCESS;
    }
    if (!consent)
        return fail(install, L"MRDesk: production certificate is not trusted. Use the full installer and explicitly authorize the internal root, or contact IT.");
    // Mark only the newly added public certificate before adding it. ADD_NEW
    // refuses to overwrite any pre-existing context/properties.
    CRYPT_DATA_BLOB label = {
        static_cast<DWORD>((std::wcslen(name) + 1) * sizeof(wchar_t)),
        reinterpret_cast<BYTE*>(name)
    };
    if (!CertSetCertificateContextProperty(public_cert.value, CERT_FRIENDLY_NAME_PROP_ID, 0, &label) ||
        !CertAddCertificateContextToStore(store.value, public_cert.value, CERT_STORE_ADD_NEW, &added.value))
        return fail(install, L"MRDesk: cannot add the approved public certificate.");
    if (!exact(added.value) || !owned(added.value, name)) {
        // Only the context returned by ADD_NEW is eligible here.
        PCCERT_CONTEXT context = added.value;
        added.value = nullptr;
        if (!CertDeleteCertificateFromStore(context))
            log(install, L"MRDESK_BOOTSTRAP_ROOT_MANUAL_REVIEW_REQUIRED");
        return fail(install, L"MRDesk: certificate transaction marker not persisted.");
    }
    // Check the store again, not just the returned context.
    Cert recheck;
    if (!find_exact(store.value, recheck) || !recheck.value || !owned(recheck.value, name))
        return fail(install, L"MRDesk: cannot confirm installed certificate.");
    log(install, L"MRDESK_BOOTSTRAP_ROOT_ADDED");
    return ERROR_SUCCESS;
}

UINT __stdcall MRDeskBootstrapRollback(MSIHANDLE install) {
    wchar_t name[96] = {};
    bool consent = false;
    if (!MsiGetMode(install, MSIRUNMODE_ROLLBACK) ||
        !marker(install, name, consent) || !fixed_identity())
        return fail(install, L"MRDesk: invalid certificate rollback state.");
    if (!consent) return ERROR_SUCCESS;
    Store store;
    Cert found;
    if (!open_root(store) || !find_exact(store.value, found))
        return fail(install, L"MRDesk: certificate rollback requires IT review.");
    if (!found.value || !owned(found.value, name)) return ERROR_SUCCESS;
    PCCERT_CONTEXT context = found.value;
    found.value = nullptr;
    if (!CertDeleteCertificateFromStore(context))
        return fail(install, L"MRDesk: certificate rollback requires IT review.");
    log(install, L"MRDESK_BOOTSTRAP_ROOT_ROLLED_BACK");
    return ERROR_SUCCESS;
}
