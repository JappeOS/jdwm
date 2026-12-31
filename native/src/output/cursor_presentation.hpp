#pragma once

#include <cstdint>

struct wlr_output;
struct wlr_scene_output;

namespace zenith::render {

class OutputScheduler;

// Wayland thread only. Image/visibility changes take precedence over motion
// until a normal scene commit has installed the new hardware cursor.
class CursorPresentation {
public:
	void request(bool motion, const char* output);
	void committed();
	uint64_t motion_time() const { return motion_time_; }
	bool pending() const { return pending_ != Pending::None; }
	bool motion_only() const { return pending_ == Pending::Motion && !disabled_; }
	bool eligible(wlr_scene_output* scene) const;

	enum class Result { Submitted, Retry, Fallback };
	Result submit(wlr_output* output, OutputScheduler& scheduler);

private:
	enum class Pending { None, Motion, Scene };
	Pending pending_ = Pending::None;
	uint64_t motion_time_ = 0;
	unsigned busy_count_ = 0;
	bool disabled_ = false;
};

} // namespace zenith::render
