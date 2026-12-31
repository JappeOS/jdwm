#include "output/rendering_policy.hpp"
#include "output/cursor_presentation.hpp"
#include "output/output_scheduler.hpp"
#include <cassert>
#include <wayland-server.h>

extern "C" {
#define static
#include <wlr/backend/drm.h>
#include <wlr/types/wlr_scene.h>
#undef static
#include <wlr/util/log.h>
}

using namespace zenith::render;
using Result = CursorPresentation::Result;

static bool damage;
static unsigned attempts;
static wlr_drm_cursor_commit_result result;

bool zenith::render::cursor_only_commits_enabled() { return true; }

extern "C" {
void _wlr_log(wlr_log_importance, const char*, ...) {}
bool wlr_output_is_drm(wlr_output*) { return true; }
bool wlr_scene_output_has_pending_changes(wlr_scene_output*) { return damage; }
void wlr_output_schedule_frame(wlr_output* output) { output->needs_frame = true; }
wlr_drm_cursor_commit_result wlr_drm_output_commit_cursor(wlr_output* output) {
	++attempts;
	if (result == WLR_DRM_CURSOR_COMMIT_SUCCESS) {
		++output->commit_seq;
		output->frame_pending = true;
		output->needs_frame = false;
	}
	return result;
}
}

static void exercise(wl_event_loop* loop) {
	char name[] = "test";
	wlr_output output{};
	output.name = name;
	output.enabled = true;
	output.refresh = 144000;
	wl_list_init(&output.cursors);
	wlr_output_cursor cursor{};
	wl_list_insert(&output.cursors, &cursor.link);
	cursor.enabled = cursor.visible = true;
	output.hardware_cursor = &cursor;
	wlr_scene_output scene{};
	scene.output = &output;
	OutputScheduler scheduler(loop, &output);
	CursorPresentation moves;
	for (int i = 0; i < 1000; ++i) {
		moves.request(true, name);
		scheduler.request();
	}
	assert(!attempts && moves.eligible(&scene) && scheduler.begin_frame());
	damage = true;
	assert(!moves.eligible(&scene));
	damage = false;
	output.hardware_cursor = nullptr;
	assert(!moves.eligible(&scene));
	output.hardware_cursor = &cursor;
	cursor.visible = false;
	assert(!moves.eligible(&scene));
	cursor.visible = true;

	// An unfinished desktop publication keeps its own wakeup and budget.
	const auto lead = scheduler.lead();
	scheduler.retry(true);
	result = WLR_DRM_CURSOR_COMMIT_SUCCESS;
	assert(moves.submit(&output, scheduler) == Result::Submitted);
	assert(attempts == 1 && !moves.eligible(&scene));
	moves.request(true, name);
	scheduler.request();
	assert(!scheduler.begin_frame() && !output.needs_frame);
	wlr_output_event_present event{};
	event.commit_seq = output.commit_seq;
	event.presented = true;
	event.flags = WLR_OUTPUT_PRESENT_VSYNC;
	clock_gettime(CLOCK_MONOTONIC, &event.when);
	scheduler.presented(event);
	assert(scheduler.clock().last() && scheduler.lead() == lead);
	assert(scheduler.waiting_for_source() && moves.eligible(&scene));
	output.frame_pending = false;

	moves.request(false, name); // image change wins over subsequent motion
	moves.request(true, name);
	assert(!moves.eligible(&scene));
	moves.committed();
	moves.request(true, name);
	result = WLR_DRM_CURSOR_COMMIT_UNSUPPORTED;
	assert(moves.submit(&output, scheduler) == Result::Fallback);
	assert(moves.eligible(&scene));
	result = WLR_DRM_CURSOR_COMMIT_BUSY;
	for (int i = 0; i < 3; ++i) {
		assert(moves.submit(&output, scheduler) == Result::Retry);
		assert(moves.eligible(&scene));
	}
	assert(moves.submit(&output, scheduler) == Result::Fallback);
	moves.committed();
	moves.request(true, name);
	assert(!moves.eligible(&scene));
	moves = {};
	moves.request(true, name);
	assert(moves.eligible(&scene));
	result = WLR_DRM_CURSOR_COMMIT_FAILED;
	assert(moves.submit(&output, scheduler) == Result::Fallback && !moves.eligible(&scene));
}

int main() {
	auto* loop = wl_event_loop_create();
	assert(loop);
	exercise(loop);
	wl_event_loop_destroy(loop);
}
