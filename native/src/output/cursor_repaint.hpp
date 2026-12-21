#pragma once

extern "C" {
#include <wlr/types/wlr_output.h>
}

namespace zenith::render {

inline bool software_cursor_active(const wlr_output& output) {
	const wlr_output_cursor* cursor;
	wl_list_for_each(cursor, &output.cursors, link) {
		if (cursor->enabled && cursor->visible && output.hardware_cursor != cursor)
			return true;
	}
	return false;
}

inline bool cursor_needs_repaint(const wlr_output& output, bool cursor_frame_pending) {
	// wlroots advances Xcursor animations and client cursor surfaces without
	// pointer input. Hardware cursor updates request a frame without damaging
	// the Flutter buffer. Committing also releases client cursor frame callbacks.
	const auto* hardware = output.hardware_cursor;
	return cursor_frame_pending || software_cursor_active(output) ||
		(output.needs_frame && hardware && hardware->enabled && hardware->visible);
}

} // namespace zenith::render
