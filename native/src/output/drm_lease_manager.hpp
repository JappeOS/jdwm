#pragma once
#include <wayland-server-core.h>

struct ZenithServer;
struct wlr_drm_lease_v1_manager;
struct wlr_drm_lease_request_v1;
struct wlr_output;

namespace zenith {

// Handles DRM leasing. Wayland thread only.
// Wlroots owns the protocol, connectors and leases.
class DrmLeaseManager {
public:
	explicit DrmLeaseManager(ZenithServer* server);
	~DrmLeaseManager();
	DrmLeaseManager(const DrmLeaseManager&) = delete;
	DrmLeaseManager& operator=(const DrmLeaseManager&) = delete;

	// Reserved outputs must never enter the desktop, even if offering fails.
	bool handle_output(wlr_output* output);

private:
	ZenithServer* server_;
	wlr_drm_lease_v1_manager* protocol_ = nullptr;
	wl_listener request_{}, active_{}, session_destroy_{}, destroy_{};

	static void request(wl_listener*, void*);
	static void active_changed(wl_listener*, void*);
	static void session_destroyed(wl_listener*, void*);
	static void destroyed(wl_listener*, void*);
	bool eligible(const wlr_drm_lease_request_v1& request) const;
	void revoke_all();
	void shutdown();
};
}
