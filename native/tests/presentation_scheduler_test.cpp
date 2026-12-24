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
constexpr uint64_t start = 10'000'000'000;

static void check_feedback() {
	PresentationClock clock;
	clock.reset(fast, false);
	assert(clock.observe(start, fast, start));
	assert(!clock.observe(start, fast, start));
	assert(!clock.observe(start - fast, fast, start));
	assert(!clock.observe(start + 2 * fast, fast, start));
	assert(!clock.observe(start + fast, fast, start + 10 * fast));
	assert(clock.next(start) == start + fast);
	assert(clock.observe(start + fast + 4000, fast, start + fast + 5000));
	assert(clock.phase() == start + fast + 1000);
	const auto early = start + 2 * fast - 3000;
	assert(clock.observe(early, fast, early));
	assert(clock.next(early) == start + 3 * fast);

	const auto resumed = start + 500 * fast;
	assert(clock.observe(resumed, 0, resumed));
	assert(clock.next(resumed) == resumed + fast);

	clock.reset(slow, true);
	assert(!clock.phase() && clock.adaptive());
	assert(clock.observe(start, fast, start));
	assert(clock.interval() == slow);
	assert(clock.observe(start + slow * 2, slow * 2, start + slow * 2));
	assert(clock.interval() == slow * 2);

	SubmissionBudget budget;
	assert(budget.lead(fast) == 1'000'000);
	budget.record(2'000'000);
	assert(budget.lead(fast) == 2'250'000);
	budget.missed(fast);
	assert(budget.lead(fast) == 2'500'000);
	for (int i = 0; i < 120; ++i) budget.record(100'000);
	assert(budget.lead(fast) < 1'000'000);
	for (int i = 0; i < 10; ++i) budget.record(10'000'000);
	assert(budget.lead(fast) == fast * 3 / 4);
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
}

int main() {
	check_feedback();
	check_handover();
	auto* loop = wl_event_loop_create();
	assert(loop);
	check_output(loop);
	wl_event_loop_destroy(loop);
}
