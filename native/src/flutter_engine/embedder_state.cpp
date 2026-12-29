#include "embedder_state.hpp"
#include "embedder_callbacks.hpp"
#include "platform_api.hpp"
#include "standard_method_codec.h"
#include "json_message_codec.h"
#include <filesystem>
#include <thread>
#include <unistd.h>
#include <poll.h>
#include <stdexcept>
#include <cstring>
#include "util/service_notify.hpp"
#include "server.hpp"
#include "cursor_image_mapping.hpp"
#include "cursor_debug.hpp"
#include "json_method_codec.h"
#include "keyboard_helpers.hpp"
#include "time.hpp"

#include "output/zenith_output_manager.hpp"
#include "output/flutter_damage_policy.hpp"

#include <unordered_map>  // for std::unordered_map
#include <memory>         // for std::shared_ptr
#include <vector>         // if you use std::vector anywhere
#include <list>           // if you use std::list anywhere
#include <mutex>
#include <array>

using namespace flutter;

extern "C" {
#define static
#include <wlr/types/wlr_output_layout.h>
#include <wlr/util/log.h>
#undef static
}

namespace {

std::optional<uint64_t> flutter_specified_logical_key(xkb_keysym_t keysym, xkb_keycode_t scan_code) {
	// Linux evdev LEFTMETA/RIGHTMETA (keycodes 125/126, plus xkb +8 offset) are
	// the physical "Super/Windows" keys. Force these to Super to keep behavior
	// consistent across keymaps that report Meta_* vs Super_* symbols.
	if (scan_code == 133 || scan_code == 134) {
		return 0x0010000010e;
	}

	// Based on Flutter's LogicalKeyboardKey constants.
	switch (keysym) {
		case XKB_KEY_Meta_L:
		case XKB_KEY_Meta_R:
		case XKB_KEY_Super_L:
		case XKB_KEY_Super_R:
		case XKB_KEY_Hyper_L:
		case XKB_KEY_Hyper_R:
			return 0x0010000010e;
		case XKB_KEY_XF86MonBrightnessDown:
			return 0x00100000601;
		case XKB_KEY_XF86MonBrightnessUp:
			return 0x00100000602;
#ifdef XKB_KEY_XF86AudioPlayPause
		case XKB_KEY_XF86AudioPlayPause:
			return 0x00100000a05;
#endif
		case XKB_KEY_XF86AudioStop:
			return 0x00100000a07;
		case XKB_KEY_XF86AudioNext:
			return 0x00100000a08;
		case XKB_KEY_XF86AudioPrev:
			return 0x00100000a09;
		case XKB_KEY_XF86AudioLowerVolume:
			return 0x00100000a0f;
		case XKB_KEY_XF86AudioRaiseVolume:
			return 0x00100000a10;
		case XKB_KEY_XF86AudioMute:
			return 0x00100000a11;
		case XKB_KEY_XF86AudioForward:
			return 0x00100000d2c;
		case XKB_KEY_XF86AudioCycleTrack:
			return 0x00100000d2d;
		case XKB_KEY_XF86AudioPause:
			return 0x00100000d2e;
		case XKB_KEY_XF86AudioPlay:
			return 0x00100000d2f;
		case XKB_KEY_XF86AudioRecord:
			return 0x00100000d30;
		case XKB_KEY_XF86AudioRewind:
			return 0x00100000d31;
		case XKB_KEY_XF86AudioMedia:
			return 0x00100000d50;
		case XKB_KEY_XF86TopMenu:
			return 0x00100000d55;
		default:
			break;
	}

	// Preserve existing behavior for plain ASCII logical keys.
	if (keysym < 128) {
		return static_cast<uint64_t>(keysym);
	}

	return std::nullopt;
}

}

EmbedderState::EmbedderState(wlr_egl* flutter_gl_context, wlr_egl* flutter_resource_gl_context)
	  : message_dispatcher(&messenger),
	    flutter_gl_context(flutter_gl_context),
	    flutter_resource_gl_context(flutter_resource_gl_context),
	    event_loop(wl_event_loop_create()) {

	messenger.SetMessageDispatcher(&message_dispatcher);
}

void EmbedderState::run_engine() {
	if (!event_loop)
		throw std::runtime_error("could not create Flutter event loop");

	queue_source = wl_event_loop_add_fd(event_loop, callable_queue.get_fd(), WL_EVENT_READABLE,
		[](int, uint32_t, void* data) {
			static_cast<CallableQueue*>(data)->execute();
			return 0;
		}, &callable_queue);

	task_source = wl_event_loop_add_fd(event_loop, platform_task_runner.timer_fd, WL_EVENT_READABLE,
		[](int fd, uint32_t, void* data) {
			auto* state = static_cast<EmbedderState*>(data);
			uint64_t expiration_count;
			if (read(fd, &expiration_count, sizeof(expiration_count)) > 0)
				state->platform_task_runner.execute_expired_tasks();
			return 0;
		}, this);

	if (!queue_source || !task_source)
		throw std::runtime_error("could not attach Flutter event sources");

	embedder_thread = std::thread([this]() {
		while (loop_running) {
			wl_event_loop_dispatch(event_loop, -1);
		}
		thread_stopped.store(true, std::memory_order_release);
		ZenithServer::instance()->callable_queue.enqueue([] {});
	});

	callable_queue.enqueue([this] {
		if (stop_signal.requested()) return;
		try {
			configure_and_run_engine();
			platform_task_runner.set_engine(engine);
			register_platform_api();

			// Dispatch on the Wayland thread only after Flutter startup succeeds.
			// At this point the socket/backend are ready and the server event loop
			// is running, so newly launched clients can connect and be serviced.
			ZenithServer::instance()->callable_queue.enqueue([] {
				if (ZenithServer::instance()->is_shutting_down()) return;
				const int result = zenith::notify_ready();
				if (result < 0)
					wlr_log(WLR_ERROR, "Could not send readiness notification: %s", std::strerror(-result));
			});
		} catch (const std::exception& error) {
			wlr_log(WLR_ERROR, "zenith: Flutter startup failed: %s", error.what());
			ZenithServer::instance()->callable_queue.enqueue([] {
				ZenithServer::instance()->request_shutdown(1);
			});
		}
	});
}

void EmbedderState::stop_engine() {
	stop_signal.request(); // Wake a raster thread blocked in buffer acquisition.
	if (!embedder_thread.joinable())
		return;

	callable_queue.close([this] {
		key_repeater.cancel_repeat();
		if (task_source) {
			wl_event_source_remove(task_source);
			task_source = nullptr;
		}
		platform_task_runner.stop();
		if (engine) {
			// The platform queue has delivered all dispatched replies. Return
			// outstanding requests even when shutdown follows display blanking.
			for (auto baton : vsync_scheduler.drain()) {
				const auto now = FlutterEngineGetCurrentTime();
				FlutterEngineOnVsync(engine, baton, now, now + 16'666'666);
			}

			auto result = FlutterEngineShutdown(engine);
			if (result != kSuccess)
				wlr_log(WLR_ERROR, "zenith: Flutter shutdown failed: %d", result);

			engine = nullptr;
		}
		messenger.SetEngine(nullptr);
		if (aot_data) {
			FlutterEngineCollectAOTData(aot_data);
			aot_data = nullptr;
		}
		loop_running = false;
	});

	// Drain native callbacks/releases while their owners still live. Do not
	// dispatch the display loop: that could admit new client/input/frame work.
	auto& native_queue = ZenithServer::instance()->callable_queue;
	while (!thread_stopped.load(std::memory_order_acquire)) {
		native_queue.execute();
		pollfd fd{native_queue.get_fd(), POLLIN, 0};
		poll(&fd, 1, 20);
	}

	embedder_thread.join();
	raster_target.reset();
	raster_fbo = 0;
}

EmbedderState::~EmbedderState() {
	stop_engine();
	// Shutdown has joined all Flutter workers before destroying their contexts.
	if (queue_source) wl_event_source_remove(queue_source);
	if (task_source) wl_event_source_remove(task_source);
	if (event_loop) wl_event_loop_destroy(event_loop);
	wlr_egl_destroy(flutter_resource_gl_context);
	wlr_egl_destroy(flutter_gl_context);
}

void EmbedderState::configure_and_run_engine() {
	/*
	 * Configure renderer, task runners, and project args.
	 */
	FlutterRendererConfig config = {};
	config.type = kOpenGL;
	config.open_gl.struct_size = sizeof(FlutterOpenGLRendererConfig);
	config.open_gl.make_current = flutter_make_current;
	config.open_gl.clear_current = flutter_clear_current;
	config.open_gl.present_with_info = flutter_present;
	config.open_gl.fbo_callback = flutter_fbo_callback;
	config.open_gl.gl_external_texture_frame_callback = flutter_gl_external_texture_frame_callback;
	config.open_gl.make_resource_current = flutter_make_resource_current;
	config.open_gl.fbo_reset_after_present = true;
	config.open_gl.surface_transformation = flutter_surface_transformation;
	zenith::render::configure_flutter_damage(config.open_gl);
	wlr_log(WLR_INFO, "zenith: damage tracking enabled history=%zu force_full_repaint=%d raster=full_scene frame_damage=full_scene",
		zenith::render::DamageHistory::capacity, zenith::render::force_full_repaint());

	FlutterTaskRunnerDescription platform_task_runner_description{};
	platform_task_runner_description.struct_size = sizeof(FlutterTaskRunnerDescription);
	platform_task_runner_description.user_data = this;
	platform_task_runner_description.identifier = 1;
	platform_task_runner_description.runs_task_on_current_thread_callback = [](void* userdata) {
		auto* flutter_engine_state = static_cast<EmbedderState*>(userdata);
		return std::this_thread::get_id() == flutter_engine_state->embedder_thread.get_id();
	};
	platform_task_runner_description.post_task_callback = [](FlutterTask task, uint64_t target_time, void* userdata) {
		auto* flutter_engine_state = static_cast<EmbedderState*>(userdata);
		flutter_engine_state->platform_task_runner.add_task(target_time, task);
	};

	FlutterCustomTaskRunners task_runners{};
	task_runners.struct_size = sizeof(FlutterCustomTaskRunners);
	task_runners.platform_task_runner = &platform_task_runner_description;

	std::filesystem::path executable_path = std::filesystem::canonical("/proc/self/exe");
	// Normally, the observatory is started on a random port with some random auth code, but we will
	// set up a fixed URL in order to automate attaching a debugger which requires observatory's URL.
	std::array command_line_argv = {
		  executable_path.c_str(),
		  "--observatory-port=12345",
		  "--disable-service-auth-codes",
	};

	std::filesystem::path executable_directory = executable_path.parent_path();

	FlutterProjectArgs args = {};
	args.struct_size = sizeof(FlutterProjectArgs);
	std::filesystem::path assets_path = executable_directory / "data" / "flutter_assets";
	args.assets_path = assets_path.c_str();
	std::filesystem::path icu_data_path = executable_directory / "data" / "icudtl.dat";
	args.icu_data_path = icu_data_path.c_str();
	args.platform_message_callback = flutter_platform_message_callback;
	args.vsync_callback = flutter_vsync_callback;
	args.custom_task_runners = &task_runners;
	args.command_line_argc = command_line_argv.size();
	args.command_line_argv = command_line_argv.data();
	args.shutdown_dart_vm_when_done = true;

#ifndef DEBUG
	/*
	 * Profile and release modes have to run in AOT mode.
	 */
	FlutterEngineAOTDataSource data_source = {};
	data_source.type = kFlutterEngineAOTDataSourceTypeElfPath;
	std::filesystem::path elf_path = executable_directory / "lib" / "libapp.so";
	data_source.elf_path = elf_path.c_str();

	if (FlutterEngineCreateAOTData(&data_source, &aot_data) != kSuccess)
		throw std::runtime_error("could not load AOT data");

	args.aot_data = aot_data;
#endif

	int result = FlutterEngineRun(FLUTTER_ENGINE_VERSION, &config, &args, this, &engine);
	if (result != kSuccess || engine == nullptr)
		throw std::runtime_error("FlutterEngineRun failed");
}

void EmbedderState::register_platform_api() {
	messenger.SetEngine(engine);

	key_event_channel = std::make_unique<flutter::BasicMessageChannel<rapidjson::Document>>(
		  &messenger,
		  "flutter/keyevent",
		  &flutter::JsonMessageCodec::GetInstance()
	);

	auto& standard_codec = flutter::StandardMethodCodec::GetInstance();
	platform_method_channel = std::make_unique<flutter::MethodChannel<>>(
		  &messenger,
		  "platform",
		  &standard_codec
	);

	ZenithServer* server = ZenithServer::instance();
	platform_method_channel->SetMethodCallHandler(
		  [server](const flutter::MethodCall<>& call, std::unique_ptr<flutter::MethodResult<>> result) {
			  const std::string& method_name = call.method_name();
			  if (method_name == "startup_complete") {
				  startup_complete(server, call, std::move(result));
			  } else if (method_name == "set_client_input_enabled") {
				  set_client_input_enabled(server, call, std::move(result));
			  } else if (method_name == "activate_window") {
				  activate_window(server, call, std::move(result));
			  } else if (method_name == "pointer_hover") {
				  pointer_hover(server, call, std::move(result));
			  } else if (method_name == "pointer_exit") {
				  pointer_exit(server, call, std::move(result));
			  } else if (method_name == "close_window") {
				  close_window(server, call, std::move(result));
			  } else if (method_name == "set_focused_output") {
				  set_focused_output(server, call, std::move(result));
			  } else if (method_name == "set_window_resizing") {
				  set_window_resizing(server, call, std::move(result));
			  } else if (method_name == "resize_window") {
				  resize_window(server, call, std::move(result));
			  } else if (method_name == "maximize_window") {
				  maximize_window(server, call, std::move(result));
			  } else if (method_name == "unregister_view_texture") {
				  unregister_view_texture(server, call, std::move(result));
			  } else if (method_name == "mouse_button_event") {
				  mouse_button_event(server, call, std::move(result));
			  } else if (method_name == "change_window_visibility") {
				  change_window_visibility(server, call, std::move(result));
			  } else if (method_name == "touch_down") {
				  touch_down(server, call, std::move(result));
			  } else if (method_name == "touch_motion") {
				  touch_motion(server, call, std::move(result));
			  } else if (method_name == "touch_up") {
				  touch_up(server, call, std::move(result));
			  } else if (method_name == "touch_cancel") {
				  touch_cancel(server, call, std::move(result));
			  } else if (method_name == "insert_text") {
				  insert_text(server, call, std::move(result));
			  } else if (method_name == "emulate_keycode") {
				  emulate_keycode(server, call, std::move(result));
			  } else if (method_name == "start_windows_maximized") {
				  start_windows_maximized(server, call, std::move(result));
			  } else if (method_name == "maximized_window_size") {
				  maximized_window_size(server, call, std::move(result));
			  } else if (method_name == "unlock_session") {
				  unlock_session(server, call, std::move(result));
			  } else if (method_name == "enable_display") {
				  enable_display(server, call, std::move(result));
			  } else if (method_name == "request_monitors_snapshot") {
				  request_monitors_snapshot(server, call, std::move(result));
			  } else if (method_name == "hide_keyboard") {
				  hide_keyboard(server, call, std::move(result));
			  } else if (method_name == "set_cursor_visible") {
				  set_cursor_visible(server, call, std::move(result));
			  } else if (method_name == "lock_cursor") {
				  lock_cursor(server, call, std::move(result));
			  } else {
				  result->Error("method_does_not_exist", "Method " + method_name + " does not exist");
			  }
		  }
	);

	// https://api.flutter.dev/flutter/services/SystemChannels/mouseCursor-constant.html
	mouse_cursor_method_channel = std::make_unique<flutter::MethodChannel<>>(
		  &messenger,
		  "flutter/mousecursor",
		  &standard_codec
	);

	server = ZenithServer::instance();
	mouse_cursor_method_channel->SetMethodCallHandler(
		  [server](const flutter::MethodCall<>& call, std::unique_ptr<flutter::MethodResult<>> result) {
			  const std::string& method_name = call.method_name();
			  if (method_name == "activateSystemCursor") {
				  flutter::EncodableMap args = std::get<flutter::EncodableMap>(call.arguments()[0]);
				  [[maybe_unused]] auto device = std::get<int32_t>(args[flutter::EncodableValue("device")]);
				  auto kind = std::get<std::string>(args[flutter::EncodableValue("kind")]);

				  server->callable_queue.enqueue([server, kind] {
					  if (server->pointer != nullptr) {
						  auto iter = g_cursor_image_mapping.find(kind);
						  const char* cursor = "left_ptr";
						  if (iter != g_cursor_image_mapping.end()) {
							  cursor = iter->second;
						  }
						  if (zenith_cursor_debug_enabled()) {
							  wlr_log(
								  WLR_INFO,
								  "zenith:cursor activateSystemCursor kind=%s mapped=%s visible=%d forced_hidden=%d",
								  kind.c_str(),
								  cursor,
								  server->pointer->is_visible() ? 1 : 0,
								  server->pointer->is_forced_hidden() ? 1 : 0
							  );
						  }
						  server->pointer->set_cursor_name(cursor);
					  }
				  });
				  result->Success();
			  } else {
				  result->Error("method_does_not_exist", "Method " + method_name + " does not exist");
			  }
		  }
	);

	text_input_method_channel = std::make_unique<flutter::MethodChannel<rapidjson::Document>>(
		  &messenger,
		  "flutter/textinput",
		  &JsonMethodCodec::GetInstance()
	);
	text_input_method_channel->SetMethodCallHandler(
		  [this](const flutter::MethodCall<rapidjson::Document>& call,
		         std::unique_ptr<flutter::MethodResult<rapidjson::Document>> result) {
			  const std::string& method_name = call.method_name();

			  if (method_name == "TextInput.setClient") {
				  auto array = call.arguments()->GetArray();
				  int64_t transaction = array[0].GetInt64();

				  auto config = array[1].GetObject();
				  std::string input_action = {config["inputAction"].GetString(),
				                              config["inputAction"].GetStringLength()};

				  text_input_client.emplace(*text_input_method_channel, transaction, input_action);

			  } else if (method_name == "TextInput.setEditingState") {
				  auto object = call.arguments()->GetObject();

				  std::string text = {object["text"].GetString(), object["text"].GetStringLength()};
				  flutter::TextRange composing_range(
					    object["composingBase"].GetInt64(),
					    object["composingExtent"].GetInt64()
				  );
				  flutter::TextRange selection(
					    object["selectionBase"].GetInt64(),
					    object["selectionExtent"].GetInt64()
				  );
				  text_input_client->set_editing_state(text, composing_range, selection);

			  } else if (method_name == "TextInput.clearClient") {
				  text_input_client = std::nullopt;

			  } else if (method_name == "TextInput.show") {
				  send_text_input_event(0, TextInputEventType::enable);

			  } else if (method_name == "TextInput.hide") {
				  send_text_input_event(0, TextInputEventType::disable);
			  }

			  result->Success();
		  }
	);
}

void EmbedderState::send_window_metrics(FlutterWindowMetricsEvent metrics) {
	callable_queue.enqueue([this, metrics] {
		FlutterEngineSendWindowMetricsEvent(engine, &metrics);
	});
}

void
EmbedderState::on_vsync(intptr_t baton, uint64_t frame_start_time_nanos, uint64_t frame_target_time_nanos) {
	callable_queue.enqueue([=] {
		FlutterEngineOnVsync(engine, baton, frame_start_time_nanos, frame_target_time_nanos);
	});
}

void EmbedderState::send_pointer_event(FlutterPointerEvent pointer_event) {
	callable_queue.enqueue([=] {
		FlutterEngineSendPointerEvent(engine, &pointer_event, 1);
	});
}

void EmbedderState::send_key_event(const KeyboardKeyEventMessage& message) {
	const auto input_token = ZenithServer::instance()->client_input.token();
	callable_queue.enqueue([=] {
		rapidjson::Document json;
		json.SetObject();
		json.AddMember("keymap", "linux", json.GetAllocator());
		// Even thought Flutter only understands GTK keycodes, these are essentially the same as
		// xkbcommon keycodes.
		// https://gitlab.gnome.org/GNOME/gtk/-/blob/gtk-3-24/gdk/wayland/gdkkeys-wayland.c#L179
		json.AddMember("toolkit", "gtk", json.GetAllocator());
		json.AddMember("scanCode", message.scan_code, json.GetAllocator());
		json.AddMember("keyCode", message.keysym, json.GetAllocator());
		if (auto logical_key = flutter_specified_logical_key(message.keysym, message.scan_code); logical_key.has_value()) {
			json.AddMember("specifiedLogicalKey", *logical_key, json.GetAllocator());
		}
		json.AddMember("modifiers", message.modifiers, json.GetAllocator());
		// Normally I would also set `unicodeScalarValues`, but I don't anticipate using this feature.
		// https://github.com/flutter/flutter/blob/b8f7f1f986/packages/flutter/lib/src/services/raw_keyboard_linux.dart#L55

		switch (message.state) {
			case KeyboardKeyState::press: {
				json.AddMember("type", "keydown", json.GetAllocator());
				key_repeater.schedule_repeat(message);
				break;
			}
			case KeyboardKeyState::repeat: {
				// Multiple keydown events means repeated key.
				json.AddMember("type", "keydown", json.GetAllocator());
				break;
			}
			case KeyboardKeyState::release: {
				json.AddMember("type", "keyup", json.GetAllocator());
				key_repeater.cancel_repeat();
				break;
			}
		}

		key_event_channel->Send(json, [this, message, input_token](const uint8_t* reply, size_t reply_size) {
			bool handled = false;
			if (reply != nullptr && reply_size > 0) {
				auto obj = flutter::JsonMessageCodec::GetInstance().DecodeMessage(reply, reply_size);
				if (obj != nullptr && obj->IsObject()) {
					auto handled_it = obj->GetObject().FindMember("handled");
					if (handled_it != obj->GetObject().MemberEnd() && handled_it->value.IsBool()) {
						handled = handled_it->value.GetBool();
					}
				}
			}
			if (handled) {
				return;
			}

			if (!text_input_client.has_value() && message.state != KeyboardKeyState::repeat) {
				ZenithServer::instance()->callable_queue.enqueue([message, input_token] {
					if (!ZenithServer::instance()->client_input.allows(input_token)) return;
					uint32_t wlr_state = message.state == KeyboardKeyState::press ? WL_KEYBOARD_KEY_STATE_PRESSED
					                                                              : WL_KEYBOARD_KEY_STATE_RELEASED;

					wlr_seat_keyboard_notify_key(ZenithServer::instance()->seat, current_time_milliseconds(),
					                             message.keycode,
					                             wlr_state);
				});
				return;
			}

			if (!text_input_client.has_value() || message.state == KeyboardKeyState::release) {
				return;
			}

			switch (message.keysym) {
				case XKB_KEY_Return:
				case XKB_KEY_KP_Enter: {
					text_input_client->enter();
					break;
				}
				default: {
					static char buffer[64];
					size_t bytes_written = xkb_keysym_to_utf8(message.keysym, buffer, sizeof(buffer));
					if (bytes_written != 0) {
						text_input_client->add_text(buffer);
					}
				}
			}
		});
	});
}

void EmbedderState::register_external_texture(int64_t id) {
	callable_queue.enqueue([=] {
		auto result = FlutterEngineRegisterExternalTexture(engine, id);
		if (result != kSuccess) {
			wlr_log(WLR_ERROR, "zenith: registering texture %lld failed (%d)", (long long) id, result);
		}
	});
}

void EmbedderState::notify_surface_destroyed(int64_t id, bool textured) {
	callable_queue.enqueue([this, id, textured] {
		platform_method_channel->InvokeMethod(textured ? "texture_destroyed" : "surface_destroyed", std::make_unique<EncodableValue>(id));
	});
}

void EmbedderState::mark_external_texture_frame_available(int64_t id) {
	callable_queue.enqueue([=] {
		auto result = FlutterEngineMarkExternalTextureFrameAvailable(engine, id);
		if (result != kSuccess) {
			wlr_log(WLR_ERROR, "zenith: notifying texture %lld failed (%d)", (long long) id, result);
		}
	});
}

void EmbedderState::schedule_frame() {
	callable_queue.enqueue([this] {
		auto result = FlutterEngineScheduleFrame(engine);
		if (result != kSuccess) {
			wlr_log(WLR_ERROR, "zenith: scheduling cached frame failed (%d)", result);
		}
	});
}

VsyncDispatch EmbedderState::poll_vsync(uint64_t now_ns,
										uint64_t interval_ns,
										SwapChain<wlr_gles2_buffer>& chain,
                                        uint64_t phase,
										uint64_t lead) {
	return vsync_scheduler.poll(now_ns, interval_ns, [&chain] { return chain.can_schedule_frame(); }, phase, lead);
}

void EmbedderState::set_baton(intptr_t p_baton) {
	vsync_scheduler.request(p_baton);
}

FlutterEngine EmbedderState::get_engine() const {
	return engine;
}

// Read live constraints on the Wayland thread, including when a delayed
// buffer fence completes after a newer size-hint change.
static bool toplevel_allows_resize(size_t view_id) {
	const auto& views = ZenithServer::instance()->toplevels;
	const auto it = views.find(view_id);
	return it == views.end() || it->second->allow_resize();
}

void EmbedderState::commit_surface(const SurfaceCommitMessage& message) {
	const bool allow_resize = !message.xdg_surface || message.xdg_surface->role != WLR_XDG_SURFACE_ROLE_TOPLEVEL ||
	                          toplevel_allows_resize(message.view_id);
	callable_queue.enqueue([=] {
		EncodableList subsurfaces_below{};
		for (const SubsurfaceParentState& state: message.subsurfaces_below) {
			subsurfaces_below.emplace_back(EncodableMap{
				  {EncodableValue("id"), EncodableValue(state.id)},
				  {EncodableValue("x"),  EncodableValue(state.x)},
				  {EncodableValue("y"),  EncodableValue(state.y)},
			});
		}
		EncodableList subsurfaces_above{};
		for (const SubsurfaceParentState& state: message.subsurfaces_above) {
			subsurfaces_above.emplace_back(EncodableMap{
				  {EncodableValue("id"), EncodableValue(state.id)},
				  {EncodableValue("x"),  EncodableValue(state.x)},
				  {EncodableValue("y"),  EncodableValue(state.y)},
			});
		}

		const auto& region = message.surface.opaque_rects;
		const auto largest = region.empty() ? pixman_box32_t{} : region.front();
		std::vector<int32_t> opaque_rects;
		opaque_rects.reserve(region.size() * 4);
		for (const auto& rect: region) {
			opaque_rects.insert(opaque_rects.end(), {rect.x1, rect.y1, rect.x2, rect.y2});
		}

		auto map = EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) message.view_id)},
			  {EncodableValue("surface"), EncodableValue(EncodableMap{
					{EncodableValue("role"),              EncodableValue((int64_t) message.surface.role)},
					{EncodableValue("textureId"),         EncodableValue(message.surface.texture_id)},
					{EncodableValue("x"),                 EncodableValue(message.surface.x)},
					{EncodableValue("y"),                 EncodableValue(message.surface.y)},
					{EncodableValue("width"),             EncodableValue(message.surface.width)},
					{EncodableValue("height"),            EncodableValue(message.surface.height)},
					{EncodableValue("scale"),             EncodableValue(message.surface.scale)},
					{EncodableValue("opaque_rects"),      EncodableValue(std::move(opaque_rects))},
					{EncodableValue("opaque_rect"),       EncodableValue(EncodableList{
						EncodableValue(largest.x1),
						EncodableValue(largest.y1),
						EncodableValue(largest.x2),
						EncodableValue(largest.y2),
					})},
					{EncodableValue("source_box"),        EncodableValue(EncodableMap{
						  {EncodableValue("x"),             EncodableValue(message.surface.source_box.x)},
						  {EncodableValue("y"),             EncodableValue(message.surface.source_box.y)},
						  {EncodableValue("width"),         EncodableValue(message.surface.source_box.width)},
						  {EncodableValue("height"),        EncodableValue(message.surface.source_box.height)},
						  {EncodableValue("buffer_width"),  EncodableValue((int64_t) message.surface.source_box.buffer_width)},
						  {EncodableValue("buffer_height"), EncodableValue((int64_t) message.surface.source_box.buffer_height)},
					})},
					{EncodableValue("subsurfaces_below"), EncodableValue(std::move(subsurfaces_below))},
					{EncodableValue("subsurfaces_above"), EncodableValue(std::move(subsurfaces_above))},
					{EncodableValue("input_region"),      EncodableValue(EncodableMap{
						  {EncodableValue("x1"), EncodableValue((int64_t) message.surface.input_region.x1)},
						  {EncodableValue("y1"), EncodableValue((int64_t) message.surface.input_region.y1)},
						  {EncodableValue("x2"), EncodableValue((int64_t) message.surface.input_region.x2)},
						  {EncodableValue("y2"), EncodableValue((int64_t) message.surface.input_region.y2)},
					})},
			  })},
		};
		if (message.xdg_surface.has_value()) {
			map.insert({EncodableValue("has_xdg_surface"), EncodableValue(true)});
			map.insert({EncodableValue("xdg_surface"), EncodableValue(EncodableMap{
				  {EncodableValue("role"),   EncodableValue((int64_t) message.xdg_surface->role)},
				  {EncodableValue("x"),      EncodableValue(message.xdg_surface->x)},
				  {EncodableValue("y"),      EncodableValue(message.xdg_surface->y)},
				  {EncodableValue("width"),  EncodableValue(message.xdg_surface->width)},
				  {EncodableValue("height"), EncodableValue(message.xdg_surface->height)},
			})});
		} else {
			map.insert({EncodableValue("has_xdg_surface"), EncodableValue(false)});
		}

		if (message.xdg_popup.has_value()) {
			map.insert({EncodableValue("has_xdg_popup"), EncodableValue(true)});
			map.insert({EncodableValue("xdg_popup"), EncodableValue(EncodableMap{
				  {EncodableValue("parent_id"), EncodableValue(message.xdg_popup->parent_id)},
				  {EncodableValue("x"),         EncodableValue(message.xdg_popup->x)},
				  {EncodableValue("y"),         EncodableValue(message.xdg_popup->y)},
				  {EncodableValue("width"),     EncodableValue(message.xdg_popup->width)},
				  {EncodableValue("height"),    EncodableValue(message.xdg_popup->height)},
			})});
		} else {
			map.insert({EncodableValue("has_xdg_popup"), EncodableValue(false)});
		}

		if (message.toplevel_decoration.has_value()) {
			map.insert({EncodableValue("has_toplevel_decoration"), EncodableValue(true)});
			map.insert({EncodableValue("toplevel_decoration"), EncodableValue((int64_t) *message.toplevel_decoration)});
		} else {
			map.insert({EncodableValue("has_toplevel_decoration"), EncodableValue(false)});
		}

		if (message.toplevel_title.has_value()) {
			map.insert({EncodableValue("has_toplevel_title"), EncodableValue(true)});
			map.insert({EncodableValue("toplevel_title"), EncodableValue(*message.toplevel_title)});
		} else {
			map.insert({EncodableValue("has_toplevel_title"), EncodableValue(false)});
		}

		if (message.toplevel_app_id.has_value()) {
			map.insert({EncodableValue("has_toplevel_app_id"), EncodableValue(true)});
			map.insert({EncodableValue("toplevel_app_id"), EncodableValue(*message.toplevel_app_id)});
		} else {
			map.insert({EncodableValue("has_toplevel_app_id"), EncodableValue(false)});
		}

		auto value = std::make_unique<EncodableValue>(map);
		platform_method_channel->InvokeMethod("commit_surface", std::move(value));

		if (message.xdg_surface.has_value() &&
		    message.xdg_surface->role == WLR_XDG_SURFACE_ROLE_TOPLEVEL) {
			auto generic_map = EncodableMap{
				  {EncodableValue("view_id"), EncodableValue((int64_t) message.view_id)},
				  {EncodableValue("protocol"), EncodableValue("xdg")},
				  {EncodableValue("allow_resize"), EncodableValue(allow_resize)},
				  {EncodableValue("x"), EncodableValue(message.xdg_surface->x)},
				  {EncodableValue("y"), EncodableValue(message.xdg_surface->y)},
				  {EncodableValue("width"), EncodableValue(message.xdg_surface->width)},
				  {EncodableValue("height"), EncodableValue(message.xdg_surface->height)},
			};
			if (message.toplevel_decoration.has_value()) {
				generic_map.insert({EncodableValue("has_decoration"), EncodableValue(true)});
				generic_map.insert({EncodableValue("decoration"), EncodableValue((int64_t) *message.toplevel_decoration)});
			} else {
				generic_map.insert({EncodableValue("has_decoration"), EncodableValue(false)});
			}
			if (message.toplevel_title.has_value()) {
				generic_map.insert({EncodableValue("has_title"), EncodableValue(true)});
				generic_map.insert({EncodableValue("title"), EncodableValue(*message.toplevel_title)});
			} else {
				generic_map.insert({EncodableValue("has_title"), EncodableValue(false)});
			}
			if (message.toplevel_app_id.has_value()) {
				generic_map.insert({EncodableValue("has_app_id"), EncodableValue(true)});
				generic_map.insert({EncodableValue("app_id"), EncodableValue(*message.toplevel_app_id)});
			} else {
				generic_map.insert({EncodableValue("has_app_id"), EncodableValue(false)});
			}
			auto generic_value = std::make_unique<EncodableValue>(std::move(generic_map));
			platform_method_channel->InvokeMethod("commit_toplevel_surface", std::move(generic_value));
		}
	});
}

void EmbedderState::map_xdg_surface(size_t view_id, int role) {
	const bool allow_resize = role != WLR_XDG_SURFACE_ROLE_TOPLEVEL || toplevel_allows_resize(view_id);
	callable_queue.enqueue([=] {
		auto value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("role"),    EncodableValue((int64_t) role)},
			  {EncodableValue("allow_resize"), EncodableValue(allow_resize)},
		});
		platform_method_channel->InvokeMethod("map_xdg_surface", std::move(value));
		if (role == WLR_XDG_SURFACE_ROLE_TOPLEVEL) {
			auto generic_value = std::make_unique<EncodableValue>(EncodableMap{
				  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
				  {EncodableValue("protocol"), EncodableValue("xdg")},
				  {EncodableValue("allow_resize"), EncodableValue(allow_resize)},
			});
			platform_method_channel->InvokeMethod("map_toplevel_surface", std::move(generic_value));
		}
	});
}

void EmbedderState::unmap_xdg_surface(size_t view_id, int role) {
	callable_queue.enqueue([=] {
		auto value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("role"), EncodableValue(role)},
		});
		platform_method_channel->InvokeMethod("unmap_xdg_surface", std::move(value));
		if (role == WLR_XDG_SURFACE_ROLE_TOPLEVEL) {
			auto generic_value = std::make_unique<EncodableValue>(EncodableMap{
				  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
				  {EncodableValue("protocol"), EncodableValue("xdg")},
			});
			platform_method_channel->InvokeMethod("unmap_toplevel_surface", std::move(generic_value));
		}
	});
}

void EmbedderState::map_toplevel_surface(size_t view_id, const std::string& protocol) {
	const bool allow_resize = toplevel_allows_resize(view_id);
	callable_queue.enqueue([=] {
		auto generic_value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("protocol"), EncodableValue(protocol)},
			  {EncodableValue("allow_resize"), EncodableValue(allow_resize)},
		});
		platform_method_channel->InvokeMethod("map_toplevel_surface", std::move(generic_value));
	});
}

void EmbedderState::unmap_toplevel_surface(size_t view_id, const std::string& protocol) {
	callable_queue.enqueue([=] {
		auto generic_value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("protocol"), EncodableValue(protocol)},
		});
		platform_method_channel->InvokeMethod("unmap_toplevel_surface", std::move(generic_value));
	});
}

void EmbedderState::commit_toplevel_surface(size_t view_id,
                                            const std::string& protocol,
                                            int x,
                                            int y,
                                            int width,
                                            int height,
                                            std::optional<ToplevelDecoration> decoration,
                                            std::optional<std::string> title,
                                            std::optional<std::string> app_id) {
	const bool allow_resize = toplevel_allows_resize(view_id);
	callable_queue.enqueue([=] {
		auto generic_map = EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("protocol"), EncodableValue(protocol)},
			  {EncodableValue("allow_resize"), EncodableValue(allow_resize)},
			  {EncodableValue("x"), EncodableValue((int64_t) x)},
			  {EncodableValue("y"), EncodableValue((int64_t) y)},
			  {EncodableValue("width"), EncodableValue((int64_t) width)},
			  {EncodableValue("height"), EncodableValue((int64_t) height)},
		};
		if (decoration.has_value()) {
			generic_map.insert({EncodableValue("has_decoration"), EncodableValue(true)});
			generic_map.insert({EncodableValue("decoration"), EncodableValue((int64_t) *decoration)});
		} else {
			generic_map.insert({EncodableValue("has_decoration"), EncodableValue(false)});
		}
		if (title.has_value()) {
			generic_map.insert({EncodableValue("has_title"), EncodableValue(true)});
			generic_map.insert({EncodableValue("title"), EncodableValue(*title)});
		} else {
			generic_map.insert({EncodableValue("has_title"), EncodableValue(false)});
		}
		if (app_id.has_value()) {
			generic_map.insert({EncodableValue("has_app_id"), EncodableValue(true)});
			generic_map.insert({EncodableValue("app_id"), EncodableValue(*app_id)});
		} else {
			generic_map.insert({EncodableValue("has_app_id"), EncodableValue(false)});
		}
		auto generic_value = std::make_unique<EncodableValue>(std::move(generic_map));
		platform_method_channel->InvokeMethod("commit_toplevel_surface", std::move(generic_value));
	});
}

void EmbedderState::map_subsurface(size_t view_id) {
	callable_queue.enqueue([=] {
		auto value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
		});
		platform_method_channel->InvokeMethod("map_subsurface", std::move(value));
	});
}

void EmbedderState::unmap_subsurface(size_t view_id) {
	callable_queue.enqueue([=] {
		auto value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
		});
		platform_method_channel->InvokeMethod("unmap_subsurface", std::move(value));
	});
}

void EmbedderState::send_text_input_event(size_t view_id, TextInputEventType event) {
	callable_queue.enqueue([=] {
		const char* type;
		switch (event) {
			case TextInputEventType::enable:
				type = "enable";
				break;
			case TextInputEventType::disable:
				type = "disable";
				break;
			case TextInputEventType::commit:
				type = "commit";
				break;
		}
		auto value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("type"),    EncodableValue(type)},
		});
		platform_method_channel->InvokeMethod("send_text_input_event", std::move(value));
	});
}

void EmbedderState::interactive_move(size_t view_id) {
	callable_queue.enqueue([=] {
		auto value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
		});
		platform_method_channel->InvokeMethod("interactive_move", std::move(value));
	});
}

void EmbedderState::interactive_resize(size_t view_id, xdg_toplevel_resize_edge edge) {
	callable_queue.enqueue([=] {
		auto value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("edge"),    EncodableValue((int64_t) edge)},
		});
		platform_method_channel->InvokeMethod("interactive_resize", std::move(value));
	});
}

void EmbedderState::set_window_title(size_t view_id, const std::string& title, const std::string& protocol) {
	callable_queue.enqueue([=] {
		if (protocol == "xdg") {
			auto value = std::make_unique<EncodableValue>(EncodableMap{
				  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
				  {EncodableValue("title"),   EncodableValue(title)},
			});
			platform_method_channel->InvokeMethod("set_title", std::move(value));
		}
		auto generic_value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("protocol"), EncodableValue(protocol)},
			  {EncodableValue("title"),   EncodableValue(title)},
		});
		platform_method_channel->InvokeMethod("set_toplevel_title", std::move(generic_value));
	});
}

void EmbedderState::set_app_id(size_t view_id, const std::string& app_id, const std::string& protocol) {
	callable_queue.enqueue([=] {
		if (protocol == "xdg") {
			auto value = std::make_unique<EncodableValue>(EncodableMap{
				  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
				  {EncodableValue("app_id"),  EncodableValue(app_id)},
			});
			platform_method_channel->InvokeMethod("set_app_id", std::move(value));
		}
		auto generic_value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"), EncodableValue((int64_t) view_id)},
			  {EncodableValue("protocol"), EncodableValue(protocol)},
			  {EncodableValue("app_id"),  EncodableValue(app_id)},
		});
		platform_method_channel->InvokeMethod("set_toplevel_app_id", std::move(generic_value));
	});
}

void EmbedderState::set_window_state(size_t view_id, bool maximized, bool visible, const std::string& protocol) {
	auto* server = ZenithServer::instance();
	auto it = server->toplevels.find(view_id);
	const bool fullscreen = it != server->toplevels.end() && it->second->fullscreen();
	callable_queue.enqueue([=] {
		if (protocol == "xdg") {
			auto value = std::make_unique<EncodableValue>(EncodableMap{
				  {EncodableValue("view_id"),    EncodableValue((int64_t) view_id)},
				  {EncodableValue("maximized"),  EncodableValue(maximized)},
				  {EncodableValue("fullscreen"), EncodableValue(fullscreen)},
				  {EncodableValue("visible"),    EncodableValue(visible)},
			});
			platform_method_channel->InvokeMethod("set_window_state", std::move(value));
		}
		auto generic_value = std::make_unique<EncodableValue>(EncodableMap{
			  {EncodableValue("view_id"),    EncodableValue((int64_t) view_id)},
			  {EncodableValue("protocol"),   EncodableValue(protocol)},
			  {EncodableValue("maximized"),  EncodableValue(maximized)},
			  {EncodableValue("fullscreen"), EncodableValue(fullscreen)},
			  {EncodableValue("visible"),    EncodableValue(visible)},
		});
		platform_method_channel->InvokeMethod("set_toplevel_state", std::move(generic_value));
	});
}

void EmbedderState::publish_monitor_layout() {
	// Snapshot on the Wayland thread: no live output pointers cross threads.
	auto* server = ZenithServer::instance();
	const auto outputs = server->output_manager->configuration();
	zenith::DesktopGeometry geometry;
	zenith::configuration_geometry(outputs, server->display_scale, INT32_MAX, geometry);
	EncodableList monitors;
	wlr_output* primary = server->output ? server->output->wlr_output : nullptr;
	if (!primary) for (const auto& head : outputs) if (head.enabled) { primary = head.output; break; }
	for (const auto& head : outputs) {
		if (!head.enabled) continue;
		const int width = int((head.transform & 1 ? head.height : head.width) / head.scale);
		const int height = int((head.transform & 1 ? head.width : head.height) / head.scale);
		monitors.emplace_back(EncodableMap{
			{EncodableValue("id"), EncodableValue(std::string(head.output->name))},
			{EncodableValue("x"), EncodableValue(int64_t(head.x) - geometry.x)},
			{EncodableValue("y"), EncodableValue(int64_t(head.y) - geometry.y)},
			{EncodableValue("width"), EncodableValue(int64_t(width))},
			{EncodableValue("height"), EncodableValue(int64_t(height))},
			{EncodableValue("is_primary"), EncodableValue(head.output == primary)},
		});
	}
	callable_queue.enqueue([this, monitors = std::move(monitors)] {
		if (platform_method_channel) platform_method_channel->InvokeMethod(
			"set_monitors", std::make_unique<EncodableValue>(monitors));
	});
}

void EmbedderState::update_text_editing_state() {
	callable_queue.enqueue([=] {
		assert(text_input_client.has_value());
		text_input_client->update_editing_state();
	});
}

void EmbedderState::deliver_window_metadata(std::unique_ptr<EncodableValue> value) {
	platform_method_channel->InvokeMethod("set_window_metadata", std::move(value));
}
