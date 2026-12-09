// Internal persistent transaction record. No CLI, no installer invocation.
// The caller must hold the validated exclusive Gate V3 lease throughout.
// A pending marker is not a trusted signed manifest or installation permit.
#pragma once
#include <windows.h>
#include <string>
#include <array>

namespace mrdesk {
struct InstallRecord {
    std::wstring old_product;
    std::wstring new_product;
    std::wstring old_version; // canonical x.y.z
    std::wstring new_version;
    unsigned long long size = 0;
    std::array<unsigned char, 32> sha256 = {};
};

enum class PendingStatus { absent, present, unknown };

// This object owns only the marker created in this live transaction.
// Destruction closes the handle without deleting the marker.
class InstallPending {
public:
    InstallPending() = default;
    ~InstallPending();
    InstallPending(const InstallPending&) = delete;
    InstallPending& operator=(const InstallPending&) = delete;

    // Caller supplies metadata from independently verified signed manifest
    // and read-only MSI identity inspection, not from CLI or an old marker.
    bool create(HANDLE gate_root, HANDLE gate_dir, const InstallRecord& record);
    // Only after successful MSI result AND independent post-install checks.
    // This is not a recovery method and cannot adopt an existing marker.
    bool complete_live_success();
    // Verify the live, flushed record without changing or removing it.
    bool durable() const;
private:
    HANDLE marker_ = INVALID_HANDLE_VALUE;
    std::wstring path_;
    std::string payload_;
    bool flushed_ = false;
};

// Read-only diagnostic. Never removes a pending object or grants admission.
PendingStatus pending_status(HANDLE gate_root, HANDLE gate_dir);

// Existing record observation only. Requires exclusive raw Gate reservation.
// Caller owns marker_out on success; no DELETE or write access is granted.
bool read_pending(HANDLE gate_root, HANDLE gate_dir, unsigned char* output,
    unsigned capacity, unsigned* written, HANDLE* marker_out);

#ifdef MRDESK_WORKER_RUST_BRIDGE
// Internal finalization primitive, not a recovery decision. Caller must
// retain the exclusive raw Gate and independent signed-release, installed
// payload and transaction completion evidence. Consumes the observed
// read-only marker handle on all returns. No CLI or arbitrary path.
bool clear_verified_pending(HANDLE gate_root, HANDLE gate_dir, HANDLE observed,
    const InstallRecord& verified);
#endif
}
