#include "presentation_scheduler.hpp"

#include "frame_timing_trace.hpp"
#include "zenith_output_manager.hpp"
#include "output.hpp"
#include "server.hpp"

namespace zenith::render {

PresentationScheduler::PresentationScheduler(ZenithServer& server, wl_event_loop* loop)
	: server_(server),
	  vsync_(loop, [this] { poll(); }),
	  readiness_(loop, [this] { server_.output_manager->schedule_compositor_frame(); }),
	  admission_(loop, [this] { poll(); }) {}

void PresentationScheduler::reset() {
	readiness_.reset();
	admission_.reset();
	vsync_.cancel();
	for (const auto& output : server_.outputs)
		output->scheduler.reset();
}

void PresentationScheduler::reconcile() {
	reset();
	trace_frame_sample("scheduler-reconcile", "desktop", 0);
	poll();
}

void PresentationScheduler::published() {
	if (stopped_)
		return;

	// Retire a superseded fence even if the new frame is already complete.
	if (readiness_.watching())
		wait_for_frame();

	server_.output_manager->schedule_compositor_frame();
}

void PresentationScheduler::wait_for_frame() {
	auto chain = server_.output_manager->composition_source_swap_chain();
	if (chain && !stopped_)
		readiness_.watch_latest(*chain);
}

void PresentationScheduler::poll() {
	if (stopped_ || server_.is_shutting_down())
		return;

	auto* driver = server_.output_manager->vsync_driver_output();
	auto chain = server_.output_manager->composition_source_swap_chain();
	if (!driver || !chain || !server_.embedder_state) {
		vsync_.cancel();
		return;
	}

	const char* name = driver->wlr_output->name;
	if (driver_name_ != name) {
		if (frame_timing_enabled())
			wlr_log(WLR_INFO, "zenith:frame-timing driver=%s previous=%s", name, driver_name_.c_str());
		driver_name_ = name;
	}

	const auto& clock = driver->scheduler.clock();
	const auto now = FlutterEngineGetCurrentTime();
	auto dispatch = server_.embedder_state->poll_vsync(now, clock.interval(), *chain,
		clock.adaptive() || !clock.last() ? 0 : clock.phase(), driver->scheduler.lead());

	if (dispatch.delay_ns || dispatch.baton) {
		trace_frame_sample("vsync-backpressure", name, 0, dispatch.gpu_blocked);
		trace_frame_sample("vsync-request", name, 0, !dispatch.baton);
	}

	// Capacity returns when the oldest outstanding GPU job completes.
	// The output can independently wait for the newest frame to finish.
	if (dispatch.gpu_blocked)
		admission_.watch_admission(*chain);
	else
		admission_.reset();

	if (dispatch.delay_ns) {
		const auto deadline = now + dispatch.delay_ns;
		if (!dispatch.gpu_blocked || !vsync_.deadline() || deadline < vsync_.deadline())
			vsync_.arm(deadline);
	} else if (dispatch.baton) {
		trace_frame_sample("vsync-jitter", name, now - dispatch.start_ns);
		vsync_.arm(dispatch.more_pending ? dispatch.target_ns : 0);
		server_.embedder_state->on_vsync(*dispatch.baton, dispatch.start_ns, dispatch.target_ns);
	}
}

void PresentationScheduler::shutdown() {
	stopped_ = true;
	reset();
}

} // namespace zenith::render
