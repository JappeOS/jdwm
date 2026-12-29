#pragma once
#include "drm-lease-v1-client.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <list>
#include <string>
#include <unistd.h>

namespace probe {
inline void check(bool ok, const char* message) {
	if (!ok) {
		std::fprintf(stderr, "%s\n", message);
		std::exit(1);
	}
}

struct Connector {
	wp_drm_lease_device_v1* device;
	wp_drm_lease_connector_v1* proxy;
	std::string name{};
	uint32_t id = 0;
	bool withdrawn = false;

	static const wp_drm_lease_connector_v1_listener listener;
};

struct Client {
	wl_display* display;
	wl_registry* registry;
	std::list<wp_drm_lease_device_v1*> devices;
	std::list<Connector> connectors;

	static const wp_drm_lease_device_v1_listener device_listener;
	static const wl_registry_listener registry_listener;

	explicit Client(wl_display* connection) : display(connection) {
		check(display, "Cannot connect to Wayland");
		registry = wl_display_get_registry(display);
		wl_registry_add_listener(registry, &registry_listener, this);
	}

	~Client() {
		for (auto& offer : connectors)
			wp_drm_lease_connector_v1_destroy(offer.proxy);
		for (auto* device : devices)
			wp_drm_lease_device_v1_destroy(device);
		wl_registry_destroy(registry);
		wl_display_disconnect(display);
	}

	Connector* find(const char* name) {
		Connector* found = nullptr;
		for (auto& offer : connectors) {
			if (offer.withdrawn || offer.name != name)
				continue;
			check(!found, "Ambiguous connector name");
			found = &offer;
		}
		return found;
	}
};

inline wp_drm_lease_request_v1* request(const Connector& offer) {
	auto* req = wp_drm_lease_device_v1_create_lease_request(offer.device);
	wp_drm_lease_request_v1_request_connector(req, offer.proxy);
	return req;
}

struct Lease {
	wp_drm_lease_v1* proxy;
	int fd = -1;
	int finished = 0;

	static const wp_drm_lease_v1_listener listener;

	explicit Lease(wp_drm_lease_request_v1* req) : proxy(wp_drm_lease_request_v1_submit(req)) {
		wp_drm_lease_v1_add_listener(proxy, &listener, this);
	}
	~Lease() {
		wp_drm_lease_v1_destroy(proxy);
		if (fd >= 0)
			close(fd);
	}
};

inline const wp_drm_lease_connector_v1_listener Connector::listener{
	[](void* data, auto*, const char* name) { static_cast<Connector*>(data)->name = name; },
	[](void*, auto*, const char*) {},
	[](void* data, auto*, uint32_t id) { static_cast<Connector*>(data)->id = id; },
	[](void*, auto*) {},
	[](void* data, auto*) { static_cast<Connector*>(data)->withdrawn = true; },
};

inline const wp_drm_lease_device_v1_listener Client::device_listener{
	[](void*, auto*, int fd) { close(fd); },
	[](void* data, auto* device, wp_drm_lease_connector_v1* proxy) {
		auto& offers = static_cast<Client*>(data)->connectors;
		offers.push_back({device, proxy});
		wp_drm_lease_connector_v1_add_listener(proxy, &Connector::listener, &offers.back());
	},
	[](void*, auto*) {},
	[](void*, auto*) {},
};

inline const wl_registry_listener Client::registry_listener{
	[](void* data, wl_registry* registry, uint32_t name, const char* interface, uint32_t) {
		if (std::strcmp(interface, wp_drm_lease_device_v1_interface.name) != 0)
			return;
		auto* device = static_cast<wp_drm_lease_device_v1*>(
			wl_registry_bind(registry, name, &wp_drm_lease_device_v1_interface, 1));
		static_cast<Client*>(data)->devices.push_back(device);
		wp_drm_lease_device_v1_add_listener(device, &device_listener, data);
	},
	[](void*, auto*, uint32_t) {},
};

inline const wp_drm_lease_v1_listener Lease::listener{
	[](void* data, auto*, int fd) {
		auto* lease = static_cast<Lease*>(data);
		check(lease->fd < 0 && !lease->finished, "Unexpected lease FD");
		lease->fd = fd;
	},
	[](void* data, auto*) { ++static_cast<Lease*>(data)->finished; },
};
}
