#pragma once

#include <algorithm>
#include <array>
#include <cstdint>

namespace zenith::render {

class PresentationClock {
public:
	void reset(uint64_t interval, bool adaptive) {
		interval_ = nominal_ = interval ? interval : 16'666'666;
		adaptive_ = adaptive;
		phase_ = last_ = 0;
	}

	uint64_t interval() const { return interval_; }
	uint64_t last() const { return last_; }
	bool adaptive() const { return adaptive_; }

	// The phase can outlive a long idle period. Skip elapsed refreshes in O(1).
	uint64_t next(uint64_t now) const {
		if (!phase_)
			return now + interval_;

		// The filtered phase may be slightly ahead of an early flip. That
		// refresh has already happened, so always target the following one.
		if (last_)
			now = std::max(now, last_ + interval_ / 2);
		if (now < phase_)
			return phase_;
		return phase_ + ((now - phase_) / interval_ + 1) * interval_;
	}

	uint64_t phase() const { return phase_; }

	void bootstrap(uint64_t start) {
		if (!phase_)
			phase_ = start;
	}

	bool observe(uint64_t when, uint64_t refresh, uint64_t now) {
		if (!when || when <= last_ || when > now + 200'000 || now > when + 4 * nominal_)
			return false;

		if (refresh >= nominal_ / 2 && refresh <= nominal_ * 2)
			interval_ = adaptive_ ? std::max(refresh, nominal_) : refresh;

		// Avoid folding a variable refresh or a discontinuity into the filter.
		if (!adaptive_ && last_ && when - last_ < 8 * interval_) {
			const auto predicted = next(when - std::min(when, interval_ / 2));
			const int64_t error = int64_t(when) - int64_t(predicted);
			if (error > -int64_t(interval_ / 4) && error < int64_t(interval_ / 4)) {
				phase_ = predicted + error / 4;
				last_ = when;
				return true;
			}
		}

		phase_ = last_ = when;
		return true;
	}

private:
	uint64_t nominal_ = 16'666'666;
	uint64_t interval_ = nominal_;
	uint64_t last_ = 0;
	uint64_t phase_ = 0;
	bool adaptive_ = false;
};

class SubmissionBudget {
public:
	uint64_t lead(uint64_t interval) const {
		return std::min(budget_, interval * 3 / 4);
	}

	void record(uint64_t elapsed) {
		samples_[index_] = elapsed;
		index_ = (index_ + 1) % samples_.size();
		count_ = std::min(count_ + 1, samples_.size());

		auto sorted = samples_;
		auto percentile = sorted.begin() + (95 * count_ - 1) / 100;
		std::nth_element(sorted.begin(), percentile, sorted.begin() + count_);
		const uint64_t estimate = *percentile + margin;
		if (estimate > budget_) {
			budget_ = estimate;
		} else {
			budget_ -= (budget_ - estimate) / 32;
		}
	}

	void missed(uint64_t interval) {
		budget_ = std::min(budget_ + margin, interval * 3 / 4);
	}

private:
	static constexpr uint64_t margin = 250'000;
	std::array<uint64_t, 120> samples_{};
	size_t count_ = 0;
	size_t index_ = 0;
	uint64_t budget_ = 1'000'000;
};

} // namespace zenith::render
