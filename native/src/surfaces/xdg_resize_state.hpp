#pragma once

#include <cstdint>
#include <optional>
#include "util/offset.hpp"
#include "util/wlr/xdg_surface_get_visible_bounds.hpp"

// Keep the size and state of an XDG configure together. Some clients, including
// Wine, ignore floating size hints outside a compositor-driven resize.
class XdgResizeState {
	wlr_xdg_toplevel* toplevel;
	std::optional<uint32_t> finish_serial;
	Size restore_size{};

public:
	explicit XdgResizeState(wlr_xdg_toplevel* toplevel) : toplevel(toplevel) {}

	void reset() {
		restore_size = {};
		clear_resizing();
	}

	void set_resizing(bool active) {
		auto* base = toplevel->base;
		if (!base->initialized || !base->surface->mapped) return;

		if (active) {
			finish_serial.reset();
			if (!toplevel->scheduled.resizing) {
				wlr_xdg_toplevel_set_resizing(toplevel, true);
			}
		} else if (toplevel->scheduled.resizing) {
			// wlroots merges changes made before its next idle dispatch. Wait
			// for the final size to reach the client before clearing the flag.
			if (base->pending.configure_serial == base->scheduled_serial) {
				clear_resizing();
			} else {
				finish_serial = base->scheduled_serial;
			}
		}
	}

	void acknowledge(uint32_t serial) {
		if (finish_serial == serial) clear_resizing();
	}

	void maximize(bool value, Size target) {
		auto* base = toplevel->base;
		if (!base->initialized) return;

		if (value) {
			// A repeated maximize can arrive before the restored buffer.
			if (!toplevel->scheduled.maximized && !toplevel->current.maximized) {
				const auto bounds = xdg_surface_get_visible_bounds(base);
				if (bounds.width > 0 && bounds.height > 0) {
					restore_size = {uint32_t(bounds.width), uint32_t(bounds.height)};
				}
			}
			clear_resizing();
			wlr_xdg_toplevel_set_size(toplevel, target.width, target.height);
		} else if (toplevel->scheduled.maximized) {
			// Restore in one configure. A zero size lets a client which
			// started maximized choose its own initial floating dimensions.
			wlr_xdg_toplevel_set_size(toplevel, restore_size.width, restore_size.height);
			if (restore_size.width && restore_size.height) {
				set_resizing(true);
				set_resizing(false);
			}
		}
		wlr_xdg_toplevel_set_maximized(toplevel, value);
	}

private:
	void clear_resizing() {
		finish_serial.reset();
		if (toplevel->base->initialized && toplevel->scheduled.resizing) {
			wlr_xdg_toplevel_set_resizing(toplevel, false);
		}
	}
};
