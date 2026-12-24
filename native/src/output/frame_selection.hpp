#pragma once

#include "swap_chain.hpp"
#include <functional>
#include <wayland-server-core.h>

namespace zenith::render {

// A one-shot observer for the shared producer. Own only a duplicate descriptor,
// never a slot lease. The callback must reselect and verify GPU readiness.
class FrameReadiness {
public:
	enum class State { Superseded, Ready, Pending, Unavailable };

	FrameReadiness(wl_event_loop* loop, std::function<void()> wake)
		: loop_(loop), wake_(std::move(wake)) {}

	FrameReadiness(const FrameReadiness&) = delete;
	FrameReadiness& operator=(const FrameReadiness&) = delete;

	~FrameReadiness() { reset(); }

	bool watching() const { return source_ != nullptr; }

	void reset() {
		if (source_) wl_event_source_remove(source_);
		if (fd_ >= 0) close(fd_);
		source_ = nullptr;
		fd_ = -1;
	}

	template<class T>
	State watch_latest(SwapChain<T>& chain, uint64_t serial) {
		std::scoped_lock lock(chain.mutex);
		const auto& latest = chain.latest_buffer;
		if (!latest || latest->frame_serial.load() != serial)
			return State::Superseded;

		if (source_ && generation_ == latest->generation && serial_ == serial)
			return State::Pending;

		reset();
		if (latest->is_ready_nonblocking())
			return State::Ready;

		generation_ = latest->generation;
		serial_ = serial;
		return attach(latest->duplicate_ready_fence()) ? State::Pending : State::Unavailable;
	}

	template<class T>
	bool watch_admission(SwapChain<T>& chain) {
		return watching() || attach(chain.duplicate_admission_fence());
	}

private:
	bool attach(int fd) {
		if (fd < 0) return false;
		fd_ = fd;
		source_ = wl_event_loop_add_fd(loop_, fd_, WL_EVENT_READABLE, dispatch, this);
		if (!source_) reset();
		return source_ != nullptr;
	}

	static int dispatch(int, uint32_t mask, void* data) {
		auto& self = *static_cast<FrameReadiness*>(data);
		self.reset();
		// An error is not completion. The output's deadline retry remains armed.
		if (mask == WL_EVENT_READABLE)
			self.wake_();
		return 0;
	}

	wl_event_loop* loop_;
	std::function<void()> wake_;
	wl_event_source* source_ = nullptr;
	int fd_ = -1;
	uint64_t generation_ = 0;
	uint64_t serial_ = 0;
};

} // namespace zenith::render
