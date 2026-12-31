#pragma once

#include "deadline_timer.hpp"
#include "presentation_clock.hpp"
#include <optional>

struct wlr_output;
struct wlr_output_event_present;

namespace zenith::render {

// Wayland-thread state for one physical output. Presentation feedback is
// independent of the scene's damage/lease bookkeeping at submission time.
class OutputScheduler {
public:
	OutputScheduler(wl_event_loop* loop, wlr_output* output);

	void reset();
	void request();
	bool begin_frame();
	void retry(bool waiting_for_fence = false);
	void source_ready();
	bool waiting_for_source() const { return fence_wait_ != 0; }
	void begin_commit(uint64_t serial, uint64_t motion_time = 0);
	void cursor_submitted(uint64_t motion_time);
	void end_commit(bool success);
	void presented(const wlr_output_event_present& event);

	const PresentationClock& clock() const { return clock_; }
	uint64_t lead() const { return budget_.lead(clock_.interval()); }
	bool needs_resubmit() const { return resubmit_; }

private:
	struct Submission {
		uint32_t sequence = 0;
		uint64_t serial = 0;
		uint64_t submitted = 0;
		uint64_t predicted = 0;
		bool latest_pending = false;
		uint64_t completed = 0;
		uint64_t motion_time = 0;
		bool cursor_only = false;
	};

	void wake();

	wlr_output* output_;
	DeadlineTimer timer_;
	PresentationClock clock_;
	SubmissionBudget budget_;
	std::optional<Submission> submission_;
	uint64_t target_ = 0;
	uint64_t frame_start_ = 0;
	uint32_t last_sequence_ = 0;
	uint64_t confirmed_serial_ = 0;
	uint64_t fence_wait_ = 0;
	unsigned failures_ = 0;
	bool due_ = false;
	bool requested_ = false;
	bool resubmit_ = false;
};

} // namespace zenith::render
