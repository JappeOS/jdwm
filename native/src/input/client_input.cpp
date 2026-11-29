#include "server.hpp"

void ZenithServer::set_client_input_enabled(bool enabled) {
	client_input.set_enabled(enabled);
	if (enabled) return;

	// End client grabs before clearing focus so a grab cannot retain routing.
	wlr_seat_pointer_end_grab(seat);
	wlr_seat_keyboard_end_grab(seat);
	wlr_seat_touch_end_grab(seat);
	for (auto& [id, toplevel] : toplevels)
		toplevel->focus(false);
	for (auto* text_input : text_inputs)
		text_input->leave();
	wlr_seat_keyboard_clear_focus(seat);
	wlr_seat_pointer_notify_clear_focus(seat);
	while (!wl_list_empty(&seat->touch_state.touch_points)) {
		wlr_touch_point* point = nullptr;
		point = wl_container_of(seat->touch_state.touch_points.next, point, link);
		wlr_seat_touch_notify_cancel(seat, point->client);
	}
	server_update_pointer_constraint(this);
	if (pointer)
		pointer->set_manual_locked(false);
}

