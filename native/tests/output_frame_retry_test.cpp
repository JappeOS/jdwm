#include "output/frame_selection.hpp"
#include "output/deadline_timer.hpp"

#include <cassert>
#include <sys/eventfd.h>

using namespace zenith::render;

static void check_readiness(wl_event_loop* loop) {
	SwapChain<int> chain{{std::make_shared<int>(0), std::make_shared<int>(0),
	                      std::make_shared<int>(0), std::make_shared<int>(0)}};
	FlutterRect rect{0, 0, 100, 100};
	auto publish = [&](int value, int fence = -1) {
		*chain.start_write() = value;
		return chain.end_write({&rect, 1}, fence == -1 ? -1 : dup(fence));
	};

	int selected = 0;
	int callbacks = 0;
	FrameReadiness readiness(loop, [&] {
		++callbacks;
		selected = *chain.start_read_slot()->buffer;
	});

	using State = FrameReadiness::State;
	const auto initial = publish(1);
	assert(readiness.watch_latest(chain, initial) == State::Ready);
	int first = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
	int second = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
	assert(first >= 0 && second >= 0);
	const auto older = publish(2, first);
	bool pending = false;
	assert(*chain.start_read_slot(&pending)->buffer == 1 && pending);
	assert(readiness.watch_latest(chain, older) == State::Pending);
	assert(readiness.watch_latest(chain, older) == State::Pending);
	assert(wl_event_loop_dispatch(loop, 0) == 0 && callbacks == 0);

	const auto newer = publish(3, second);
	assert(readiness.watch_latest(chain, newer) == State::Pending);
	assert(readiness.watch_latest(chain, older) == State::Superseded);
	int admitted = 0;
	FrameReadiness admission(loop, [&] {
		assert(chain.can_schedule_frame());
		++admitted;
	});
	assert(!chain.can_schedule_frame());
	assert(admission.watch_admission(chain));
	assert(eventfd_write(first, 1) == 0);
	assert(wl_event_loop_dispatch(loop, 0) == 0 && callbacks == 0);
	assert(admitted == 1);
	assert(eventfd_write(second, 1) == 0);
	assert(wl_event_loop_dispatch(loop, 50) == 0);
	assert(callbacks == 1 && selected == 3);
	assert(wl_event_loop_dispatch(loop, 0) == 0 && callbacks == 1);

	// Replacing the composition target detaches any outstanding watch.
	eventfd_t count;
	assert(eventfd_read(second, &count) == 0);
	const auto final = publish(4, second);
	assert(readiness.watch_latest(chain, final) == State::Pending);
	readiness.reset();
	assert(eventfd_write(second, 1) == 0);
	assert(wl_event_loop_dispatch(loop, 0) == 0 && callbacks == 1);
	close(first);
	close(second);
}

int main() {
	auto* loop = wl_event_loop_create();
	assert(loop);
	check_readiness(loop);

	int callbacks = 0;
	{
		DeadlineTimer timer(loop, [&] { ++callbacks; });
		timer.arm(monotonic_now_ns());
		timer.cancel();
		assert(wl_event_loop_dispatch(loop, 0) == 0 && callbacks == 0);
		timer.arm(monotonic_now_ns() + 200'000);
		assert(wl_event_loop_dispatch(loop, 50) == 0 && callbacks == 1);
		timer.arm(monotonic_now_ns());
	}
	assert(wl_event_loop_dispatch(loop, 0) == 0 && callbacks == 1);
	wl_event_loop_destroy(loop);
}
