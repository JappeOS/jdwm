#include "output/output_scheduler.hpp"
#include "flutter_engine/vsync_scheduler.hpp"

#include <cassert>

extern "C" {
#include <wlr/types/wlr_output.h>
#include <wlr/util/log.h>

// Only the backend's frame request and logger are substituted. Timers use a
// real Wayland event loop and all scheduling/feedback runs in production code.
void wlr_output_schedule_frame(wlr_output* output) {
	output->needs_frame = true;
}

void _wlr_log(wlr_log_importance, const char*, ...) {}
}

using namespace zenith::render;

constexpr uint64_t fast = 1'000'000'000 / 240;
constexpr uint64_t slow = 1'000'000'000 / 144;
constexpr uint64_t hdmi = 1'000'000'000 / 60;
constexpr uint64_t start = 10'000'000'000;

static void check_feedback() {
	PresentationClock clock;
	// Flip notification during blanking, before the reported scanout time.
	clock.reset(hdmi, false);
	assert(clock.observe(start, hdmi, start - 650'000));
	assert(clock.next(start - 650'000) == start + hdmi);
	assert(!clock.observe(start + hdmi, hdmi, start + hdmi / 2));

	clock.reset(fast, false);
	assert(clock.observe(start, fast, start));
	assert(!clock.observe(start, fast, start));
	assert(!clock.observe(start - fast, fast, start));
	assert(!clock.observe(start + 2 * fast, fast, start));
	assert(!clock.observe(start + fast, fast, start + 10 * fast));
	assert(clock.next(start) == start + fast);
	assert(clock.observe(start + fast + 4000, fast, start + fast + 5000));
	assert(clock.phase_at(start + fast + 5000) == start + fast + 1000);
	const auto early = start + 2 * fast - 3000;
	assert(clock.observe(early, fast, early));
	assert(clock.next(early) == start + 3 * fast);

	const auto resumed = start + 500 * fast;
	assert(!clock.phase_at(resumed));
	assert(clock.observe(resumed, 0, resumed));
	assert(clock.next(resumed) == resumed + fast);

	clock.reset(slow, true);
	assert(!clock.phase_at(start) && clock.adaptive());
	assert(clock.observe(start, fast, start));
	assert(!clock.phase_at(start));
	assert(clock.interval() == slow);
	assert(clock.observe(start + slow * 2, slow * 2, start + slow * 2));
	assert(clock.interval() == slow * 2);

	SubmissionBudget budget;
	assert(budget.lead(fast) == 1'000'000);
	budget.record(2'000'000);
	assert(budget.lead(fast) == 2'250'000);
	budget.presented(start - 250'000, start, start + fast, fast);
	assert(budget.lead(fast) == 2'500'000);
	for (int i = 0; i < 120; ++i) budget.record(100'000);
	assert(budget.lead(fast) < 1'000'000);
	for (int i = 0; i < 10; ++i) budget.record(10'000'000);
	assert(budget.lead(fast) == fast * 3 / 4);
}

static void check_submission_reserve() {
	SubmissionBudget budget;
	// No completed commit for synchronous feedback, CPU overrun, then a
	// long stall. None tell us how early the driver needs the buffer.
	budget.presented(0, start, start + hdmi, hdmi);
	budget.presented(start + 1, start, start + hdmi, hdmi);
	budget.presented(start - 300'000, start, start + 3 * hdmi, hdmi);
	assert(budget.reserve() == 250'000);

	budget.presented(start - 300'000, start, start + hdmi, hdmi);
	const auto learned = budget.reserve();
	assert(learned > 300'000);
	for (int i = 0; i < 500; ++i) {
		budget.record(100'000);
		budget.presented(start - 2'000'000, start, start, hdmi);
	}
	assert(budget.reserve() == learned);
	budget.presented(start - 100'000, start, start, hdmi);
	assert(budget.reserve() < learned);
}

static void check_drag_cadence(uint64_t period, uint64_t blanking, uint64_t required_slack) {
	PresentationClock clock;
	clock.reset(period, false);
	SubmissionBudget budget;
	uint64_t flip = start;
	assert(clock.observe(flip, period, flip - blanking));

	// Simulate inexpensive scene submissions with additional asynchronous
	// work before scanout. Cursor-only commits temporarily cost much more.
	auto submit = [&](uint64_t cost) {
		const auto target = clock.next(flip - blanking);
		assert(target == flip + period);
		const auto completed = target - budget.lead(period) + cost;
		budget.record(cost);
		const bool missed = completed + required_slack > target;
		flip = missed ? target + period : target;
		assert(clock.observe(flip, period, flip - blanking));
		budget.presented(completed, target, flip, period);
		return missed;
	};

	const auto drag_cost = period / 24;
	int misses = 0;
	for (int i = 0; i < 240; ++i) {
		if (submit(drag_cost))
			++misses;
	}
	assert(misses <= 4);

	for (int i = 0; i < 90; ++i)
		submit(period / 2);
	// Keep dragging well past the end of the rolling CPU history.
	for (int i = 0; i < 900; ++i)
		assert(!submit(drag_cost));
	assert(budget.lead(period) < period / 2);
}

static void check_production_timing(uint64_t period) {
	// A submission budget of 75% leaves only a quarter period for Flutter.
	// Simulate a ready fence arriving 35-40% of a period after dispatch.
	FrameProduction production;
	PresentationClock clock;
	clock.reset(period, false);
	VsyncScheduler scheduler;
	const auto lead = period * 3 / 4;
	uint64_t now = start;
	uint64_t previous = 0;
	auto ready = [] { return true; };

	for (int i = 0; i < 500; ++i) {
		const auto target = start + (i + 1) * period;
		const auto flip = i == 0 ? start : target - 2 * period;
		if (flip != clock.last())
			assert(clock.observe(flip, period, flip));

		// The compositor requests another tick as soon as the last frame
		// finishes. Only the production deadline moves, never the scanout.
		scheduler.request(i);
		auto timing = production.timing(clock, now, lead);
		auto reply = scheduler.poll(now, period, ready, timing.phase, timing.lead);
		if (reply.delay_ns) {
			now += reply.delay_ns;
			reply = scheduler.poll(now, period, ready, timing.phase, timing.lead);
		}
		assert(reply.baton == i);
		assert(reply.target_ns + timing.advance == target);
		assert(reply.target_ns - timing.lead == target - lead);
		if (previous) {
			assert(reply.start_ns >= previous + period - period / 32);
			assert(reply.start_ns <= previous + period + period / 32);
		}
		previous = reply.start_ns;

		const auto duration = i < 220 ? period * (35 + i % 6) / 100 : period / 8;
		production.dispatched(now, period);
		production.published(now + duration / 3);
		now += duration;
		assert(production.ready(now, lead) == duration);
		if (i == 0)
			assert(now > target - lead);
		if (i > 12)
			assert(now <= target - lead);
		if (i > 400)
			assert(timing.advance == 0);
	}

	// No double counting, and a delayed publication from an older tick
	// cannot claim a more recent dispatch.
	assert(!production.ready(now, lead));
	production.dispatched(now, period);
	production.published(now - 1);
	assert(!production.ready(now + 1, lead));
	production.published(now + 2);
	assert(production.ready(now + 3, lead) == 3);
}

static void check_handover() {
	VsyncScheduler scheduler;
	auto ready = [] { return true; };
	uint64_t now = start;
	uint64_t last = 0;
	uint64_t target = 0;
	for (intptr_t i = 0; i < 5000; ++i) {
		const auto period = i % 3 == 0 ? fast : slow;
		const auto phase = start + (i % 3) * 950'000;
		scheduler.request(i);
		auto reply = scheduler.poll(now, period, ready, phase, 300'000);
		if (reply.delay_ns) {
			now += reply.delay_ns;
			reply = scheduler.poll(now, period, ready, phase, 300'000);
		}
		assert(reply.baton == i);
		assert(reply.start_ns % period == phase % period);
		assert(reply.start_ns >= last + period / 2);
		assert(reply.start_ns <= now && reply.target_ns > now);
		assert(reply.target_ns > target);
		last = reply.start_ns;
		target = reply.target_ns;
	}

	// A paused driver keeps the outstanding request across an arbitrary gap.
	scheduler.request(100);
	const auto later = now + 1000 * slow;
	auto blocked = scheduler.poll(later, slow, [] { return false; }, start);
	assert(!blocked.baton && blocked.gpu_blocked);
	assert(scheduler.poll(later, fast, ready, start).baton == 100);
	scheduler.request(101);
	scheduler.request(102);
	assert(scheduler.drain() == std::deque<intptr_t>({101, 102}));
	assert(scheduler.drain().empty());
}

static void check_output(wl_event_loop* loop) {
	wlr_output output{};
	char name[] = "test";
	output.name = name;
	output.refresh = 239'760;
	output.enabled = true;
	OutputScheduler scheduler(loop, &output);
	assert(scheduler.clock().interval() == 4'170'837);
	scheduler.request();
	assert(output.needs_frame && scheduler.begin_frame());
	scheduler.begin_commit(1);
	++output.commit_seq;
	scheduler.end_commit(true);
	output.needs_frame = false;
	output.frame_pending = true;
	scheduler.request();
	scheduler.retry(true);
	assert(wl_event_loop_dispatch(loop, 100) == 0);
	assert(!output.needs_frame);

	wlr_output_event_present event{};
	event.presented = true;
	event.flags = WLR_OUTPUT_PRESENT_VSYNC;
	event.seq = 20;
	clock_gettime(CLOCK_MONOTONIC, &event.when);
	scheduler.presented(event);
	assert(!scheduler.clock().last()); // Wrong submission.
	event.commit_seq = output.commit_seq;
	scheduler.presented(event);
	assert(scheduler.clock().last());

	output.frame_pending = false;
	assert(!scheduler.begin_frame());
	assert(wl_event_loop_dispatch(loop, 100) == 0);
	assert(output.needs_frame && scheduler.begin_frame());
	scheduler.begin_commit(2);
	++output.commit_seq;
	scheduler.end_commit(true);
	output.needs_frame = false;

	// Remove the driver with outstanding feedback and an armed retry.
	scheduler.retry(true);
	output.enabled = false;
	scheduler.reset();
	event.commit_seq = output.commit_seq;
	scheduler.presented(event);
	assert(!scheduler.clock().last());
	assert(wl_event_loop_dispatch(loop, 10) == 0 && !output.needs_frame);

	output.enabled = true;
	output.refresh = 144'000;
	scheduler.reset();
	scheduler.request();
	assert(scheduler.clock().interval() == slow);
	assert(scheduler.begin_frame());
	scheduler.begin_commit(3);
	++output.commit_seq;
	scheduler.end_commit(true);
	event.presented = false;
	event.commit_seq = output.commit_seq;
	scheduler.presented(event);
	assert(!scheduler.clock().last());
	assert(scheduler.needs_resubmit());
	assert(wl_event_loop_dispatch(loop, 100) == 0);
	assert(scheduler.begin_frame());
	scheduler.begin_commit(3);
	// Some backends report completion inside the commit itself.
	event.commit_seq = ++output.commit_seq;
	event.presented = true;
	event.flags = 0;
	clock_gettime(CLOCK_MONOTONIC, &event.when);
	scheduler.presented(event);
	scheduler.end_commit(true);
	assert(!scheduler.needs_resubmit());
	assert(!scheduler.clock().last());

	// Without a synchronized timestamp, wlroots still gates submissions
	// on flip completion. Never wait for a CPU-derived refresh phase.
	output.needs_frame = false;
	output.frame_pending = true;
	scheduler.request();
	assert(!output.needs_frame);
	output.frame_pending = false;
	assert(!scheduler.begin_frame());
	assert(output.needs_frame && scheduler.begin_frame());
}

int main() {
	check_feedback();
	check_submission_reserve();
	check_drag_cadence(hdmi, 650'000, 2'000'000);
	check_drag_cadence(slow, 300'000, 900'000);
	check_drag_cadence(fast, 220'000, 600'000);
	check_production_timing(hdmi);
	check_production_timing(slow);
	check_production_timing(fast);
	check_handover();
	auto* loop = wl_event_loop_create();
	assert(loop);
	check_output(loop);
	wl_event_loop_destroy(loop);
}
