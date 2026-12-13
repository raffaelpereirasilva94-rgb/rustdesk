// Independent, read-only presentation for the signed laboratory Worker.
// No installer, paths, credentials, elevated shell or mutation commands.
#include <windows.h>
#include <cstdio>
#include <cwchar>
#pragma comment(lib, "Advapi32.lib")
#include "worker_ui.h"
#pragma comment(lib, "User32.lib")
#pragma comment(lib, "Gdi32.lib")

namespace {
volatile LONG phase = MRDESK_UI_PREPARE;
volatile LONG outcome = -1;
// The window thread owns the start tick. Publish the finish tick before
// the final outcome so the displayed duration stops at completion.
ULONGLONG ui_started_at = 0;
alignas(8) volatile LONG64 ui_finished_at = 0;
HANDLE ui_thread = nullptr;
constexpr wchar_t window_class[] = L"MRDeskUpdateProgressV1";
constexpr UINT_PTR timer_id = 1;
constexpr int close_id = 101;
const wchar_t* const stages[] = {
    L"Preparando atualiza\u00e7\u00e3o", L"Encerrando aplicativo",
    L"Validando pacote", L"Instalando atualiza\u00e7\u00e3o",
    L"Verificando instala\u00e7\u00e3o", L"Finalizando atualiza\u00e7\u00e3o",
    L"Reabrindo MRDesk"
};
const wchar_t* const detail[] = {
    L"Verificando ambiente e atendimentos.",
    L"Encerrando janelas e o \u00edcone da bandeja com seguran\u00e7a.",
    L"Conferindo assinatura e integridade do instalador.",
    L"O Windows Installer est\u00e1 aplicando a nova vers\u00e3o.",
    L"Conferindo os arquivos, o servi\u00e7o e o estado do instalador.",
    L"Concluindo as verifica\u00e7\u00f5es e a limpeza.",
    L"Iniciando o aplicativo na sess\u00e3o do usu\u00e1rio."
};
constexpr COLORREF bg = RGB(23, 27, 36);
constexpr COLORREF white = RGB(252, 252, 252);
constexpr COLORREF muted = RGB(173, 181, 197);
constexpr COLORREF blue = RGB(91, 127, 229);
constexpr COLORREF green = RGB(74, 222, 128);
constexpr COLORREF amber = RGB(251, 191, 36);
LONG read(volatile LONG* p) { return InterlockedCompareExchange(p, 0, 0); }

// Best-effort fixed diagnostic events in the Windows Application log.
// No privileged write to a user path, source registration or raw network
// errors/identities. Unregistered source text can be read from EventData.
void diagnostic(const wchar_t* key, unsigned long long value, WORD type) {
    wchar_t message[160] = {};
    if (swprintf_s(message, _countof(message), L"%ls=%llu", key, value) < 0) return;
    OutputDebugStringW(message);
    HANDLE source = RegisterEventSourceW(nullptr, L"MRDesk");
    if (!source) return;
    const wchar_t* strings[] = {message};
    ReportEventW(source, type, 0, 0x4D52, nullptr, 1, 0, strings, nullptr);
    DeregisterEventSource(source);
}

void text(HDC dc, const wchar_t* value, RECT box, int size,
          COLORREF color, int weight = FW_NORMAL, UINT align = DT_LEFT) {
    const int dpi = GetDeviceCaps(dc, LOGPIXELSY);
    HFONT font = CreateFontW(-MulDiv(size, dpi, 72), 0, 0, 0, weight, FALSE,
        FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Segoe UI");
    HGDIOBJ old = font ? SelectObject(dc, font) : nullptr;
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, color);
    DrawTextW(dc, value, -1, &box, align | DT_NOPREFIX | DT_WORDBREAK);
    if (old && old != HGDI_ERROR) SelectObject(dc, old);
    if (font) DeleteObject(font);
}
void fill(HDC dc, RECT box, COLORREF color) {
    HBRUSH brush = CreateSolidBrush(color);
    if (brush) { FillRect(dc, &box, brush); DeleteObject(brush); }
}
LRESULT CALLBACK proc(HWND hwnd, UINT message, WPARAM wp, LPARAM lp) {
    switch (message) {
    case WM_CREATE:
        ui_started_at = GetTickCount64();
        if (!SetTimer(hwnd, timer_id, 200, nullptr)) return -1;
        return 0;
    case WM_TIMER:
        if (wp == timer_id) {
            const LONG result = read(&outcome);
            if (result >= 0) {
                HWND button = GetDlgItem(hwnd, close_id);
                if (button) EnableWindow(button, TRUE);
                HMENU menu = GetSystemMenu(hwnd, FALSE);
                if (menu) EnableMenuItem(menu, SC_CLOSE, MF_BYCOMMAND | MF_ENABLED);
            }
            static LONG last_phase = -1, last_outcome = -2;
            const LONG current = read(&phase);
            // Refresh activity and elapsed time while the transaction runs.
            // The animation is not a measurement of installation progress.
            if (result < 0 || last_phase != current || last_outcome != result) {
                last_phase = current; last_outcome = result;
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            return 0;
        }
        break;
    case WM_COMMAND:
        if (LOWORD(wp) == close_id && read(&outcome) >= 0) {
            DestroyWindow(hwnd);
            return 0;
        }
        break;
    case WM_CLOSE:
        // Do not present a cancel control after consent; closing the window
        // must never terminate the transaction or release its guards.
        if (read(&outcome) >= 0) DestroyWindow(hwnd);
        return 0;
    case WM_ERASEBKGND:
        return 1;
    case WM_PAINT: {
        PAINTSTRUCT ps = {};
        HDC target = BeginPaint(hwnd, &ps);
        RECT area = {};
        GetClientRect(hwnd, &area);
        // Buffer the complete frame to avoid flicker during animation.
        // Fall back to the paint DC if GDI cannot allocate a buffer.
        HDC buffer = CreateCompatibleDC(target);
        HBITMAP bitmap = buffer && area.right > 0 && area.bottom > 0 ?
            CreateCompatibleBitmap(target, area.right, area.bottom) : nullptr;
        HGDIOBJ previous = bitmap ? SelectObject(buffer, bitmap) : nullptr;
        const bool buffered = previous && previous != HGDI_ERROR;
        HDC dc = buffered ? buffer : target;
        fill(dc, area, bg);
        const int x = 24, width = area.right - 48;
        const LONG p = read(&phase), result = read(&outcome);
        const ULONGLONG end = result < 0 ? GetTickCount64() :
            static_cast<ULONGLONG>(InterlockedCompareExchange64(&ui_finished_at, 0, 0));
        const ULONGLONG elapsed = end >= ui_started_at ? end - ui_started_at : 0;
        text(dc, L"MR", {x, 18, x+54, 53}, 21, blue, FW_BOLD);
        text(dc, L"Desk", {x+49, 18, x+150, 53}, 21, white, FW_BOLD);
        text(dc, L"Atualiza\u00e7\u00e3o", {x+155, 25, area.right-x, 52}, 11, muted, FW_NORMAL, DT_RIGHT);
        fill(dc, {x, 61, x+width, 62}, RGB(52,58,70));
        const wchar_t* heading = result == 0 ? L"Atualiza\u00e7\u00e3o confirmada" :
            result == 2 ? L"Atualiza\u00e7\u00e3o cancelada" :
            result == 3 ? L"Instala\u00e7\u00e3o conclu\u00edda com pend\u00eancia" :
            result == 4 ? L"Reabertura n\u00e3o confirmada" :
            result >= 0 ? L"Atualiza\u00e7\u00e3o n\u00e3o confirmada" : stages[p];
        const wchar_t* description = result == 0 ? L"Vers\u00e3o instalada, validada e reaberta na sua sess\u00e3o." :
            result == 2 ? L"Nenhuma instala\u00e7\u00e3o foi iniciada." :
            result == 3 ? L"A instala\u00e7\u00e3o foi validada, mas a limpeza requer revis\u00e3o." :
            result == 4 ? L"Instala\u00e7\u00e3o validada. Se a janela n\u00e3o abrir, inicie o MRDesk pelo menu Iniciar." :
            result >= 0 ? L"Verifique o estado do MRDesk antes de tentar novamente. Se necess\u00e1rio, solicite suporte." : detail[p];
        text(dc, heading, {x, 80, x+width, 118}, 16,
            result == 0 ? green : result >= 0 ? amber : white, FW_SEMIBOLD);
        text(dc, description, {x, 120, x+width, 176}, 11, muted);
        // Indeterminate activity only. Hide the moving bar on every final
        // outcome; never infer a percentage from the passage of time.
        if (result < 0 && width >= 8) {
            const int segment = width / 4;
            const int travel = width - segment;
            const int step = static_cast<int>((elapsed / 8) % (2 * travel));
            const int offset = step <= travel ? step : 2 * travel - step;
            fill(dc, {x, 182, x+width, 188}, RGB(52,58,70));
            fill(dc, {x+offset, 182, x+offset+segment, 188}, blue);
        }
        // Show completed phases, never an invented percentage or ETA.
        for (int i = 0; i < 7; ++i) {
            const int y = 200 + i * 30;
            const bool done = i < p || (result == 0 && i <= MRDESK_UI_REOPEN);
            const bool current = result < 0 && i == p;
            fill(dc, {x, y+4, x+10, y+14}, done ? green : current ? blue : RGB(72,80,96));
            text(dc, stages[i], {x+22, y, x+width, y+27}, 11,
                done || current ? white : muted, current ? FW_SEMIBOLD : FW_NORMAL);
        }
        fill(dc, {x, 422, x+width, 423}, RGB(52,58,70));
        const ULONGLONG seconds = elapsed / 1000;
        wchar_t duration[96] = {};
        if (swprintf_s(duration, _countof(duration), L"Tempo decorrido: %02llu:%02llu",
            seconds / 60, seconds % 60) >= 0)
            text(dc, duration, {x, 434, x+width-110, 456}, 11, white, FW_SEMIBOLD);
        text(dc, result < 0 ? L"Aguarde. N\u00e3o desligue o computador." :
            L"Voc\u00ea pode fechar esta janela.", {x, 458, x+width-110, 498}, 10, muted);
        if (buffered) {
            BitBlt(target, 0, 0, area.right, area.bottom, buffer, 0, 0, SRCCOPY);
            SelectObject(buffer, previous);
        }
        if (bitmap) DeleteObject(bitmap);
        if (buffer) DeleteDC(buffer);
        EndPaint(hwnd, &ps);
        return 0;
    }
    case WM_DESTROY:
        KillTimer(hwnd, timer_id);
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, message, wp, lp);
}

struct Start { HANDLE ready; volatile LONG ok; };
DWORD WINAPI window_thread(void* context) {
    auto* start = static_cast<Start*>(context);
    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSW wc = {};
    wc.lpfnWndProc = proc;
    wc.hInstance = instance;
    wc.lpszClassName = window_class;
    // Explicit wide resource identifiers: independent of the UNICODE macro.
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512)); // IDC_ARROW
    wc.hIcon = LoadIconW(nullptr, MAKEINTRESOURCEW(32512)); // IDI_APPLICATION
    const ATOM registered = RegisterClassW(&wc);
    HWND hwnd = nullptr;
    if (registered) {
        RECT box = {0, 0, 470, 510};
        const DWORD style = WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX | WS_CLIPCHILDREN;
        AdjustWindowRectEx(&box, style, FALSE, 0);
        RECT work = {};
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
        const int w = box.right - box.left, h = box.bottom - box.top;
        hwnd = CreateWindowExW(0, window_class, L"MRDesk - Atualiza\u00e7\u00e3o",
            style, work.left+(work.right-work.left-w)/2,
            work.top+(work.bottom-work.top-h)/2, w, h,
            nullptr, nullptr, instance, nullptr);
    }
    if (hwnd) {
        HWND button = CreateWindowExW(0, L"BUTTON", L"Fechar",
            WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON | WS_DISABLED,
            350, 446, 96, 32, hwnd,
            reinterpret_cast<HMENU>(static_cast<INT_PTR>(close_id)), instance, nullptr);
        if (!button) { DestroyWindow(hwnd); hwnd = nullptr; }
        else {
            SendMessageW(button, WM_SETFONT,
                reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
            HMENU menu = GetSystemMenu(hwnd, FALSE);
            if (menu) EnableMenuItem(menu, SC_CLOSE, MF_BYCOMMAND | MF_GRAYED);
            ShowWindow(hwnd, SW_SHOWNORMAL);
            UpdateWindow(hwnd);
        }
    }
    InterlockedExchange(&start->ok, hwnd ? 1 : 0);
    SetEvent(start->ready);
    // The caller owns start until this signal. Do not access it afterwards.
    if (!hwnd) return 1;
    MSG msg = {};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    return 0;
}
}

extern "C" int mrdesk_worker_ui_start() {
    if (ui_thread) return 1;
    Start start = {CreateEventW(nullptr, TRUE, FALSE, nullptr), 0};
    if (!start.ready) return 1;
    ui_thread = CreateThread(nullptr, 0, window_thread, &start, 0, nullptr);
    if (!ui_thread) { CloseHandle(start.ready); return 1; }
    // Startup is before any destructive action. Keep the context live.
    const DWORD wait = WaitForSingleObject(start.ready, INFINITE);
    CloseHandle(start.ready);
    if (wait != WAIT_OBJECT_0 || read(&start.ok) != 1) {
        WaitForSingleObject(ui_thread, INFINITE);
        CloseHandle(ui_thread); ui_thread = nullptr;
        return 1;
    }
    diagnostic(L"MRDESK_WORKER_UI_PHASE", MRDESK_UI_PREPARE, EVENTLOG_INFORMATION_TYPE);
    return 0;
}

extern "C" void mrdesk_worker_ui_phase(int next) {
    if (next < MRDESK_UI_PREPARE || next > MRDESK_UI_REOPEN) return;
    InterlockedExchange(&phase, next);
    std::fprintf(stderr, "MRDESK_WORKER_UI_PHASE=%d\n", next);
    if (ui_thread) diagnostic(L"MRDESK_WORKER_UI_PHASE", next, EVENTLOG_INFORMATION_TYPE);
}

extern "C" void mrdesk_worker_ui_metric(int metric, unsigned long long value) {
    static const wchar_t* const keys[] = {
        L"MRDESK_WORKER_TIMING_DESKTOP_CLOSE_MS",
        L"MRDESK_WORKER_TIMING_MANIFEST_MS",
        L"MRDESK_WORKER_TIMING_DOWNLOAD_AND_STAGE_MS",
        L"MRDESK_WORKER_TIMING_PREPARE_MS",
        L"MRDESK_WORKER_TIMING_TRANSACTION_MS",
        L"MRDESK_WORKER_TIMING_CLEANUP_MS",
        L"MRDESK_WORKER_TIMING_MSI_MS",
        L"MRDESK_WORKER_TIMING_INITIAL_REGISTRATION_MS",
        L"MRDESK_WORKER_TIMING_PAYLOAD_MS",
        L"MRDESK_WORKER_TIMING_INSTALLER_IDLE_WAIT_MS",
        L"MRDESK_WORKER_TIMING_FINAL_REGISTRATION_MS",
        L"MRDESK_WORKER_CACHE_HIT",
        L"MRDESK_WORKER_STAGE_CLEANUP_STATUS",
        L"MRDESK_WORKER_MSI_RESULT",
        L"MRDESK_WORKER_INSTALLED_PAYLOAD_MATCH_COUNT",
        L"MRDESK_WORKER_REOPEN_RESULT",
        L"MRDESK_WORKER_TIMING_REOPEN_MS",
        L"MRDESK_WORKER_REOPEN_WIN32_ERROR",
        L"MRDESK_WORKER_REOPEN_SHELL_HRESULT"
    };
    if (!ui_thread || metric < 0 || metric >= static_cast<int>(_countof(keys))) return;
    diagnostic(keys[metric], value, EVENTLOG_INFORMATION_TYPE);
}

extern "C" int mrdesk_worker_ui_finish(int result) {
    if (!ui_thread) return 1;
    diagnostic(L"MRDESK_WORKER_UI_RESULT", result,
        result == 0 ? EVENTLOG_INFORMATION_TYPE : EVENTLOG_WARNING_TYPE);
    InterlockedExchange64(&ui_finished_at, static_cast<LONG64>(GetTickCount64()));
    InterlockedExchange(&outcome, result);
    WaitForSingleObject(ui_thread, INFINITE);
    CloseHandle(ui_thread); ui_thread = nullptr;
    return 0;
}
