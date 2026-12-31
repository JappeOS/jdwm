#include "output_scheduler.hpp"
#include "frame_timing_trace.hpp"
#include "presentation_timing.hpp"

extern "C" {
#include <wlr/types/wlr_output.h>
}

namespace zenith::render {

OutputScheduler::OutputScheduler(wl_event_loop* loop, wlr_output* output)
	: output_(output), timer_(loop, [this] { wake(); }) {
	reset();
}

void OutputScheduler::reset() {
	timer_.cancel();
	clock_.reset(
		output_frame_interval_ns(output_),
		output_->adaptive_sync_status == WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED);
	budget_ = {};
	submission_.reset();
	confirmed_serial_ = 0;
	last_sequence_ = 0;
	frame_start_ = 0;
	target_ = 0;
	fence_wait_ = 0;
	failures_ = 0;
	due_ = false;
	requested_ = false;
	resubmit_ = false;
}

void OutputScheduler::wake() {
	if (!output_->enabled) return;

	// A retry can expire while an older completed frame is flipping.
	// Recalculate its deadline from that flip instead of immediately
	// committing another buffer at the start of the refresh interval.
	if (output_->frame_pending) {
		requested_ = true;
		return;
	}

	due_ = true;
	wlr_output_schedule_frame(output_);
}

void OutputScheduler::request() {
	if (!output_->enabled || due_)
		return;

	const uint64_t now = monotonic_now_ns();

	// A pending flip will deliver a frame event. Don't submit the next
	// buffer until it completes, even if its predicted deadline has passed.
	requested_ = true;
	if (output_->frame_pending)
		return;

	if (!clock_.phase_at(now)) {
		timer_.cancel();
		target_ = 0;
		wake();
		return;
	}

	const auto next = clock_.next(now);
	const auto deadline = next - lead();
	if (timer_.deadline() && timer_.deadline() <= deadline && deadline > now)
		return;

	target_ = next;
	if (deadline <= now) {
		timer_.cancel();
		wake();
	} else {
		timer_.arm(deadline);
	}
}

bool OutputScheduler::begin_frame() {
	// wlroots can deliver both idle events and real page flips. Neither
	// should bypass an armed submission deadline.
	if (!due_) {
		if (requested_ || output_->needs_frame)
			request();
		return false;
	}

	requested_ = false;
	due_ = false;
	timer_.cancel();
	frame_start_ = monotonic_now_ns();
	if (!clock_.phase_at(frame_start_))
		target_ = 0;
	else if (!target_ || frame_start_ >= target_ + clock_.interval() / 2)
		target_ = clock_.next(frame_start_);
	return true;
}

void OutputScheduler::retry(bool waiting_for_fence) {
	const uint64_t now = monotonic_now_ns();
	if (waiting_for_fence && !fence_wait_)
		fence_wait_ = now;

	// An fd wakeup normally arrives first. Retain a bounded watchdog for
	// missing descriptors, failed imports, and contention on serialized GL.
	const auto period = clock_.interval();
	const auto delay = std::min<uint64_t>(period, (period / 8) << std::min(failures_, 3u));
	const auto next = clock_.next(now);
	const auto deadline = next - lead();

	uint64_t retry_at = now + delay;
	if (deadline > now)
		retry_at = std::min(retry_at, deadline);
	if (!timer_.deadline() || retry_at < timer_.deadline())
		timer_.arm(retry_at);

	++failures_;
}

void OutputScheduler::source_ready() {
	if (fence_wait_) {
		trace_frame_sample("fence-wait", output_->name, monotonic_now_ns() - fence_wait_);
		fence_wait_ = 0;
		failures_ = 0;
	}
}

// Cursor-plane flips are asynchronous. Record the accepted sequence without
// touching desktop retry state, fence readiness or the scene submission budget.
void OutputScheduler::cursor_submitted(uint64_t motion_time) {
	Submission cursor{};
	cursor.sequence = output_->commit_seq;
	cursor.motion_time = motion_time;
	cursor.cursor_only = true;
	submission_ = cursor;
	target_ = 0;
}

void OutputScheduler::begin_commit(uint64_t serial, uint64_t motion_time) {
	resubmit_ = false;
	// Some backends emit synchronous feedback before commit returns.
	Submission scene{};
	scene.sequence = output_->commit_seq + 1;
	scene.serial = serial;
	scene.submitted = monotonic_now_ns();
	scene.predicted = target_;
	scene.latest_pending = waiting_for_source();
	scene.motion_time = motion_time;
	submission_ = scene;
}

void OutputScheduler::end_commit(bool success) {
	const auto now = monotonic_now_ns();

	if (!success || (submission_ && output_->commit_seq != submission_->sequence)) {
		submission_.reset();
		resubmit_ = !success;
		return;
	}

	if (submission_)
		submission_->completed = now;

	budget_.record(now - frame_start_);
	trace_frame_sample("submit-budget", output_->name, lead());
	trace_frame_sample("submit-reserve", output_->name, budget_.reserve());
	if (target_)
		trace_frame_sample("submit-lead", output_->name, target_ > now ? target_ - now : 0, now >= target_);
	target_ = 0;
	if (!fence_wait_)
		failures_ = 0;
}

void OutputScheduler::presented(const wlr_output_event_present& event) {
	const bool matched = submission_ && event.commit_seq == submission_->sequence;
	trace_frame_sample("present-match", output_->name, 0, !matched);
	if (!matched)
		return;

	const auto submitted = *submission_;
	submission_.reset();
	if (!event.presented) {
		resubmit_ = true;
		trace_frame_sample("present-failed", output_->name, 0, true);
		retry();
		return;
	}

	// A backend can report immediate completion without a synchronized
	// refresh. Keep nominal pacing until there is an actual phase sample.
	const bool synchronized = event.flags & WLR_OUTPUT_PRESENT_VSYNC;
	trace_frame_sample("present-sync", output_->name, 0, !synchronized);
	if (!synchronized)
		return;

	const auto now = monotonic_now_ns();
	const uint64_t when = uint64_t(event.when.tv_sec) * 1'000'000'000 + event.when.tv_nsec;
	const auto previous = clock_.last();
	const bool accepted = clock_.observe(when, event.refresh > 0 ? event.refresh : 0, now);
	trace_frame_sample("present-clock", output_->name, when > now ? when - now : 0, !accepted);
	if (!accepted)
		return;

	const uint64_t interval = clock_.interval();
	const uint32_t sequence_delta = event.seq - last_sequence_;
	const bool have_sequence = last_sequence_ && event.seq && sequence_delta < 0x80000000u;
	last_sequence_ = event.seq;

	if (submitted.motion_time && when >= submitted.motion_time)
		trace_cursor_latency(output_->name, when - submitted.motion_time);
	if (submitted.cursor_only)
		return;

	const bool repeated = confirmed_serial_ == submitted.serial;
	confirmed_serial_ = submitted.serial;
	const bool late = submitted.predicted && when > submitted.predicted + interval / 2;
	trace_frame_sample("present-repeat", output_->name, 0, repeated);
	if (submitted.predicted) {
		const uint64_t error = when > submitted.predicted
			? when - submitted.predicted
			: submitted.predicted - when;
		trace_frame_sample("prediction-error", output_->name, error, late);
		trace_frame_sample(submitted.latest_pending ? "flip-pending-source" : "flip-ready-source",
			output_->name, error, late);
		budget_.presented(submitted.completed, submitted.predicted, when, interval);
	}

	if (previous && submitted.submitted < previous + 2 * interval) {
		const uint64_t elapsed = when - previous;
		const auto periods = have_sequence ? sequence_delta : (elapsed + interval / 2) / interval;

		if (!clock_.adaptive()) {
			trace_frame_sample("missed-refresh", output_->name, 0, periods > 1);
		}

		trace_frame_sample("presentation-interval", output_->name, elapsed, late);
		trace_frame_sample(
			"presentation-jitter",
			output_->name,
			elapsed > interval ? elapsed - interval : interval - elapsed);
	}
}

} // namespace zenith::render
