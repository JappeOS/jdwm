/*
 * Pointer support is not perfectly implemented
 */

#include "util/environment.hpp"
#include "pointer.hpp"
#include "server.hpp"
#include "time.hpp"
#include "cursor_debug.hpp"
#include "output/zenith_output_manager.hpp"
#include <iostream>
#include <cmath>

extern "C" {
#define static
#include "wlr/types/wlr_pointer.h"
#include "wlr/util/log.h"
#undef static
}

static void schedule_cursor_frame(ZenithServer* server, bool motion = false) {
	if (server->pointer != nullptr) {
		server->output_manager->schedule_cursor_frame(server->pointer->cursor->x, server->pointer->cursor->y, motion);
	}
}

static bool has_any_output(ZenithServer* server) {
	return server->output_manager->current_render_output() != nullptr;
}

void ZenithPointer::trace(const char* event, double x, double y, double raw_x, double raw_y) const {
	static const bool enabled = zenith::config::flag_enabled("ZENITH_TRACE_POINTER");

	if (!enabled || !server->seat)
		return;

	const auto& state = server->seat->pointer_state;
	const auto* constraint = server->active_pointer_constraint;
	unsigned receivers = 0;
	if (server->relative_pointer_manager && state.focused_client) {
		wlr_relative_pointer_v1* relative;
		wl_list_for_each(relative, &server->relative_pointer_manager->relative_pointers, link) {
			if (relative->seat == server->seat &&
			    wlr_seat_client_from_pointer_resource(relative->pointer_resource) == state.focused_client) {
				++receivers;
			}
		}
	}

	wlr_log(WLR_INFO,
		"zenith:pointer event=%s focus=%p surface_id=%u constraint=%p type=%s "
		"client_lock=%d manual_lock=%d client_hidden=%d receivers=%u "
		"cursor=(%.3f,%.3f) seat=(%.3f,%.3f) data=(%.3f,%.3f) raw=(%.3f,%.3f)",
		event, (void*) state.focused_surface,
		state.focused_surface ? wl_resource_get_id(state.focused_surface->resource) : 0,
		(void*) constraint, !constraint ? "none" :
			(constraint->type == WLR_POINTER_CONSTRAINT_V1_LOCKED ? "locked" : "confined"),
		client_lock, manual_lock, client_hidden, receivers,
		cursor->x, cursor->y, state.sx, state.sy, x, y, raw_x, raw_y);
}

void ZenithPointer::apply_cursor() {
	visible = input_visible && !forced_hidden && !client_hidden;
	// Reattach after wlroots' listener so surface destruction restores the
	// compositor cursor after wlroots clears the old client image.
	wl_list_remove(&client_cursor_destroy.link);
	wl_list_init(&client_cursor_destroy.link);
	if (!visible) {
		wlr_cursor_set_surface(cursor, nullptr, 0, 0);
	} else if (client_surface) {
		wlr_cursor_set_surface(cursor, client_surface, client_hotspot_x, client_hotspot_y);
	} else {
		wlr_cursor_set_xcursor(cursor, cursor_mgr, cursor_name.c_str());
	}
	// Retain lifetime tracking even while the compositor hides a client image.
	if (client_surface) wl_signal_add(&client_surface->events.destroy, &client_cursor_destroy);
	schedule_cursor_frame(server);
}

void ZenithPointer::set_visible(bool value) {
	if (input_visible == value) return;
	input_visible = value;
	apply_cursor();
}

void ZenithPointer::set_forced_hidden(bool value) {
	if (forced_hidden == value) return;
	forced_hidden = value;
	apply_cursor();
}

void ZenithPointer::reveal_from_input_activity() {
	// Motion only cancels touch-induced hiding, not the client's null cursor
	// request or the compositor's explicit visibility override.
	set_visible(true);
}

void ZenithPointer::set_cursor_name(const char* value) {
	cursor_name = value && value[0] ? value : "left_ptr";
	apply_cursor();
}

void ZenithPointer::set_manual_locked(bool value) {
	if (manual_lock == value) {
		return;
	}
	manual_lock = value;
}

void ZenithPointer::set_client_locked(bool value) {
	if (client_lock == value) {
		return;
	}
	client_lock = value;
}

void ZenithPointer::restore_compositor_cursor() {
	client_hidden = false;
	client_surface = nullptr;
	apply_cursor();
}

void ZenithPointer::set_client_cursor(wlr_surface* surface, int32_t hotspot_x, int32_t hotspot_y) {
	// A null wl_pointer.set_cursor surface is an explicit hide request.
	client_hidden = surface == nullptr;
	client_surface = surface;
	client_hotspot_x = hotspot_x;
	client_hotspot_y = hotspot_y;
	apply_cursor();
}

ZenithPointer::ZenithPointer(ZenithServer* server)
	  : server(server) {
	wl_list_init(&client_cursor_destroy.link);
	client_cursor_destroy.notify = [](wl_listener* listener, void*) {
		ZenithPointer* pointer = wl_container_of(listener, pointer, client_cursor_destroy);
		pointer->restore_compositor_cursor();
	};
	pointer_focus_change.notify = [](wl_listener* listener, void* data) {
		ZenithPointer* pointer = wl_container_of(listener, pointer, pointer_focus_change);
		auto* event = static_cast<wlr_seat_pointer_focus_change_event*>(data);
		if (event->new_surface != event->old_surface) {
			pointer->restore_compositor_cursor();
			pointer->trace("focus-change");
		}
	};
	wl_signal_add(&server->seat->pointer_state.events.focus_change, &pointer_focus_change);
	seat_destroy.notify = [](wl_listener* listener, void*) {
		ZenithPointer* pointer = wl_container_of(listener, pointer, seat_destroy);
		wl_list_remove(&pointer->pointer_focus_change.link);
		wl_list_init(&pointer->pointer_focus_change.link);
		wl_list_remove(&pointer->client_cursor_destroy.link);
		wl_list_init(&pointer->client_cursor_destroy.link);
		wl_list_remove(&pointer->seat_destroy.link);
		wl_list_init(&pointer->seat_destroy.link);
	};
	wl_signal_add(&server->seat->events.destroy, &seat_destroy);
	/*
	 * Creates a cursor, which is a wlroots utility for tracking the cursor
	 * image shown on screen.
	 */
	cursor = wlr_cursor_create();
	wlr_cursor_attach_output_layout(cursor, server->output_layout);

	/* Creates an xcursor manager, another wlroots utility which loads up
     * Xcursor themes to source cursor images from and makes sure that cursor
     * images are available at all scale factors on the screen (necessary for
     * HiDPI support). We add a cursor theme at scale factor 1 to begin with. */
	cursor_mgr = wlr_xcursor_manager_create(nullptr, 20);
	if (!wlr_xcursor_manager_load(cursor_mgr, 1)) {
		std::cerr << "Failed to load default XCursor theme; trying Adwaita fallback" << std::endl;
		auto* fallback = wlr_xcursor_manager_create("Adwaita", 20);
		if (fallback != nullptr && wlr_xcursor_manager_load(fallback, 1)) {
			wlr_xcursor_manager_destroy(cursor_mgr);
			cursor_mgr = fallback;
		}
	}
	set_cursor_name("left_ptr");

	/*
	 * wlr_cursor *only* displays an image on screen. It does not move around
	 * when the pointer moves. However, we can attach input devices to it, and
	 * it will generate aggregate events for all of them. In these events, we
	 * can choose how we want to process them, forwarding them to clients and
	 * moving the cursor around. More detail on this process is described in my
	 * input handling blog post:
	 *
	 * https://drewdevault.com/2018/07/17/Input-handling-in-wlroots.html
	 *
	 * And more comments are sprinkled throughout the notify functions above.
	 */
	cursor_motion.notify = server_cursor_motion;
	wl_signal_add(&cursor->events.motion, &cursor_motion);

	cursor_motion_absolute.notify = server_cursor_motion_absolute;
	wl_signal_add(&cursor->events.motion_absolute, &cursor_motion_absolute);

	cursor_button.notify = server_cursor_button;
	wl_signal_add(&cursor->events.button, &cursor_button);

	cursor_axis.notify = server_cursor_axis;
	wl_signal_add(&cursor->events.axis, &cursor_axis);

	cursor_frame.notify = server_cursor_frame;
	wl_signal_add(&cursor->events.frame, &cursor_frame);
}

ZenithPointer::~ZenithPointer() {
	wl_list_remove(&client_cursor_destroy.link);
	wl_list_remove(&pointer_focus_change.link);
	wl_list_remove(&seat_destroy.link);
	wl_list_remove(&cursor_motion.link);
	wl_list_remove(&cursor_motion_absolute.link);
	wl_list_remove(&cursor_button.link);
	wl_list_remove(&cursor_axis.link);
	wl_list_remove(&cursor_frame.link);
	wlr_cursor_destroy(cursor);
	wlr_xcursor_manager_destroy(cursor_mgr);
}

void server_cursor_motion(wl_listener* listener, void* data) {
	ZenithPointer* pointer = wl_container_of(listener, pointer, cursor_motion);
	ZenithServer* server = pointer->server;
	auto* event = static_cast<wlr_pointer_motion_event*>(data);

	if (!has_any_output(server)) {
		return;
	}

	server_update_pointer_constraint(server);
	pointer->reveal_from_input_activity();
	pointer->trace("relative-input", event->delta_x, event->delta_y, event->unaccel_dx, event->unaccel_dy);

	if (server->client_input.enabled() && server->relative_pointer_manager != nullptr) {
		wlr_relative_pointer_manager_v1_send_relative_motion(
			server->relative_pointer_manager,
			server->seat,
			current_time_microseconds(),
			event->delta_x,
			event->delta_y,
			event->unaccel_dx,
			event->unaccel_dy
		);
	}

	// Locked clients receive relative motion only. Routing the stationary
	// position through Flutter can generate absolute motion after hit testing.
	if (pointer->is_client_locked()) {
		return;
	}

	/* The cursor doesn't move unless we tell it to. The cursor automatically
	 * handles constraining the motion to the output layout, as well as any
	 * special configuration applied for the specific input device which
	 * generated the event. You can pass NULL for the device if you want to move
	 * the cursor around without any input. */
	const bool move_cursor = !pointer->is_locked();
	if (move_cursor) {
		wlr_cursor_move(pointer->cursor, &event->pointer->base, event->delta_x, event->delta_y);
	}

	server->output_manager->update_active_output_from_cursor(pointer->cursor->x, pointer->cursor->y);
	schedule_cursor_frame(server, move_cursor);

	FlutterPointerEvent e = {};
	e.struct_size = sizeof(FlutterPointerEvent);
	e.phase = pointer->mouse_button_tracker.are_any_buttons_pressed() ? kMove : kHover;
	e.timestamp = current_time_microseconds();
	e.x = pointer->cursor->x;
	e.y = pointer->cursor->y;
	server->output_manager->layout_to_flutter(e.x, e.y);
	e.device_kind = kFlutterPointerDeviceKindMouse;
	e.buttons = pointer->mouse_button_tracker.get_flutter_mouse_state();

	server->embedder_state->send_pointer_event(e);
}

void server_cursor_motion_absolute(wl_listener* listener, void* data) {
	ZenithPointer* pointer = wl_container_of(listener, pointer, cursor_motion_absolute);
	ZenithServer* server = pointer->server;
	auto* event = static_cast<wlr_pointer_motion_absolute_event*>(data);

	if (!has_any_output(server)) {
		return;
	}

	server_update_pointer_constraint(server);
	pointer->reveal_from_input_activity();
	pointer->trace("absolute-input", event->x, event->y);

	if (pointer->is_client_locked()) {
		return;
	}

	const bool move_cursor = !pointer->is_locked();
	if (move_cursor) {
		wlr_cursor_warp_absolute(pointer->cursor, &event->pointer->base, event->x, event->y);
	}
	server->output_manager->update_active_output_from_cursor(pointer->cursor->x, pointer->cursor->y);
	schedule_cursor_frame(server, move_cursor);

	FlutterPointerEvent e = {};
	e.struct_size = sizeof(FlutterPointerEvent);
	e.phase = pointer->mouse_button_tracker.are_any_buttons_pressed() ? kMove : kHover;
	e.timestamp = current_time_microseconds();

	// Map from [0, 1] to [output_width, output_height].
	e.x = pointer->cursor->x;
	e.y = pointer->cursor->y;
	server->output_manager->layout_to_flutter(e.x, e.y);
	e.device_kind = kFlutterPointerDeviceKindMouse;
	e.buttons = pointer->mouse_button_tracker.get_flutter_mouse_state();

	server->embedder_state->send_pointer_event(e);
}

void server_cursor_button(wl_listener* listener, void* data) {
	ZenithPointer* pointer = wl_container_of(listener, pointer, cursor_button);
	ZenithServer* server = pointer->server;
	auto* event = static_cast<wlr_pointer_button_event*>(data);

	if (!has_any_output(server)) {
		return;
	}

	server_update_pointer_constraint(server);
	pointer->reveal_from_input_activity();

	FlutterPointerEvent e = {};
	e.struct_size = sizeof(FlutterPointerEvent);

	if (event->state == WL_POINTER_BUTTON_STATE_RELEASED) {
		pointer->mouse_button_tracker.release_button(event->button);
		e.phase = pointer->mouse_button_tracker.are_any_buttons_pressed() ? kMove : kUp;
	} else {
		bool are_any_buttons_pressed = pointer->mouse_button_tracker.are_any_buttons_pressed();
		pointer->mouse_button_tracker.press_button(event->button);
		e.phase = are_any_buttons_pressed ? kMove : kDown;
	}
	schedule_cursor_frame(server);

	e.timestamp = current_time_microseconds();
	e.x = pointer->cursor->x;
	e.y = pointer->cursor->y;
	server->output_manager->layout_to_flutter(e.x, e.y);
	e.device_kind = kFlutterPointerDeviceKindMouse;
	e.buttons = pointer->mouse_button_tracker.get_flutter_mouse_state();

	server->embedder_state->send_pointer_event(e);
}

void server_cursor_axis(wl_listener* listener, void* data) {
	ZenithPointer* pointer = wl_container_of(listener, pointer, cursor_axis);
	ZenithServer* server = pointer->server;
	auto* event = static_cast<wlr_pointer_axis_event*>(data);

	if (!has_any_output(server)) {
		return;
	}

	server_update_pointer_constraint(server);
	pointer->reveal_from_input_activity();
	schedule_cursor_frame(server);

	/* Notify the client with pointer focus of the axis event. */
	if (server->client_input.enabled())
		wlr_seat_pointer_notify_axis(server->seat,
	                             event->time_msec, event->orientation, event->delta,
	                             event->delta_discrete, event->source, event->relative_direction);

	bool are_any_buttons_pressed = pointer->mouse_button_tracker.are_any_buttons_pressed();

	FlutterPointerEvent e = {};
	e.struct_size = sizeof(FlutterPointerEvent);
	e.phase = are_any_buttons_pressed ? kMove : kDown;
	e.timestamp = current_time_microseconds();
	e.x = pointer->cursor->x;
	e.y = pointer->cursor->y;
	server->output_manager->layout_to_flutter(e.x, e.y);
	e.device_kind = kFlutterPointerDeviceKindMouse;
	e.buttons = pointer->mouse_button_tracker.get_flutter_mouse_state();
	e.signal_kind = kFlutterPointerSignalKindScroll;
	switch (event->orientation) {
		case WL_POINTER_AXIS_VERTICAL_SCROLL:
			e.scroll_delta_y = event->delta;
			break;
		case WL_POINTER_AXIS_HORIZONTAL_SCROLL:
			e.scroll_delta_x = event->delta;
			break;
	}
	server->embedder_state->send_pointer_event(e);
}

void server_cursor_frame(wl_listener* listener, void* data) {
	/* Notify the client with pointer focus of the frame event. */
	ZenithPointer* pointer = wl_container_of(listener, pointer, cursor_frame);
	pointer->trace("hardware-frame");
	if (pointer->server->client_input.enabled())
		wlr_seat_pointer_notify_frame(pointer->server->seat);
}
