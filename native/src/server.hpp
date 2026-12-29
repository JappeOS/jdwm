#pragma once

#include <wayland-server.h>
#include <atomic>
#include <list>
#include <mutex>
#include <unordered_map>
#include <memory>
#include <thread>
#include <csignal>
#include <unordered_set>
#include "output.hpp"
#include "input/keyboard.hpp"
#include "input/system_keymap.hpp"
#include "input/client_input_gate.hpp"
#include "input/pointer.hpp"
#include "input/touch.hpp"
#include "input/text_input.hpp"
#include "surfaces/zenith_xdg_surface.hpp"
#include "surfaces/zenith_subsurface.hpp"
#include "surfaces/zenith_xdg_toplevel.hpp"
#include "surfaces/zenith_xdg_popup.hpp"
#include "surfaces/zenith_xwayland_toplevel.hpp"
#include "surfaces/zenith_toplevel.hpp"
#include "util/rethreading/callable_queue.hpp"
#include "util/offset.hpp"
#include "flutter_engine/embedder_state.hpp"
#include "zenith_toplevel_decoration.hpp"

extern "C" {
#define static
#include <wlr/backend.h>
#include <wlr/types/wlr_xdg_shell.h>
#include <wlr/types/wlr_subcompositor.h>
#include <wlr/types/wlr_output_layout.h>
#include <wlr/types/wlr_cursor.h>
#include <wlr/types/wlr_xcursor_manager.h>
#include <wlr/types/wlr_text_input_v3.h>
#include <wlr/types/wlr_xdg_decoration_v1.h>
#include <wlr/types/wlr_data_device.h>
#include <wlr/types/wlr_scene.h>
#include <wlr/types/wlr_relative_pointer_v1.h>
#include <wlr/types/wlr_pointer_constraints_v1.h>
#include <wlr/types/wlr_viewporter.h>
#include <wlr/util/box.h>
#undef static
struct wlr_xwayland;
struct wlr_xwayland_surface;
}

namespace zenith {
class ZenithOutputManager;
class OutputManagement;
class DrmLeaseManager;
class WindowMetadata;
}

struct wlr_session;

struct ZenithServer {
private:
	ZenithServer();
	void initialize();

	static ZenithServer* _instance;

public:
	static ZenithServer* instance();

	int run(const char* startup_command);
	~ZenithServer();
	void request_shutdown(int status = 0); // Wayland thread only.
	void shutdown();
	void set_client_input_enabled(bool enabled); // Wayland thread only.
	zenith::ClientInputGate client_input;
	bool is_shutting_down() const { return shutting_down.load(std::memory_order_acquire); }

	std::thread::id main_thread_id;
	std::string startup_command{};
	float display_scale = 1.0f;

	wl_display* display = nullptr;
	wlr_backend* backend = nullptr;
	wlr_session* session = nullptr; // Owned by the wlroots backend.
	wlr_renderer* renderer = nullptr;
	wlr_allocator* allocator = nullptr;
	wlr_compositor* compositor = nullptr;
	wlr_xdg_shell* xdg_shell = nullptr;
	wlr_xwayland* xwayland = nullptr;
	bool xwayland_is_ready = false;
	wlr_text_input_manager_v3* text_input_manager = nullptr;
	wlr_xdg_decoration_manager_v1* decoration_manager = nullptr;
	wlr_data_device_manager* data_device_manager = nullptr;
	wlr_relative_pointer_manager_v1* relative_pointer_manager = nullptr;
	wlr_pointer_constraints_v1* pointer_constraints = nullptr;
	wlr_viewporter* viewporter = nullptr;

	wlr_output_layout* output_layout = nullptr;
	wlr_scene* scene = nullptr;
	wlr_scene_output_layout* scene_output_layout = nullptr;
	std::vector<std::shared_ptr<ZenithOutput>> outputs = {};
	std::shared_ptr<ZenithOutput> output = {}; // We support a single output at the moment.
	std::unique_ptr<zenith::ZenithOutputManager> output_manager{};
	std::unique_ptr<zenith::OutputManagement> output_management{};
	std::unique_ptr<zenith::DrmLeaseManager> drm_lease_manager{};
	std::unique_ptr<zenith::WindowMetadata> window_metadata{};
	std::atomic<int> composition_source_height_cache{0};

	// The maximum size a window can be, which is basically the size of the screen minus the status bar and possibly
	// other decorations.
	// It's initialized with some dummy values but Flutter will notify the embedder about the available space when
	// widgets are constructed.
	Size max_window_size = {
		  .width = 0,
		  .height = 0,
	};
	bool start_windows_maximized = false;

	wl_listener new_output{};
	wl_listener new_surface{};
	wl_listener new_xdg_toplevel{};
	wl_listener new_xdg_popup{};
	wl_listener xwayland_ready{};
	wl_listener new_xwayland_surface{};
	wl_listener new_input{};
	wl_listener request_cursor{};
	wl_listener new_text_input{};
	wl_listener new_toplevel_decoration{};
	wl_listener request_set_selection{};

	std::unordered_map<size_t, std::shared_ptr<ZenithSurface>> surfaces{};
	std::unordered_map<size_t, std::shared_ptr<ZenithSubsurface>> subsurfaces{};
	std::unordered_map<size_t, std::shared_ptr<ZenithXdgSurface>> xdg_surfaces{};
	std::unordered_map<size_t, std::shared_ptr<ZenithXdgToplevel>> xdg_toplevels{};
	std::unordered_map<wlr_xwayland_surface*, std::shared_ptr<ZenithXwaylandToplevel>> xwayland_surfaces{};
	std::unordered_map<size_t, std::shared_ptr<ZenithXwaylandToplevel>> xwayland_toplevels{};
	std::unordered_map<size_t, std::shared_ptr<ZenithToplevel>> toplevels{};
	std::unordered_map<size_t, std::unique_ptr<ZenithXdgPopup>> xdg_popups{};
	std::unordered_map<size_t, std::shared_ptr<ZenithToplevelDecoration>> toplevel_decorations{};
	std::unordered_map<size_t, wlr_box> toplevel_geometries{};

	wlr_seat* seat = nullptr;
	std::unique_ptr<ZenithPointer> pointer;
	wlr_pointer_constraint_v1* active_pointer_constraint = nullptr;
	wl_listener active_pointer_constraint_destroy{};
	std::unique_ptr<SystemKeymap> system_keymap;
	std::list<std::unique_ptr<ZenithKeyboard>> keyboards{};
	std::list<std::unique_ptr<ZenithTouchDevice>> touch_devices{};
	std::unordered_set<ZenithTextInput*> text_inputs{};

	std::unique_ptr<EmbedderState> embedder_state{};

	std::unordered_map<size_t, std::shared_ptr<SurfaceBufferChain<wlr_buffer>>> surface_buffer_chains{};

	CallableQueue callable_queue{};
	std::unordered_map<PendingSurfaceCommit*, std::unique_ptr<PendingSurfaceCommit>> pending_surface_commits;

private:
	std::atomic_bool shutting_down{false};
	bool cleanup_started = false;
	int exit_status = 0;
	wl_event_source* sigint_source = nullptr;
	wl_event_source* sigterm_source = nullptr;
	wl_event_source* queue_source = nullptr;
	sigset_t previous_signal_mask{};
	bool signal_mask_saved = false;
};

bool is_main_thread();

/*
 * This event is raised by the backend when a new input device becomes available.
 */
void server_new_input(wl_listener* listener, void* data);

/*
 * This event is raised by the seat when a client provides a cursor image.
 */
void server_seat_request_cursor(wl_listener* listener, void* data);

void server_seat_request_set_selection(wl_listener* listener, void* data);

void server_update_pointer_constraint(ZenithServer* server);
void server_active_pointer_constraint_destroy(wl_listener* listener, void* data);
