#pragma once

#include "deadline_timer.hpp"
#include "frame_selection.hpp"
#include <string>

struct ZenithServer;

namespace zenith::render {

// One Flutter clock shared by the desktop. No output owns its wakeup.
class PresentationScheduler {
public:
	PresentationScheduler(ZenithServer& server, wl_event_loop* loop);

	void reconcile();
	void published();
	void poll();
	void wait_for_frame();
	void shutdown();

private:
	void reset();

	ZenithServer& server_;
	DeadlineTimer vsync_;
	FrameReadiness readiness_;
	FrameReadiness admission_;
	std::string driver_name_;
	bool stopped_ = false;
};

} // namespace zenith::render
