#include "output/cursor_repaint.hpp"

#include <cassert>

int main() {
	using zenith::render::cursor_needs_repaint;

	wlr_output output{};
	wl_list_init(&output.cursors);
	wlr_output_cursor cursor{};
	wl_list_insert(&output.cursors, &cursor.link);
	cursor.enabled = cursor.visible = true;
	output.hardware_cursor = &cursor;

	// Each animation tick requests a commit without input or Flutter damage.
	// An accepted commit clears needs_frame until the next tick.
	for (int tick = 0; tick < 3; ++tick) {
		assert(!cursor_needs_repaint(output, false));
		output.needs_frame = true;
		assert(cursor_needs_repaint(output, false));
		output.needs_frame = false;
	}
	assert(!cursor_needs_repaint(output, false));

	// An unrelated request on another output with an offscreen cursor
	// should still be eligible for the no-damage fast path.
	cursor.visible = false;
	output.needs_frame = true;
	assert(!cursor_needs_repaint(output, false));
	assert(cursor_needs_repaint(output, true));

	output.needs_frame = false;
	output.hardware_cursor = nullptr;
	cursor.visible = true;
	assert(cursor_needs_repaint(output, false));
	cursor.enabled = false;
	assert(!cursor_needs_repaint(output, false));
}
