#include "surfaces/xdg_resize_state.hpp"

#include <cassert>
#include <sys/socket.h>
#include <unistd.h>

// Exercise the real wlroots configure setters and idle coalescing without a
// display backend. Stand in for the client only at dispatch and acknowledgement.
int main() {
	auto* display = wl_display_create();
	assert(display);
	int sockets[2];
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0) return 1;
	wlr_xdg_client client{};
	client.client = wl_client_create(display, sockets[0]);
	assert(client.client);
	wlr_surface surface{};
	surface.mapped = true;
	wlr_xdg_surface base{};
	base.client = &client;
	base.surface = &surface;
	base.initialized = true;
	wlr_xdg_toplevel toplevel{};
	toplevel.base = &base;
	XdgResizeState resize(&toplevel);
	auto dispatch = [&] {
		assert(base.configure_idle);
		wl_event_source_remove(base.configure_idle);
		base.configure_idle = nullptr;
		return base.scheduled_serial;
	};
	auto ack = [&](uint32_t serial) {
		base.pending.configure_serial = serial;
		resize.acknowledge(serial);
	};

	// Release before the last size was even dispatched, with an older
	// acknowledgement still in flight.
	resize.set_resizing(true);
	wlr_xdg_toplevel_set_size(&toplevel, 600, 400);
	const auto first = dispatch();
	wlr_xdg_toplevel_set_size(&toplevel, 650, 420);
	resize.set_resizing(false);
	ack(first);
	assert(toplevel.scheduled.resizing);
	const auto last = dispatch();
	ack(last);
	assert(!toplevel.scheduled.resizing);
	assert(toplevel.scheduled.width == 650 && toplevel.scheduled.height == 420);
	ack(dispatch());

	// An acknowledgement from a previous drag cannot finish a new one.
	resize.set_resizing(true);
	resize.set_resizing(false);
	const auto previous = dispatch();
	resize.set_resizing(true);
	ack(previous);
	assert(toplevel.scheduled.resizing);
	resize.set_resizing(false);
	assert(!toplevel.scheduled.resizing);
	ack(dispatch());

	// Restore uses the logical client geometry even with a larger buffer.
	base.current.geometry = {8, 8, 650, 420};
	surface.current.buffer_width = 1332;
	surface.current.buffer_height = 872;
	resize.maximize(true, {1600, 900});
	assert(toplevel.scheduled.maximized && !toplevel.scheduled.resizing);
	ack(dispatch());
	base.current.geometry = {0, 0, 1600, 900};
	toplevel.current.maximized = true;
	resize.maximize(true, {1440, 850});
	ack(dispatch());
	resize.maximize(false, {});
	assert(!toplevel.scheduled.maximized && toplevel.scheduled.resizing);
	assert(toplevel.scheduled.width == 650 && toplevel.scheduled.height == 420);
	ack(dispatch());
	assert(!toplevel.scheduled.resizing);
	ack(dispatch());

	// Maximize again before the restored buffer is committed.
	resize.maximize(true, {1600, 900});
	resize.maximize(false, {});
	assert(toplevel.scheduled.width == 650 && toplevel.scheduled.height == 420);
	ack(dispatch());
	ack(dispatch());

	// A remap must not inherit either a resize or saved floating bounds.
	resize.maximize(true, {1600, 900});
	resize.reset();
	resize.maximize(false, {});
	assert(!toplevel.scheduled.resizing);
	assert(toplevel.scheduled.width == 0 && toplevel.scheduled.height == 0);
	ack(dispatch());

	wl_client_destroy(client.client);
	close(sockets[1]);
	wl_display_destroy(display);
}
