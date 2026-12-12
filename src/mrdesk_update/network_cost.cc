// Read-only Windows network-cost observation. No settings are changed.
#include <windows.h>
#include <netlistmgr.h>
#include <objbase.h>

extern "C" int mrdesk_network_unrestricted() {
    const HRESULT initialized = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(initialized)) return 0;
    INetworkCostManager* manager = nullptr;
    const HRESULT created = CoCreateInstance(__uuidof(NetworkListManager), nullptr,
        CLSCTX_ALL, __uuidof(INetworkCostManager), reinterpret_cast<void**>(&manager));
    DWORD cost = NLM_CONNECTION_COST_UNKNOWN;
    bool allowed = false;
    if (SUCCEEDED(created) && manager) {
        // NULL selects the preferred machine Internet connection, not
        // a per-destination route. Unknown or any cost flag defers work.
        allowed = manager->GetCost(&cost, nullptr) == S_OK &&
            cost == NLM_CONNECTION_COST_UNRESTRICTED;
        manager->Release();
    }
    CoUninitialize();
    return allowed ? 1 : 0;
}
