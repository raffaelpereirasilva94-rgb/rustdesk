// MRDesk: verify the actual Windows trust result and extract the verified
// primary signer's certificate SHA-256. Never install trust or launch MSI.
#include <windows.h>
#include <wintrust.h>
#include <softpub.h>
#include <wincrypt.h>
#include <cstring>

extern "C" int mrdesk_verify_authenticode(
    const wchar_t* path, HANDLE file, unsigned char* fingerprint) {
    if (!path || !file || file == INVALID_HANDLE_VALUE || !fingerprint) {
        return 1;
    }
    WINTRUST_FILE_INFO info = {};
    info.cbStruct = sizeof(info);
    info.pcwszFilePath = path;
    info.hFile = file;

    WINTRUST_DATA data = {};
    data.cbStruct = sizeof(data);
    data.dwUIChoice = WTD_UI_NONE;
    data.fdwRevocationChecks = WTD_REVOKE_WHOLECHAIN;
    data.dwUnionChoice = WTD_CHOICE_FILE;
    data.pFile = &info;
    data.dwStateAction = WTD_STATEACTION_VERIFY;
    data.dwProvFlags = WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT |
                       WTD_DISABLE_MD2_MD4 | WTD_LIFETIME_SIGNING_FLAG;
    data.dwUIContext = WTD_UICONTEXT_EXECUTE;

    GUID policy = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    const LONG trust = WinVerifyTrust(
        reinterpret_cast<HWND>(INVALID_HANDLE_VALUE), &policy, &data);
    int result = 2;
    if (trust == ERROR_SUCCESS && data.hWVTStateData) {
        result = 3;
        CRYPT_PROVIDER_DATA* provider =
            WTHelperProvDataFromStateData(data.hWVTStateData);
        CRYPT_PROVIDER_SGNR* signer = provider
            ? WTHelperGetProvSignerFromChain(provider, 0, FALSE, 0)
            : nullptr;
        CRYPT_PROVIDER_CERT* leaf = signer
            ? WTHelperGetProvCertFromChain(signer, 0) : nullptr;
        if (signer && signer->dwError == ERROR_SUCCESS && signer->psSigner &&
            signer->psSigner->HashAlgorithm.pszObjId &&
            std::strcmp(signer->psSigner->HashAlgorithm.pszObjId,
                        szOID_NIST_sha256) == 0 &&
            leaf && leaf->pCert && leaf->pCert->pbCertEncoded) {
            DWORD length = 32;
            if (CryptHashCertificate2(L"SHA256", 0, nullptr,
                    leaf->pCert->pbCertEncoded, leaf->pCert->cbCertEncoded,
                    fingerprint, &length) && length == 32) {
                result = 0;
            }
        }
    }
    data.dwStateAction = WTD_STATEACTION_CLOSE;
    WinVerifyTrust(reinterpret_cast<HWND>(INVALID_HANDLE_VALUE), &policy, &data);
    return result;
}
