#pragma once
// Minimal server fixture for compiling the production adapter without Flutter.
#include <vector>
#include <wayland-server.h>
extern "C" {
#define static
#include <wlr/backend/drm.h>
#undef static
}

struct ZenithOutput {
	struct wlr_output* wlr_output;
};

struct ZenithServer {
	wl_display* display;
	wlr_backend* backend;
	wlr_session* session;
	std::vector<ZenithOutput*> outputs{};
	bool stopping = false;
	bool is_shutting_down() const { return stopping; }
};
