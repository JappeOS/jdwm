#include "drm_lease_manager.hpp"
#include "server.hpp"

extern "C" {
#include <wlr/config.h>
#include <wlr/util/log.h>
#if WLR_HAS_DRM_BACKEND
#define static
#include <wlr/backend/drm.h>
#include <wlr/backend/session.h>
#include <wlr/types/wlr_drm_lease_v1.h>
#undef static
#endif
}

namespace zenith {
static bool reserved(wlr_output* output) {
#if WLR_HAS_DRM_BACKEND
	return output->non_desktop && wlr_output_is_drm(output);
#else
	return false;
#endif
}

bool DrmLeaseManager::handle_output(wlr_output* output) {
	if (!reserved(output))
		return false;

#if WLR_HAS_DRM_BACKEND && defined(WLR_JAPPEOS_DRM_LEASE_V1)
	if (protocol_ && wlr_drm_lease_v1_manager_offer_output(protocol_, output)) {
		wlr_log(WLR_INFO, "zenith:drm-lease: offered %s (backend %p)", output->name,
		        static_cast<void*>(output->backend));
		return true;
	}
#endif
	wlr_log(WLR_ERROR, "zenith:drm-lease: reserved %s but leasing unavailable", output->name);
	return true;
}

#if WLR_HAS_DRM_BACKEND && defined(WLR_JAPPEOS_DRM_LEASE_V1)
DrmLeaseManager::DrmLeaseManager(ZenithServer* server) : server_(server) {
	if (!server->session)
		return;

	protocol_ = wlr_drm_lease_v1_manager_create(server->display, server->backend);
	if (!protocol_) {
		wlr_log(WLR_INFO, "zenith:drm-lease: no usable DRM lease devices");
		return;
	}

	request_.notify = request;
	active_.notify = active_changed;
	session_destroy_.notify = session_destroyed;
	destroy_.notify = destroyed;
	wl_signal_add(&protocol_->events.request, &request_);
	wl_signal_add(&protocol_->events.destroy, &destroy_);
	wl_signal_add(&server->session->events.active, &active_);
	wl_signal_add(&server->session->events.destroy, &session_destroy_);
}

DrmLeaseManager::~DrmLeaseManager() {
	shutdown();
}

void DrmLeaseManager::shutdown() {
	if (!protocol_)
		return;

	wl_list_remove(&request_.link);
	wl_list_remove(&active_.link);
	wl_list_remove(&session_destroy_.link);
	wl_list_remove(&destroy_.link);
	revoke_all();
	protocol_ = nullptr;
}

void DrmLeaseManager::destroyed(wl_listener* listener, void*) {
	DrmLeaseManager* self = wl_container_of(listener, self, destroy_);
	self->shutdown();
}

void DrmLeaseManager::session_destroyed(wl_listener* listener, void*) {
	DrmLeaseManager* self = wl_container_of(listener, self, session_destroy_);
	self->shutdown();
}

void DrmLeaseManager::active_changed(wl_listener* listener, void*) {
	DrmLeaseManager* self = wl_container_of(listener, self, active_);
	if (!self->server_->session->active)
		self->revoke_all();
}

void DrmLeaseManager::revoke_all() {
	wlr_drm_lease_device_v1* device;
	wl_list_for_each(device, &protocol_->devices, link) {
		wlr_drm_lease_v1 *lease, *next;
		wl_list_for_each_safe(lease, next, &device->leases, link) {
			wlr_log(WLR_INFO, "zenith:drm-lease: revoking lease on backend %p",
			        static_cast<void*>(device->backend));
			wlr_drm_lease_v1_revoke(lease);
		}
	}
}

bool DrmLeaseManager::eligible(const wlr_drm_lease_request_v1& request) const {
	if (server_->is_shutting_down() || !server_->session->active || request.invalid ||
	    !request.device || request.device->manager != protocol_ || !request.n_connectors)
		return false;

	for (size_t i = 0; i < request.n_connectors; ++i) {
		// Check membership before accessing a potentially withdrawn connector.
		wlr_drm_lease_connector_v1* connector;
		bool offered = false;

		wl_list_for_each(connector, &request.device->connectors, link) {
			if (connector != request.connectors[i])
				continue;

			auto* output = connector->output;
			if (connector->device != request.device || !output ||
			    output->backend != request.device->backend || !reserved(output))
				return false;
			for (const auto& desktop : server_->outputs) {
				if (desktop->wlr_output == output)
					return false;
			}

			offered = true;
			break;
		}

		if (!offered)
			return false;
	}
	return true;
}

void DrmLeaseManager::request(wl_listener* listener, void* data) {
	DrmLeaseManager* self = wl_container_of(listener, self, request_);
	auto* req = static_cast<wlr_drm_lease_request_v1*>(data);
	if (!self->eligible(*req)) {
		wlr_log(WLR_INFO, "zenith:drm-lease: rejected ineligible request");
		wlr_drm_lease_request_v1_reject(req);
		return;
	}

	// Grant destroys the outputs synchronously. wlroots also finishes failed grants.
	const size_t count = req->n_connectors;
	if (wlr_drm_lease_request_v1_grant(req))
		wlr_log(WLR_INFO, "zenith:drm-lease: granted %zu connector(s)", count);
	else
		wlr_log(WLR_ERROR, "zenith:drm-lease: failed to grant %zu connector(s)", count);
}
#else
// Older wlroots builds lack the request and hotplug lifetime fixes.
DrmLeaseManager::DrmLeaseManager(ZenithServer* server) : server_(server) {
	if (server_->session)
		wlr_log(WLR_INFO, "zenith:drm-lease: disabled, patched wlroots required");
}
DrmLeaseManager::~DrmLeaseManager() = default;
#endif
}
