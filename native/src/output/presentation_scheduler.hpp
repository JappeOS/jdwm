#pragma once

#include "deadline_timer.hpp"
#include "frame_selection.hpp"
#include "presentation_clock.hpp"
#include <string>

struct ZenithServer;

namespace zenith::render {

// One Flutter clock shared by the desktop. No output owns its wakeup.
class PresentationScheduler {
public:
	PresentationScheduler(ZenithServer& server, wl_event_loop* loop);

	void reconcile();
	void published(uint64_t serial, uint64_t published_at);
	void poll();
	void shutdown();

private:
	void reset();
	void source_ready();

	ZenithServer& server_;
	DeadlineTimer vsync_;
	FrameReadiness readiness_;
	FrameReadiness admission_;
	FrameProduction production_;
	std::string driver_name_;
	bool stopped_ = false;
};

} // namespace zenith::render
