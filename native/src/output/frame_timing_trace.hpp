#pragma once

#include <cstdint>
#include <cstdlib>
#include <string>
#include <time.h>
#include <unordered_map>
#include <array>
#include <algorithm>
#include <vector>
#include "damage_history.hpp"
#include "util/environment.hpp"

extern "C" {
#include <wlr/util/log.h>
}

namespace zenith::render {

inline bool frame_timing_enabled() {
	static const bool enabled = zenith::config::flag_enabled("ZENITH_TRACE_FRAME_TIMING");
	return enabled;
}

inline uint64_t frame_trace_now() {
	if (!frame_timing_enabled()) {
		return 0;
	}
	timespec now{};
	clock_gettime(CLOCK_MONOTONIC, &now);
	return uint64_t(now.tv_sec) * 1'000'000'000ull + uint64_t(now.tv_nsec);
}

// Aggregate per thread and output: no global lock, GL queries, or per-frame
// log traffic. A sample is an attempt, not necessarily a presented frame.
inline void trace_frame_sample(const char* stage, const char* output,
                              uint64_t elapsed_ns, bool blocked = false) {
	if (!frame_timing_enabled()) {
		return;
	}
	struct Stats {
		uint64_t since = 0, count = 0, total = 0, maximum = 0, blocked = 0;
	};
	thread_local std::unordered_map<std::string, Stats> stats;
	auto& sample = stats[std::string(output) + ":" + stage];
	uint64_t now = frame_trace_now();
	if (sample.since == 0) sample.since = now;
	++sample.count;
	sample.total += elapsed_ns;
	if (elapsed_ns > sample.maximum) sample.maximum = elapsed_ns;
	if (blocked) ++sample.blocked;
	if (now - sample.since < 1'000'000'000ull) return;
	wlr_log(WLR_INFO,
	        "zenith:frame-timing output=%s stage=%s samples=%llu avg_ms=%.3f max_ms=%.3f blocked=%llu",
	        output, stage, (unsigned long long) sample.count,
	        double(sample.total) / double(sample.count) / 1e6,
	        double(sample.maximum) / 1e6, (unsigned long long) sample.blocked);
	sample = {};
	sample.since = now;
}

// One sample per synchronized presentation with motion. Keep the distribution
// out of the general stage counters and reuse its storage across trace windows.
inline void trace_cursor_latency(const char* output, uint64_t elapsed_ns) {
	if (!frame_timing_enabled())
		return;

	struct Batch {
		uint64_t since = 0;
		std::vector<uint64_t> values;
	};

	thread_local std::unordered_map<std::string, Batch> batches;
	auto& batch = batches[output];
	const auto now = frame_trace_now();
	if (!batch.since)
		batch.since = now;

	auto& values = batch.values;
	values.push_back(elapsed_ns);
	if (now - batch.since < 1'000'000'000ull)
		return;

	std::sort(values.begin(), values.end());
	const auto n = values.size();
	const double median = (values[(n - 1) / 2] + values[n / 2]) / 2e6;
	wlr_log(WLR_INFO, "zenith:frame-timing output=%s stage=cursor-present-latency "
	        "samples=%zu median_ms=%.3f p95_ms=%.3f max_ms=%.3f",
	        output, n, median, values[n - 1 - n / 20] / 1e6, values.back() / 1e6);

	values.clear();
	batch.since = now;
}

inline void trace_damage(const char* stage, const char* output, const Damage& damage) {
	if (!frame_timing_enabled())
		return;

	struct Stats {
		uint64_t since = 0, count = 0, area = 0;
		std::array<uint64_t, 8> reasons{};
	};

	thread_local std::unordered_map<std::string, Stats> stats;
	auto& sample = stats[std::string(output) + ":" + stage];
	const auto now = frame_trace_now();
	if (!sample.since)
		sample.since = now;
	++sample.count;
	sample.area += static_cast<uint64_t>(damage.area());
	++sample.reasons[static_cast<size_t>(damage.reason)];
	if (now - sample.since < 1'000'000'000ull)
		return;
	wlr_log(WLR_INFO, "zenith:damage output=%s stage=%s samples=%llu area=%llu "
		"missing=%llu invalid=%llu first_use=%llu history_lost=%llu generation=%llu forced=%llu readback=%llu",
		output, stage, (unsigned long long)sample.count, (unsigned long long)sample.area,
		(unsigned long long)sample.reasons[1], (unsigned long long)sample.reasons[2],
		(unsigned long long)sample.reasons[3], (unsigned long long)sample.reasons[4],
		(unsigned long long)sample.reasons[5], (unsigned long long)sample.reasons[6],
		(unsigned long long)sample.reasons[7]);
	sample = {};
	sample.since = now;
}

class FrameTimingScope {
public:
	FrameTimingScope(const char* stage, const char* output)
		: stage_(stage), output_(output), start_(frame_trace_now()) {}
	~FrameTimingScope() {
		if (start_ != 0) trace_frame_sample(stage_, output_, frame_trace_now() - start_);
	}
private:
	const char* stage_;
	const char* output_;
	uint64_t start_;
};

} // namespace zenith::render
