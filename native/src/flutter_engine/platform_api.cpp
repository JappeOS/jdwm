#include <linux/input-event-codes.h>
#include <csignal>
#include <cerrno>
#include <cstring>
#include <cstdlib>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include "platform_api.hpp"
#include "server.hpp"
#include "encodable_value.h"
#include "time.hpp"
#include "util/embedder/keyboard_helpers.hpp"
#include "util/embedder/mouse_button_mapping.hpp"
#include "assert.hpp"
#include "util/wlr/wlr_extensions.hpp"
#include "auth.hpp"
#include "output/zenith_output_manager.hpp"
#include "xwayland_input_helpers.hpp"
#include "cursor_debug.hpp"

extern "C" {
#define static
#include "wlr/types/wlr_seat.h"
#include "wlr/util/log.h"
#undef static
}

// Capture the visibility interval as well as checking at delivery time.
static void enqueue_client_input(ZenithServer* server, std::function<void()> action) {
	const auto token = server->client_input.token();
	server->callable_queue.enqueue([server, token, action = std::move(action)] {
		if (server->client_input.allows(token)) action();
	});
}

void set_client_input_enabled(
	ZenithServer* server,
	const flutter::MethodCall<>& call,
    std::unique_ptr<flutter::MethodResult<>>&& result
) {
	const bool enabled = std::get<bool>(call.arguments()[0]);
	auto reply = std::shared_ptr<flutter::MethodResult<>>(std::move(result));
	server->callable_queue.enqueue([server, enabled, reply] {
		server->set_client_input_enabled(enabled);
		server->embedder_state->callable_queue.enqueue([reply] { reply->Success(); });
	});
}

static bool encodable_to_double(const flutter::EncodableValue& value, double* out) {
	if (out == nullptr) {
		return false;
	}
	if (auto* v = std::get_if<int32_t>(&value)) {
		*out = (double) *v;
		return true;
	}
	if (auto* v = std::get_if<int64_t>(&value)) {
		*out = (double) *v;
		return true;
	}
	if (auto* v = std::get_if<double>(&value)) {
		*out = *v;
		return true;
	}
	return false;
}

struct ResizeWindowRequest {
	int width = 0;
	int height = 0;
	bool has_x = false;
	bool has_y = false;
	double requested_x = 0.0;
	double requested_y = 0.0;
};

static std::mutex g_resize_window_requests_mutex;
static std::unordered_map<size_t, ResizeWindowRequest> g_pending_resize_window_requests;
static std::unordered_set<size_t> g_resize_window_worker_scheduled;

static void update_toplevel_geometry_cache(
	ZenithServer* server, size_t view_id, const ResizeWindowRequest& request) {
	if (server == nullptr || request.width <= 0 || request.height <= 0) {
		return;
	}

	auto existing = server->toplevel_geometries.find(view_id);
	if (request.has_x && request.has_y) {
		const bool moved = existing == server->toplevel_geometries.end() ||
			existing->second.x != static_cast<int>(request.requested_x) ||
			existing->second.y != static_cast<int>(request.requested_y);

		server->toplevel_geometries.insert_or_assign(view_id, wlr_box{
			.x = static_cast<int>(request.requested_x),
			.y = static_cast<int>(request.requested_y),
			.width = request.width,
			.height = request.height,
		});

		if (moved) {
			auto parent = server->xdg_toplevels.find(view_id);
			if (parent != server->xdg_toplevels.end())
				update_popup_children(parent->second->xdg_toplevel->base);
		}

		return;
	}

	if (existing != server->toplevel_geometries.end()) {
		existing->second.width = request.width;
		existing->second.height = request.height;
	}
}

static void apply_resize_window_request(ZenithServer* server, size_t view_id, const ResizeWindowRequest& request) {
	auto view_it = server->toplevels.find(view_id);
	if (view_it == server->toplevels.end()) {
		return;
	}
	update_toplevel_geometry_cache(server, view_id, request);
	if (zenith::xwayland_input::configure_xwayland_toplevel(
			server,
			view_id,
			request.width,
			request.height,
			request.has_x,
			request.has_y,
			request.requested_x,
			request.requested_y
		)) {
		return;
	}

	auto* view = view_it->second.get();
	view->resize((size_t) request.width, (size_t) request.height);
}

void startup_complete(ZenithServer* server, const flutter::MethodCall<>& call,
                      std::unique_ptr<flutter::MethodResult<>>&& result) {

	server->callable_queue.enqueue([server] {
		if (server->is_shutting_down())
			return;
		if (!server->startup_command.empty()) {
			if (fork() == 0) {
				// Children must not inherit the event loop's blocked exit signals.
				sigset_t signals;
				sigemptyset(&signals);
				sigaddset(&signals, SIGINT);
				sigaddset(&signals, SIGTERM);
				sigprocmask(SIG_UNBLOCK, &signals, nullptr);
				execl("/bin/sh", "/bin/sh", "-c", server->startup_command.c_str(), nullptr);
				wlr_log(WLR_ERROR, "Failed to launch startup command '%s': %s",
				        server->startup_command.c_str(), strerror(errno));
				_exit(127);
			}
		}
	});
	result->Success();
}

void activate_window(ZenithServer* server,
                     const flutter::MethodCall<>& call,
                     std::unique_ptr<flutter::MethodResult<>>&& result) {

	auto list = std::get<flutter::EncodableList>(call.arguments()[0]);
	size_t view_id = list[0].LongValue();
	bool activate = std::get<bool>(list[1]);

	const auto token = server->client_input.token();
	server->callable_queue.enqueue([server, view_id, activate, token] {
		if (activate && !server->client_input.allows(token)) return;
		auto view_it = server->toplevels.find(view_id);
		if (view_it == server->toplevels.end()) {
			return;
		}
		auto* view = view_it->second.get();
		view->focus(activate);
	});

	result->Success();
}

void pointer_hover(ZenithServer* server,
                   const flutter::MethodCall<>& call,
                   std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);

	double x = std::get<double>(args[flutter::EncodableValue("x")]);
	double y = std::get<double>(args[flutter::EncodableValue("y")]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();

	enqueue_client_input(server, [server, x, y, view_id] {
		auto view_it = server->surfaces.find(view_id);
		if (view_it == server->surfaces.end()) {
			zenith::xwayland_input::log_missing_surface_debug(view_id, x, y);
			return;
		}

		ZenithSurface* view = view_it->second.get();
		if (!view->surface->mapped)
			return; // A hover may be queued across unmap.

		double local_x = x;
		double local_y = y;
		const bool xwayland_coords_remapped =
			zenith::xwayland_input::remap_pointer_coords(view->surface, &local_x, &local_y);

		const bool need_enter = server->seat->pointer_state.focused_surface != view->surface;
		if (need_enter) {
			zenith::xwayland_input::log_pointer_focus_debug("before-enter", server, view_id, view->surface, local_x, local_y, xwayland_coords_remapped, false);
			wlr_seat_pointer_notify_enter(server->seat, view->surface, local_x, local_y);
			zenith::xwayland_input::log_pointer_focus_debug("after-enter", server, view_id, view->surface, local_x, local_y, xwayland_coords_remapped, false);
		}
		if (xwayland_coords_remapped && server->seat->pointer_state.focused_surface != view->surface) {
			// Fallback for misreported Xwayland input regions: keep routing stable.
			double fallback_x = view->surface->current.width > 0
				? (double) view->surface->current.width / 2.0
				: 0.0;
			double fallback_y = view->surface->current.height > 0
				? (double) view->surface->current.height / 2.0
				: 0.0;
			wlr_seat_pointer_notify_enter(server->seat, view->surface, fallback_x, fallback_y);
			local_x = fallback_x;
			local_y = fallback_y;
			zenith::xwayland_input::log_pointer_focus_debug("after-fallback-enter", server, view_id, view->surface, local_x, local_y, xwayland_coords_remapped, true);
		}

		// Resolve constraints after entering, before sending any absolute motion.
		// Flutter callbacks may have been queued before the client acquired its
		// lock, or generated by a button event/layout change while it was locked.
		server_update_pointer_constraint(server);

		if (server->pointer != nullptr) {
			server->pointer->trace(server->pointer->is_client_locked() ? "flutter-motion-blocked" : "flutter-motion",
			                       local_x, local_y);
		}

		if (server->pointer == nullptr || !server->pointer->is_client_locked()) {
			wlr_seat_pointer_notify_motion(server->seat, current_time_milliseconds(), local_x, local_y);
			zenith::xwayland_input::log_pointer_focus_debug("after-motion", server, view_id, view->surface, local_x, local_y, xwayland_coords_remapped, false);
		}

		wlr_seat_pointer_notify_frame(server->seat);
		zenith::xwayland_input::log_pointer_focus_debug("after-frame", server, view_id, view->surface, local_x, local_y, xwayland_coords_remapped, false);
	});
	result->Success();
}

void pointer_exit(ZenithServer* server,
                  const flutter::MethodCall<>& call,
                  std::unique_ptr<flutter::MethodResult<>>&& result) {

	server->callable_queue.enqueue([server] {
		zenith::xwayland_input::log_pointer_focus_debug("before-clear-focus", server, 0, nullptr, 0.0, 0.0, false, false);
		wlr_seat_pointer_notify_clear_focus(server->seat);
		zenith::xwayland_input::log_pointer_focus_debug("after-clear-focus", server, 0, nullptr, 0.0, 0.0, false, false);
		server_update_pointer_constraint(server);
	});
	result->Success();
}

void close_window(ZenithServer* server,
                  const flutter::MethodCall<>& call,
                  std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();

	server->callable_queue.enqueue([server, view_id] {
		auto view_it = server->toplevels.find(view_id);
		if (view_it == server->toplevels.end()) {
			return;
		}
		auto* view = view_it->second.get();
		view->request_close();
	});
	result->Success();
}

void set_focused_output(ZenithServer* server,
                        const flutter::MethodCall<>& call,
                        std::unique_ptr<flutter::MethodResult<>>&& result) {
	const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
	if (!args) {
		result->Error("invalid_arguments", "Expected an output argument map");
		return;
	}

	auto it = args->find(flutter::EncodableValue("id"));
	if (it == args->end() || (!it->second.IsNull() && !std::holds_alternative<std::string>(it->second))) {
		result->Error("invalid_arguments", "Expected a nullable output name");
		return;
	}

	if (auto* id = std::get_if<std::string>(&it->second)) {
		server->callable_queue.enqueue([server, name = *id] {
			if (!server->is_shutting_down())
				server->output_manager->set_focused_output(name);
		});
	}

	result->Success();
}

void set_window_resizing(ZenithServer* server,
                         const flutter::MethodCall<>& call,
                         std::unique_ptr<flutter::MethodResult<>>&& result) {
	const auto& args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	const size_t view_id = args.at(flutter::EncodableValue("view_id")).LongValue();
	const bool resizing = std::get<bool>(args.at(flutter::EncodableValue("resizing")));

	server->callable_queue.enqueue([server, view_id, resizing] {
		auto it = server->xdg_toplevels.find(view_id);
		if (it != server->xdg_toplevels.end() && (!resizing || it->second->allow_resize())) {
			it->second->resize_state.set_resizing(resizing);
		}
	});
	result->Success();
}

void resize_window(ZenithServer* server,
                   const flutter::MethodCall<>& call,
                   std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();
	auto width = std::get<int>(args[flutter::EncodableValue("width")]);
	auto height = std::get<int>(args[flutter::EncodableValue("height")]);
	double requested_x = 0.0;
	double requested_y = 0.0;
	const bool has_x = [&] {
		auto it = args.find(flutter::EncodableValue("x"));
		return it != args.end() && encodable_to_double(it->second, &requested_x);
	}();
	const bool has_y = [&] {
		auto it = args.find(flutter::EncodableValue("y"));
		return it != args.end() && encodable_to_double(it->second, &requested_y);
	}();

	ResizeWindowRequest request = {
		.width = width,
		.height = height,
		.has_x = has_x,
		.has_y = has_y,
		.requested_x = requested_x,
		.requested_y = requested_y,
	};

	bool enqueue_worker = false;
	{
		std::scoped_lock lock(g_resize_window_requests_mutex);
		g_pending_resize_window_requests.insert_or_assign(view_id, request);
		enqueue_worker = g_resize_window_worker_scheduled.insert(view_id).second;
	}

	if (enqueue_worker) {
		server->callable_queue.enqueue([server, view_id] {
			while (true) {
				ResizeWindowRequest next_request = {};
				{
					std::scoped_lock lock(g_resize_window_requests_mutex);
					auto pending_it = g_pending_resize_window_requests.find(view_id);
					if (pending_it == g_pending_resize_window_requests.end()) {
						g_resize_window_worker_scheduled.erase(view_id);
						break;
					}
					next_request = pending_it->second;
					g_pending_resize_window_requests.erase(pending_it);
				}
				apply_resize_window_request(server, view_id, next_request);
			}
		});
	}

	result->Success();
}

void maximize_window(ZenithServer* server, const flutter::MethodCall<>& call,
                     std::unique_ptr<flutter::MethodResult<>>&& result) {
	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();
	auto value = std::get<bool>(args[flutter::EncodableValue("value")]);

	server->callable_queue.enqueue([server, view_id, value] {
		auto view_it = server->toplevels.find(view_id);
		if (view_it == server->toplevels.end()) {
			return;
		}
		auto* view = view_it->second.get();
		view->maximize(value);
		server->embedder_state->set_window_state(view_id, value, view->visible(), view->protocol());
	});

	result->Success();
}

void unregister_view_texture(ZenithServer* server,
                             const flutter::MethodCall<>& call,
                             std::unique_ptr<flutter::MethodResult<>>&& result) {

	size_t texture_id = call.arguments()[0].LongValue();

	FlutterEngineUnregisterExternalTexture(server->embedder_state->get_engine(), (int64_t) texture_id);

	server->callable_queue.enqueue([server, texture_id] {
		server->embedder_state->external_textures.erase(texture_id);
	});

	result->Success();
}

void mouse_button_event(ZenithServer* server, const flutter::MethodCall<>& call,
                        std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	auto is_pressed = std::get<bool>(args[flutter::EncodableValue("is_pressed")]);
	auto button = std::get<int>(args[flutter::EncodableValue("button")]);

	const uint32_t linux_button = flutter_mouse_button_to_linux(button);
	if (linux_button == 0) {
		result->Success();
		return;
	}

	enqueue_client_input(server, [server, linux_button, is_pressed] {
		zenith::xwayland_input::log_button_focus_debug("before-button", server, linux_button, is_pressed);
		wlr_seat_pointer_notify_button(server->seat, current_time_milliseconds(), linux_button,
		                               is_pressed ? WL_POINTER_BUTTON_STATE_PRESSED : WL_POINTER_BUTTON_STATE_RELEASED);
		// FIXME:
		// We should not manually trigger a frame event because one is received automatically by ZenithPointer at the right
		// time. However, by the time this frame event is received, the button event has not finished routing through
		// Flutter and back to the platform, therefore, it will be sent too early and their execution order is swapped.
		// The frame event has to come after the button event, so call it manually here.
		// There are now 2 frame events generated per button event, one before, and one after. It doesn't seem to cause any
		// problems in the applications that I tested though.
		// In any case, pointer support is considered a second-class citizen as this desktop environment is targeted towards
		// mobile devices first and foremost, but the pointer is still useful during development.
		wlr_seat_pointer_notify_frame(server->seat);
		zenith::xwayland_input::log_button_focus_debug("after-button", server, linux_button, is_pressed);
	});
	result->Success();
}

void change_window_visibility(ZenithServer* server, const flutter::MethodCall<>& call,
                              std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();
	auto visible = std::get<bool>(args[flutter::EncodableValue("visible")]);

	server->callable_queue.enqueue([server, view_id, visible] {
		auto view_it = server->toplevels.find(view_id);
		if (view_it == server->toplevels.end()) {
			return;
		}
		auto* view = view_it->second.get();
		view->set_visible(visible);
		server->embedder_state->set_window_state(view_id, view->maximized(), view->visible(), view->protocol());
	});
	result->Success();
}

void touch_down(ZenithServer* server, const flutter::MethodCall<>& call,
                std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();
	auto touch_id = std::get<int>(args[flutter::EncodableValue("touch_id")]);
	auto x = std::get<double>(args[flutter::EncodableValue("x")]);
	auto y = std::get<double>(args[flutter::EncodableValue("y")]);

	enqueue_client_input(server, [server, view_id, touch_id, x, y] {
		auto view_it = server->surfaces.find(view_id);
		if (view_it == server->surfaces.end()) {
			return;
		}
		ZenithSurface* view = view_it->second.get();

		wlr_seat_touch_notify_down(server->seat, view->surface, current_time_milliseconds(), touch_id, x, y);
		wlr_seat_touch_notify_frame(server->seat);
	});

	result->Success();
}

void touch_motion(ZenithServer* server, const flutter::MethodCall<>& call,
                  std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	auto touch_id = std::get<int>(args[flutter::EncodableValue("touch_id")]);
	auto x = std::get<double>(args[flutter::EncodableValue("x")]);
	auto y = std::get<double>(args[flutter::EncodableValue("y")]);

	enqueue_client_input(server, [server, touch_id, x, y] {
		wlr_seat_touch_notify_motion(server->seat, current_time_milliseconds(), touch_id, x, y);
		wlr_seat_touch_notify_frame(server->seat);
	});

	result->Success();
}

void touch_up(ZenithServer* server, const flutter::MethodCall<>& call,
              std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	auto touch_id = std::get<int>(args[flutter::EncodableValue("touch_id")]);

	enqueue_client_input(server, [server, touch_id] {
		wlr_seat_touch_notify_up(server->seat, current_time_milliseconds(), touch_id);
		wlr_seat_touch_notify_frame(server->seat);
	});

	result->Success();
}

void touch_cancel(ZenithServer* server, const flutter::MethodCall<>& call,
                  std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	auto touch_id = std::get<int>(args[flutter::EncodableValue("touch_id")]);

	enqueue_client_input(server, [server, touch_id] {
		wlr_touch_point* point = wlr_seat_touch_get_point(server->seat, touch_id);
		if (point == nullptr) {
			return;
		}
		struct wlr_surface* surface = point->surface;
		if (surface == nullptr) {
			return;
		}

		zenith::wlr_seat_touch_notify_cancel(server->seat, surface);
		wlr_seat_touch_notify_frame(server->seat);
	});

	result->Success();
}

void insert_text(ZenithServer* server, const flutter::MethodCall<>& call,
                 std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();
	auto text = std::get<std::string>(args[flutter::EncodableValue("text")]);

	if (view_id == 0) {
		// Text field focused in the compositor, not an application.
		server->embedder_state->callable_queue.enqueue([server, text] {
			auto& client = server->embedder_state->text_input_client;
			if (client.has_value()) {
				client->add_text(text);
			}
		});
		result->Success();
		return;
	}

	enqueue_client_input(server, [server, view_id, text = std::move(text)] {
		auto view_it = server->surfaces.find(view_id);
		if (view_it == server->surfaces.end()) {
			return;
		}
		ZenithSurface* view = view_it->second.get();
		if (view->active_text_input != nullptr) {
			wlr_text_input_v3_send_commit_string(view->active_text_input->wlr_text_input, text.c_str());
			wlr_text_input_v3_send_done(view->active_text_input->wlr_text_input);
		} else {
			wlr_keyboard* keyboard = wlr_seat_get_keyboard(server->seat);
			if (keyboard == nullptr) {
				return;
			}

			std::optional<KeyCombination> combination = string_to_keycode(text.c_str(), keyboard->xkb_state);

			ASSERT(combination.has_value(),
			       "Character " << text << " cannot be emulated with the current keyboard layout.");

			if (combination) {
				auto mods = wlr_keyboard_modifiers{
					  .depressed = combination->modifiers,
					  .latched = 0,
					  .locked = 0,
					  .group = 0,
				};
				auto previous_mods = keyboard->modifiers;

				wlr_seat_keyboard_notify_modifiers(server->seat, &mods);
				wlr_seat_keyboard_notify_key(server->seat, current_time_milliseconds(), combination->keycode - 8,
				                             WL_KEYBOARD_KEY_STATE_PRESSED);
				wlr_seat_keyboard_notify_key(server->seat, current_time_milliseconds(), combination->keycode - 8,
				                             WL_KEYBOARD_KEY_STATE_RELEASED);
				wlr_seat_keyboard_notify_modifiers(server->seat, &previous_mods);
			}
		}
	});

	result->Success();
}

void emulate_keycode(ZenithServer* server, const flutter::MethodCall<>& call,
                     std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();
	auto keycode = std::get<int>(args[flutter::EncodableValue("keycode")]);

	if (view_id == 0) {
		// Text field focused in the compositor, not an application.
		server->embedder_state->callable_queue.enqueue([server, keycode] {
			auto& embedder_state = server->embedder_state;
			auto& client = embedder_state->text_input_client;
			if (client.has_value()) {
				switch (keycode) {
					case 14:
						client->backspace();
						break;
					case 28: {
						client->enter();
						break;
					}
					default:
						break;
				}
				embedder_state->update_text_editing_state();
			}
		});

		result->Success();
		return;
	}

	enqueue_client_input(server, [server, keycode] {
		wlr_keyboard* keyboard = wlr_seat_get_keyboard(server->seat);
		if (keyboard == nullptr) {
			return;
		}

		wlr_seat_keyboard_notify_key(server->seat, current_time_milliseconds(), keycode,
		                             WL_KEYBOARD_KEY_STATE_PRESSED);
		wlr_seat_keyboard_notify_key(server->seat, current_time_milliseconds(), keycode,
		                             WL_KEYBOARD_KEY_STATE_RELEASED);
	});

	result->Success();
}

void start_windows_maximized(ZenithServer* server, const flutter::MethodCall<>& call,
                             std::unique_ptr<flutter::MethodResult<>>&& result) {
	auto value = std::get<bool>(call.arguments()[0]);

	server->callable_queue.enqueue([server, value] {
		server->start_windows_maximized = value;
	});

	result->Success();
}

void maximized_window_size(ZenithServer* server, const flutter::MethodCall<>& call,
                           std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	auto width = std::get<int>(args[flutter::EncodableValue("width")]);
	auto height = std::get<int>(args[flutter::EncodableValue("height")]);

	ASSERT(width >= 0, "width must be >= 0");
	ASSERT(height >= 0, "height must be >= 0");

	const Size target{static_cast<uint32_t>(width), static_cast<uint32_t>(height)};
	auto id = args.find(flutter::EncodableValue("view_id"));
	std::optional<size_t> view_id;
	if (id != args.end())
		view_id = id->second.LongValue();

	server->callable_queue.enqueue([server, view_id, target] {
		if (!view_id) {
			server->max_window_size = target;
			return;
		}
		auto it = server->toplevels.find(*view_id);
		if (it != server->toplevels.end())
			it->second->maximize_target = target;
	});

	result->Success();
}

void unlock_session(ZenithServer* server, const flutter::MethodCall<>& call,
                    std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	auto password = std::get<std::string>(args[flutter::EncodableValue("password")]);

	AuthenticationResponse response = authenticate_current_user(password);

	result->Success(flutter::EncodableValue{
		  flutter::EncodableMap{
				{flutter::EncodableValue("success"), flutter::EncodableValue(response.success)},
				{flutter::EncodableValue("message"), flutter::EncodableValue(response.message)},
		  }
	});
}

void enable_display(ZenithServer* server, const flutter::MethodCall<>& call,
                    std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	auto enable = std::get<bool>(args[flutter::EncodableValue("enable")]);

	server->callable_queue.enqueue([server, enable] {
		server->output_manager->set_display_enabled(enable);
	});

	result->Success();
}

void request_monitors_snapshot(ZenithServer* server, const flutter::MethodCall<>& call,
                               std::unique_ptr<flutter::MethodResult<>>&& result) {
	(void) call;
	server->callable_queue.enqueue([server] {
		if (server->embedder_state != nullptr) {
			server->embedder_state->publish_monitor_layout();
		}
	});
	result->Success();
}

void hide_keyboard(ZenithServer* server, const flutter::MethodCall<>& call,
                   std::unique_ptr<flutter::MethodResult<>>&& result) {

	flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
	size_t view_id = args[flutter::EncodableValue("view_id")].LongValue();

	server->embedder_state->callable_queue.enqueue([=]() {
		auto& client = server->embedder_state->text_input_client;
		if (view_id == 0 && client.has_value()) {
			client->close_connection();
		}
	});

	result->Success();
}

void set_cursor_visible(ZenithServer* server, const flutter::MethodCall<>& call,
                        std::unique_ptr<flutter::MethodResult<>>&& result) {
	auto value = std::get<bool>(call.arguments()[0]);
	server->callable_queue.enqueue([server, value] {
		if (server->pointer != nullptr) {
			if (zenith_cursor_debug_enabled()) {
				wlr_log(
					WLR_INFO,
					"zenith:cursor set_cursor_visible=%d (before visible=%d forced_hidden=%d current=%s)",
					value ? 1 : 0,
					server->pointer->is_visible() ? 1 : 0,
					server->pointer->is_forced_hidden() ? 1 : 0,
					server->pointer->current_cursor_name()
				);
			}
			server->pointer->set_forced_hidden(!value);
		}
	});
	result->Success();
}

void lock_cursor(ZenithServer* server, const flutter::MethodCall<>& call,
                 std::unique_ptr<flutter::MethodResult<>>&& result) {
	auto value = std::get<bool>(call.arguments()[0]);
	server->callable_queue.enqueue([server, value] {
		if (server->pointer != nullptr) {
			server->pointer->set_manual_locked(value);
		}
	});
	result->Success();
}
