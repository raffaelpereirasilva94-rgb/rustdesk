#pragma once
// Presentation-only phases. Never an authorization or transaction input.
enum MRDeskUiPhase : int {
    MRDESK_UI_PREPARE = 0,
    MRDESK_UI_CLOSE = 1,
    MRDESK_UI_PACKAGE = 2,
    MRDESK_UI_INSTALL = 3,
    MRDESK_UI_VERIFY = 4,
    MRDESK_UI_CLEANUP = 5,
    MRDESK_UI_REOPEN = 6,
};
extern "C" int mrdesk_worker_ui_start();
extern "C" void mrdesk_worker_ui_phase(int phase);
extern "C" int mrdesk_worker_ui_finish(int result);
extern "C" void mrdesk_worker_ui_metric(int metric, unsigned long long value);
