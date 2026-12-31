#include "cursor_presentation.hpp"
#include "output_scheduler.hpp"
#include "cursor_repaint.hpp"
#include "frame_timing_trace.hpp"
#include "rendering_policy.hpp"

extern "C" {
#include <wlr/config.h>
#if WLR_HAS_DRM_BACKEND
#define static
#include <wlr/backend/drm.h>
#include <wlr/types/wlr_scene.h>
#undef static
#endif
}

namespace zenith::render {

void CursorPresentation::request(bool motion, const char* output) {
	if (motion) {
		motion_time_ = frame_trace_now();
		if (motion_time_)
			trace_frame_sample("cursor-coalesced", output, 0, pending_ == Pending::Motion);
	}

	if (!motion || pending_ == Pending::Scene)
		pending_ = Pending::Scene;
	else
		pending_ = Pending::Motion;
}

void CursorPresentation::committed() {
	pending_ = Pending::None;
	motion_time_ = 0;
	busy_count_ = 0;
}

#if WLR_HAS_DRM_BACKEND && defined(WLR_JAPPEOS_DRM_CURSOR_COMMIT_V1)
bool CursorPresentation::eligible(wlr_scene_output* scene) const {
	if (!motion_only() || !cursor_only_commits_enabled())
		return false;

	auto* target = scene->output;
	auto* hardware = target->hardware_cursor;
	return hardware && hardware->enabled && hardware->visible && wlr_output_is_drm(target) &&
	       !software_cursor_active(*target) && !wlr_scene_output_has_pending_changes(scene);
}

CursorPresentation::Result CursorPresentation::submit(wlr_output* target, OutputScheduler& scheduler) {
	const auto start = frame_trace_now();
	const auto result = wlr_drm_output_commit_cursor(target);
	if (start)
		trace_frame_sample("cursor-only-commit", target->name, frame_trace_now() - start,
		                   result != WLR_DRM_CURSOR_COMMIT_SUCCESS);

	if (result == WLR_DRM_CURSOR_COMMIT_SUCCESS) {
		scheduler.cursor_submitted(motion_time_);
		committed();
		return Result::Submitted;
	}

	if (result == WLR_DRM_CURSOR_COMMIT_BUSY) {
		trace_frame_sample("cursor-only-busy", target->name, 0);

		// A real outstanding flip will wake us. Bound retries for drivers
		// returning EBUSY with no flip tracked by wlroots.
		if (target->frame_pending) {
			scheduler.request();
			return Result::Retry;
		}

		if (++busy_count_ <= 3) {
			scheduler.retry();
			return Result::Retry;
		}
	}

	if (result != WLR_DRM_CURSOR_COMMIT_UNSUPPORTED) {
		disabled_ = true;
		wlr_log(WLR_INFO, "zenith: disabling cursor-only commits on '%s' until reconfiguration",
		        target->name);
	}

	trace_frame_sample("cursor-only-fallback", target->name, 0);
	return Result::Fallback;
}
#else
bool CursorPresentation::eligible(wlr_scene_output*) const { return false; }
CursorPresentation::Result CursorPresentation::submit(wlr_output*, OutputScheduler&) {
	return Result::Fallback;
}
#endif

} // namespace zenith::render
