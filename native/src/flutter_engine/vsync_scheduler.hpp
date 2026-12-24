#pragma once

#include <algorithm>
#include <cassert>
#include <cstdint>
#include <deque>
#include <mutex>
#include <optional>

struct VsyncDispatch {
	std::optional<intptr_t> baton;
	uint64_t delay_ns = 0;
	uint64_t target_ns = 0;
	bool gpu_blocked = false;
	uint64_t start_ns = 0;
	bool more_pending = false;
};

// Only the request crosses from the engine's thread. All timestamps are in
// monotonic nanoseconds. A clock handover keeps the last delivered tick.
class VsyncScheduler {
public:
	void request(intptr_t baton) {
		std::scoped_lock lock(mutex_);
		pending_.push_back(baton);
	}

	std::deque<intptr_t> drain() {
		std::scoped_lock lock(mutex_);
		std::deque<intptr_t> result;
		result.swap(pending_);
		return result;
	}

	template<class CanSchedule>
	VsyncDispatch poll(uint64_t now,
					   uint64_t interval,
		               CanSchedule can_schedule,
	                   uint64_t phase = 0,
					   uint64_t lead = 0) {
		assert(interval > 0);
		std::scoped_lock lock(mutex_);
		if (pending_.empty())
			return {};

		uint64_t tick = last_tick_ ? last_tick_ + interval : now;
		if (phase) {
			// Nearest point on the new refresh grid. At least half a period
			// separates consecutive ticks even when switching equal-rate heads.
			const auto earliest = last_tick_ ? last_tick_ + interval / 2 : now - std::min(now, interval - 1);
			tick = earliest + (phase % interval + interval - earliest % interval) % interval;
		}

		// Moving from a slow head to a fast one must not move Flutter's
		// target timestamp backwards.
		if (tick + interval <= last_target_)
			tick += ((last_target_ - tick) / interval) * interval;

		if (tick > now)
			return {std::nullopt, tick - now};

		tick += ((now - tick) / interval) * interval;
		if (lead && tick + interval <= now + lead)
			return {std::nullopt, tick + interval - now};

		if (!can_schedule())
			return {std::nullopt, std::min<uint64_t>(interval / 5, 1'000'000), 0, true};

		last_tick_ = tick;
		last_target_ = tick + interval;
		auto baton = pending_.front();
		pending_.pop_front();
		return {baton, 0, tick + interval, false, tick, !pending_.empty()};
	}

private:
	std::mutex mutex_;
	std::deque<intptr_t> pending_;
	uint64_t last_tick_ = 0;
	uint64_t last_target_ = 0;
};
