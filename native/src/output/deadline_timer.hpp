#pragma once

#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <stdexcept>
#include <sys/timerfd.h>
#include <unistd.h>
#include <wayland-server-core.h>

namespace zenith::render {

inline uint64_t monotonic_now_ns() {
	timespec now{};
	clock_gettime(CLOCK_MONOTONIC, &now);
	return uint64_t(now.tv_sec) * 1'000'000'000 + now.tv_nsec;
}

// One absolute deadline. An event queued before cancellation or rearming
// cannot invoke the new callback unless its expiration is actually readable.
class DeadlineTimer {
public:
	DeadlineTimer(wl_event_loop* loop, std::function<void()> callback)
		: loop_(loop), callback_(std::move(callback)) {
		fd_ = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK);
		if (fd_ >= 0)
			source_ = wl_event_loop_add_fd(loop, fd_, WL_EVENT_READABLE, dispatch, this);

		if (!source_ && !use_wayland_timer())
			throw std::runtime_error("could not attach presentation timer");
	}

	DeadlineTimer(const DeadlineTimer&) = delete;
	DeadlineTimer& operator=(const DeadlineTimer&) = delete;

	~DeadlineTimer() {
		if (source_) wl_event_source_remove(source_);
		if (fd_ >= 0) close(fd_);
	}

	uint64_t deadline() const { return deadline_; }

	void cancel() { arm(0); }

	void arm(uint64_t deadline) {
		if (deadline == deadline_)
			return;

		deadline_ = deadline;
		if (fd_ >= 0) {
			itimerspec spec{};
			spec.it_value.tv_sec = deadline / 1'000'000'000;
			spec.it_value.tv_nsec = deadline % 1'000'000'000;
			if (timerfd_settime(fd_, TFD_TIMER_ABSTIME, &spec, nullptr) == 0)
				return;
			use_wayland_timer();
		}

		// libwayland shares one timer fd across its millisecond timers.
		// This still works when the process runs out of descriptors.
		const auto now = monotonic_now_ns();
		const auto delay = deadline > now ? deadline - now : 1;
		const int ms = deadline ? int((delay + 999'999) / 1'000'000) : 0;
		if (!source_ || wl_event_source_timer_update(source_, ms) < 0) {
			deadline_ = 0;
			std::perror("zenith: could not update presentation timer");
		}
	}

private:
	bool use_wayland_timer() {
		if (source_) wl_event_source_remove(source_);
		if (fd_ >= 0) close(fd_);
		fd_ = -1;
		source_ = wl_event_loop_add_timer(loop_, [](void* data) {
			auto& timer = *static_cast<DeadlineTimer*>(data);
			timer.deadline_ = 0;
			timer.callback_();
			return 0;
		}, this);
		return source_ != nullptr;
	}

	static int dispatch(int fd, uint32_t, void* data) {
		auto& timer = *static_cast<DeadlineTimer*>(data);
		uint64_t count;
		ssize_t result;
		do {
			result = read(fd, &count, sizeof(count));
		} while (result < 0 && errno == EINTR);

		if (result == sizeof(count)) {
			timer.deadline_ = 0;
			timer.callback_();
		}
		return 0;
	}

	wl_event_loop* loop_;
	std::function<void()> callback_;
	int fd_ = -1;
	wl_event_source* source_ = nullptr;
	uint64_t deadline_ = 0;
};

} // namespace zenith::render
