#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <utility>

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

	// A commit timestamp is unrelated to the refresh phase. After a gap
	// let the next page flip establish a fresh reference on both timelines.
	uint64_t phase_at(uint64_t now) const {
		if (adaptive_ || !last_ || now > last_ + 8 * interval_)
			return 0;
		return phase_;
	}

	uint64_t next(uint64_t now) const {
		if (!phase_at(now))
			return now + interval_;

		// The filtered phase may be slightly ahead of an early flip. That
		// refresh has already happened, so always target the following one.
		now = std::max(now, last_ + interval_ / 2);
		if (now < phase_)
			return phase_;
		return phase_ + ((now - phase_) / interval_ + 1) * interval_;
	}

	bool observe(uint64_t when, uint64_t refresh, uint64_t now) {
		// DRM can signal during vertical blanking with a timestamp for
		// scanout slightly ahead of receipt. Bound the skew by the mode.
		if (!when || when <= last_ || when > now + nominal_ / 4 || now > when + 4 * nominal_)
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

class DurationHistory {
public:
	uint64_t record(uint64_t elapsed) {
		samples_[index_] = elapsed;
		index_ = (index_ + 1) % samples_.size();
		count_ = std::min(count_ + 1, samples_.size());

		auto sorted = samples_;
		auto percentile = sorted.begin() + (95 * count_ - 1) / 100;
		std::nth_element(sorted.begin(), percentile, sorted.begin() + count_);
		return *percentile;
	}

private:
	std::array<uint64_t, 120> samples_{};
	size_t count_ = 0;
	size_t index_ = 0;
};

// Flutter and the output share a deadline. When rendering and submission
// overlap, advance the producer's tick while keeping the physical target fixed.
class FrameProduction {
public:
	struct Timing {
		uint64_t phase;
		uint64_t lead;
		uint64_t advance;
	};

	Timing timing(const PresentationClock& clock, uint64_t now, uint64_t lead) const {
		const auto phase = clock.phase_at(now);
		if (!phase)
			return {0, lead, 0};

		// The engine's target is the next producer tick. Translate the
		// admission cutoff into that same timebase exactly once.
		const auto advance = std::min(advance_, lead);
		return {phase + clock.interval() - advance, lead - advance, advance};
	}

	void dispatched(uint64_t now, uint64_t interval) {
		dispatched_ = now;
		interval_ = interval;
	}

	void published(uint64_t when) {
		// Some ticks produce no frame. A queued publication from before
		// the most recent tick cannot be used to measure that tick.
		start_ = when >= dispatched_ ? std::exchange(dispatched_, 0) : 0;
	}

	uint64_t ready(uint64_t now, uint64_t lead) {
		const auto start = std::exchange(start_, 0);
		if (!start || now <= start || now - start >= interval_)
			return 0;

		const auto elapsed = now - start;
		const auto required = history_.record(elapsed) + lead + 250'000;
		const auto shortfall = required > interval_ ? required - interval_ : 0;
		const auto desired = std::min(shortfall, interval_ / 2);

		// Move gradually to avoid a short frame or a skipped tick when
		// the output budget changes abruptly during cursor-only repaints.
		const auto step = interval_ / 32;
		if (desired > advance_)
			advance_ += std::min(desired - advance_, step);
		else
			advance_ -= std::min(advance_ - desired, step);
		return elapsed;
	}

private:
	DurationHistory history_;
	uint64_t dispatched_ = 0;
	uint64_t interval_ = 0;
	uint64_t start_ = 0;
	uint64_t advance_ = 0;
};

class SubmissionBudget {
public:
	uint64_t lead(uint64_t interval) const {
		return std::min(work_ + reserve_, interval * 3 / 4);
	}

	uint64_t reserve() const { return reserve_; }

	void record(uint64_t elapsed) {
		const uint64_t estimate = history_.record(elapsed);
		if (estimate > work_) {
			work_ = estimate;
		} else {
			work_ -= (work_ - estimate) / 32;
		}
	}

	// Returning from commit leaves GPU and scanout work outstanding. Learn
	// its required slack separately, so a run of cheap commits cannot erase
	// it. Only a successful flip with less slack demonstrates a lower cost.
	void presented(uint64_t completed, uint64_t target, uint64_t when, uint64_t interval) {
		if (!completed || completed >= target)
			return;

		const auto slack = target - completed;
		if (when > target + interval / 2) {
			// A single missed refresh is useful evidence. Ignore longer
			// stalls and limit how much a single outlier can add.
			if (when > target + interval + interval / 2)
				return;

			const auto step = std::max(margin, interval / 32);
			const auto estimate = std::min(slack + step, reserve_ + interval / 8);
			reserve_ = std::min(std::max(reserve_, estimate), interval * 3 / 4);
		} else if (when + interval / 2 >= target && slack + margin < reserve_) {
			reserve_ -= (reserve_ - slack - margin) / 32;
		}
	}

private:
	static constexpr uint64_t margin = 250'000;
	DurationHistory history_;
	uint64_t work_ = 750'000;
	uint64_t reserve_ = margin;
};

} // namespace zenith::render
