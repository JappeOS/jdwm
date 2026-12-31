#include "presentation_scheduler.hpp"

#include "frame_timing_trace.hpp"
#include "zenith_output_manager.hpp"
#include "output.hpp"
#include "server.hpp"

namespace zenith::render {

PresentationScheduler::PresentationScheduler(ZenithServer& server, wl_event_loop* loop)
	: server_(server),
	  vsync_(loop, [this] { poll(); }),
	  readiness_(loop, [this] { source_ready(); }),
	  admission_(loop, [this] { poll(); }) {}

void PresentationScheduler::reset() {
	readiness_.reset();
	admission_.reset();
	production_ = {};
	vsync_.cancel();
	for (const auto& output : server_.outputs) {
		output->scheduler.reset();
		output->cursor_presentation = {};
	}
}

void PresentationScheduler::reconcile() {
	reset();
	trace_frame_sample("scheduler-reconcile", "desktop", 0);
	poll();
}

void PresentationScheduler::published(uint64_t serial, uint64_t published_at) {
	if (stopped_)
		return;

	auto chain = server_.output_manager->composition_source_swap_chain();
	if (!chain)
		return;

	// Observe completion from publication, even if the output is still
	// waiting for its last page flip when the GPU finishes this frame.
	const auto state = readiness_.watch_latest(*chain, serial);
	if (state == FrameReadiness::State::Superseded)
		return;

	production_.published(published_at);
	if (state == FrameReadiness::State::Ready)
		source_ready();

	server_.output_manager->schedule_compositor_frame();
}

void PresentationScheduler::source_ready() {
	auto* driver = server_.output_manager->vsync_driver_output();
	if (driver && driver_name_ == driver->wlr_output->name) {
		const auto now = monotonic_now_ns();
		const auto& clock = driver->scheduler.clock();
		const auto lead = driver->scheduler.lead();
		const auto previous = production_.timing(clock, now, lead);
		const auto elapsed = production_.ready(now, lead);
		if (elapsed)
			trace_frame_sample("flutter-ready", driver_name_.c_str(), elapsed);

		// A new engine request may already be waiting on the old phase.
		if (vsync_.deadline() && previous.advance != production_.timing(clock, now, lead).advance)
			poll();
	}

	for (const auto& output : server_.outputs) {
		if (output->scheduler.waiting_for_source()) {
			output->scheduler.source_ready();
			output->scheduler.request();
		}
	}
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
		production_ = {};
	}

	const auto& clock = driver->scheduler.clock();
	const auto now = FlutterEngineGetCurrentTime();
	const auto timing = production_.timing(clock, now, driver->scheduler.lead());
	auto dispatch = server_.embedder_state->poll_vsync(now, clock.interval(), *chain,
		timing.phase, timing.lead);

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
		production_.dispatched(now, clock.interval());
		trace_frame_sample("flutter-advance", name, timing.advance);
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
