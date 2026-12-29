#include "opaque_region.hpp"
#include "surface_commit_policy.hpp"
#include "output/frame_timing_trace.hpp"
#include <sys/ioctl.h>
#include <xf86drm.h>
#include <unistd.h>
#include <fcntl.h>
#include "zenith_surface.hpp"
#include "server.hpp"
#include "output/zenith_output_manager.hpp"
#include "util/wlr/xdg_surface_get_visible_bounds.hpp"
#include "util/wlr/scoped_wlr_buffer.hpp"
#include "util/egl/egl_extensions.hpp"
#include "util/egl/native_fence.hpp"
#include "util/egl/gl_context_lock.hpp"
#include "util/duplicate_fd.hpp"
#include "util/fence_diagnostics.hpp"
#include <EGL/eglext.h>

extern "C" {
#include "dma-buf.h"

#define static
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_xdg_shell.h>
#include <wlr/types/wlr_subcompositor.h>
#include <wlr/render/gles2.h>
#include <wlr/render/wlr_texture.h>
#include <wlr/util/log.h>
#define class wlroots_xwayland_class
#include <wlr/xwayland/xwayland.h>
#undef class
#undef static
// Private wlroots headers
#include <render/egl.h>
}

static size_t next_view_id = 1;

ZenithSurface::ZenithSurface(wlr_surface* surface) : surface{surface}, id{next_view_id++} {
	commit.notify = zenith_surface_commit;
	wl_signal_add(&surface->events.commit, &commit);

	new_subsurface.notify = zenith_subsurface_create;
	wl_signal_add(&surface->events.new_subsurface, &new_subsurface);

	// wlroots sends unmap for each surface, including child subsurfaces.
	unmap.notify = [](wl_listener* listener, void*) {
		ZenithSurface* view = wl_container_of(listener, view, unmap);
		auto* seat = ZenithServer::instance()->seat;
		if (seat && seat->pointer_state.focused_surface == view->surface)
			wlr_seat_pointer_notify_clear_focus(seat);
	};
	wl_signal_add(&surface->events.unmap, &unmap);

	destroy.notify = zenith_surface_destroy;
	wl_signal_add(&surface->events.destroy, &destroy);
}

void zenith_surface_create(wl_listener* listener, void* data) {
	ZenithServer* server = wl_container_of(listener, server, new_surface);
	auto* surface = static_cast<wlr_surface*>(data);
	auto* zenith_surface = new ZenithSurface(surface);
	surface->data = zenith_surface;
	server->surfaces.insert(std::make_pair(zenith_surface->id, zenith_surface));
}

int extract_sync_fd_from_dma_buf(wlr_buffer* buffer, const wlr_dmabuf_attributes& dmabuf_attributes);

int dup_dmabuf_wait_fd(const wlr_dmabuf_attributes& dmabuf_attributes);

int extract_fd_from_native_fence(EGLSyncKHR* sync_out);

void commit_surface(SurfaceCommitMessage* commit_message);

void schedule_buffer_commit_on_fd(int fd, std::unique_ptr<SurfaceCommitMessage> commit_message);

void zenith_surface_commit(wl_listener* listener, void* data) {
	ZenithSurface* zenith_surface = wl_container_of(listener, zenith_surface, commit);
	wlr_surface* surface = zenith_surface->surface;

	// In wlroots 0.19, commits can happen without a buffer (e.g. initial_commit).
	if (surface->buffer == nullptr) {
		return;
	}

	wlr_buffer* buffer = &surface->buffer->base;
	auto* server = ZenithServer::instance();

	auto commit_message = std::make_unique<SurfaceCommitMessage>();
	commit_message->view_id = zenith_surface->id;
	commit_message->texture_changed = surface_commit_updates_texture(surface->current.committed);
	commit_message->frame_callback_pending = !wl_list_empty(&surface->current.frame_callback_list);

	SurfaceRole role;
	if (wlr_xdg_surface_try_from_wlr_surface(surface) != nullptr) {
		role = SurfaceRole::XDG_SURFACE;
	} else if (wlr_subsurface_try_from_wlr_surface(surface) != nullptr) {
		role = SurfaceRole::SUBSURFACE;
	} else {
		role = SurfaceRole::NONE;
	}

	wlr_fbox source_box = {};
	wlr_surface_get_buffer_source_box(surface, &source_box);

	commit_message->surface = {
		  .role = role,
		  .texture_id = (int) zenith_surface->id,
		  .x = surface->current.dx,
		  .y = surface->current.dy,
		  .width = surface->current.width,
		  .height = surface->current.height,
		  .scale = surface->current.scale,
		  .source_box = {
				.x = source_box.x,
				.y = source_box.y,
				.width = source_box.width,
				.height = source_box.height,
				.buffer_width = surface->current.buffer_width,
				.buffer_height = surface->current.buffer_height,
		  },
		  .input_region = surface->input_region.extents,
		  .opaque_rects = surface_opaque_rects(&surface->opaque_region),
	};

	// Xwayland may expose transformed/non-local input regions for some X11 apps.
	// Keep hit-testing aligned with the visible texture by using full local bounds.
	auto* xwayland_surface = wlr_xwayland_surface_try_from_wlr_surface(surface);
	if (xwayland_surface != nullptr && !xwayland_surface->override_redirect) {
		commit_message->surface.input_region = {
			  .x1 = 0,
			  .y1 = 0,
			  .x2 = surface->current.width,
			  .y2 = surface->current.height,
		};
	}

	std::vector<SubsurfaceParentState> below{};
	std::vector<SubsurfaceParentState> above{};

	struct wlr_subsurface* subsurface;
	wl_list_for_each(subsurface, &surface->current.subsurfaces_below, current.link) {
		auto* subsurface_surface = static_cast<ZenithSurface*>(subsurface->surface->data);
		SubsurfaceParentState state = {
			  .id = (int64_t) subsurface_surface->id,
			  .x = subsurface->current.x,
			  .y = subsurface->current.y,
		};
		below.push_back(state);
	}
	wl_list_for_each(subsurface, &surface->current.subsurfaces_above, current.link) {
		auto* subsurface_surface = static_cast<ZenithSurface*>(subsurface->surface->data);
		SubsurfaceParentState state = {
			  .id = (int64_t) subsurface_surface->id,
			  .x = subsurface->current.x,
			  .y = subsurface->current.y,
		};
		above.push_back(state);
	}

	commit_message->subsurfaces_below = std::move(below);
	commit_message->subsurfaces_above = std::move(above);

	if (role == SurfaceRole::XDG_SURFACE) {
		wlr_xdg_surface* xdg_surface = wlr_xdg_surface_try_from_wlr_surface(surface);
		wlr_box visible_bounds = xdg_surface_get_visible_bounds(xdg_surface);
		commit_message->xdg_surface = {
			  .role = xdg_surface->role,
			  .x = visible_bounds.x,
			  .y = visible_bounds.y,
			  .width = visible_bounds.width,
			  .height = visible_bounds.height,
		};
		switch (xdg_surface->role) {
			case WLR_XDG_SURFACE_ROLE_TOPLEVEL: {
				auto toplevel_it = server->toplevels.find(zenith_surface->id);
				if (toplevel_it != server->toplevels.end()) {
					commit_message->toplevel_decoration = toplevel_it->second->decoration();
				}
				const char* title = xdg_surface->toplevel->title;
				if (title != nullptr) {
					commit_message->toplevel_title = title;
				}
				const char* app_id = xdg_surface->toplevel->app_id;
				if (app_id != nullptr) {
					commit_message->toplevel_app_id = app_id;
				}
				break;
			}
			case WLR_XDG_SURFACE_ROLE_POPUP: {
				wlr_xdg_popup* popup = xdg_surface->popup;
				int64_t parent_id;
				if (popup->parent != nullptr) {
					assert(wlr_xdg_surface_try_from_wlr_surface(popup->parent) != nullptr);
					auto* parent = static_cast<ZenithSurface*>(popup->parent->data);
					parent_id = (int64_t) parent->id;
				} else {
					parent_id = 0;
				}

				const wlr_box& geometry = popup->current.geometry;
				commit_message->xdg_popup = {
					  .parent_id = parent_id,
					  .x = geometry.x,
					  .y = geometry.y,
					  .width = geometry.width,
					  .height = geometry.height,
				};
				break;
			}
			case WLR_XDG_SURFACE_ROLE_NONE:
				break;
		}
	}

	std::shared_ptr<wlr_buffer> scoped_buffer = nullptr;
	int wait_for_fd = -1;

	wlr_texture* texture = wlr_surface_get_texture(surface);
	if (texture != nullptr && wlr_texture_is_gles2(texture)) {
		wlr_dmabuf_attributes dmabuf_attributes = {};
		bool is_dma = wlr_buffer_get_dmabuf(&surface->buffer->base, &dmabuf_attributes);

		if (is_dma) {
			int sync_fd = extract_sync_fd_from_dma_buf(buffer, dmabuf_attributes);
			if (sync_fd != -1) {
				scoped_buffer = scoped_wlr_buffer(buffer, [sync_fd](wlr_buffer* buffer) {
					close(sync_fd);
				});
				wait_for_fd = sync_fd;
			} else {
				int dmabuf_wait_fd = dup_dmabuf_wait_fd(dmabuf_attributes);
				if (dmabuf_wait_fd != -1) {
					static bool logged_dmabuf_poll_fallback = false;
					if (!logged_dmabuf_poll_fallback) {
						wlr_log(
							WLR_INFO,
							"zenith: using dma-buf poll fallback because "
							"DMA_BUF_IOCTL_EXPORT_SYNC_FILE is unavailable"
						);
						logged_dmabuf_poll_fallback = true;
					}
					// Fallback for drivers where DMA_BUF_IOCTL_EXPORT_SYNC_FILE
					// is unavailable. Polling the dma-buf FD waits for implicit
					// writer fences (POLLIN semantics).
					scoped_buffer = scoped_wlr_buffer(buffer, [dmabuf_wait_fd](wlr_buffer* buffer) {
						close(dmabuf_wait_fd);
					});
					wait_for_fd = dmabuf_wait_fd;
				} else {
					static bool logged_unsynced_dmabuf = false;
					if (!logged_unsynced_dmabuf) {
						wlr_log(
							WLR_ERROR,
							"zenith: no sync wait path available for dma-buf commit; "
							"client-content tearing may occur"
						);
						logged_unsynced_dmabuf = true;
					}
					scoped_buffer = scoped_wlr_buffer(buffer);
				}
			}
		} else {
			EGLSyncKHR sync = nullptr;
			int fence_fd = extract_fd_from_native_fence(&sync);
			if (fence_fd != -1 && sync != nullptr) {
				wlr_egl* egl = wlr_gles2_renderer_get_egl(ZenithServer::instance()->renderer);
				EGLDisplay egl_display = wlr_egl_get_display(egl);
				scoped_buffer = scoped_wlr_buffer(buffer, [fence_fd, egl_display, sync](
					  wlr_buffer* buffer) {
					eglDestroySyncKHR(egl_display, sync);
					close(fence_fd);
				});
				wait_for_fd = fence_fd;
			} else {
				scoped_buffer = scoped_wlr_buffer(buffer);
			}
		}
	}

	commit_message->buffer = scoped_buffer;

	if (wait_for_fd != -1) {
		schedule_buffer_commit_on_fd(wait_for_fd, std::move(commit_message));
	} else {
		commit_surface(commit_message.get());
	}
}

void zenith_surface_destroy(wl_listener* listener, void* data) {
	ZenithSurface* zenith_surface = wl_container_of(listener, zenith_surface, destroy);
	auto* server = ZenithServer::instance();

	// wlroots 0.19 asserts all listener lists are empty after destroy.
	wl_list_remove(&zenith_surface->commit.link);
	wl_list_remove(&zenith_surface->new_subsurface.link);
	wl_list_remove(&zenith_surface->unmap.link);
	wl_list_remove(&zenith_surface->destroy.link);

	const bool had_texture = server->surface_buffer_chains.erase(zenith_surface->id) != 0;
	for (auto it = server->pending_surface_commits.begin(); it != server->pending_surface_commits.end();) {
		if (it->second->message->view_id == zenith_surface->id)
			it = server->pending_surface_commits.erase(it);
		else ++it;
	}

	if (server->embedder_state) {
		if (had_texture)
			server->embedder_state->external_textures.surface_destroyed(zenith_surface->id);
		if (!server->is_shutting_down())
			server->embedder_state->notify_surface_destroyed(zenith_surface->id, had_texture);
	}

	bool erased = server->surfaces.erase(zenith_surface->id);
	assert(erased);
}

int extract_sync_fd_from_dma_buf(wlr_buffer* buffer, const wlr_dmabuf_attributes& dmabuf_attributes) {
	if (dmabuf_attributes.n_planes <= 0) {
		return -1;
	}

	// All planes should have the same fd.
	int dma_fd = dmabuf_attributes.fd[0];

	// https://gitlab.freedesktop.org/mesa/mesa/-/blob/2e9ce1152e7205116050c5d7da58a2a66d0ed909/src/vulkan/wsi/wsi_common_drm.c#L50
	dma_buf_export_sync_file sync_file = {
		  .flags = DMA_BUF_SYNC_READ,
		  .fd = -1,
	};

	int ret = drmIoctl(dma_fd, DMA_BUF_IOCTL_EXPORT_SYNC_FILE, &sync_file);
	if (ret != 0) {
		static zenith::diagnostics::FenceFailures failures;
		failures.record("dma-buf-export-sync-file", errno, 0, dma_fd);
		return -1;
	}

	int sync_fd = sync_file.fd;
	return sync_fd;
}

int dup_dmabuf_wait_fd(const wlr_dmabuf_attributes& dmabuf_attributes) {
	if (dmabuf_attributes.n_planes <= 0) {
		return -1;
	}

	int dma_fd = dmabuf_attributes.fd[0];
	if (dma_fd < 0) {
		return -1;
	}

	// We only wait on a single FD when all planes share it.
	for (int i = 1; i < dmabuf_attributes.n_planes; i++) {
		if (dmabuf_attributes.fd[i] >= 0 && dmabuf_attributes.fd[i] != dma_fd) {
			return -1;
		}
	}

	int duplicated = zenith::duplicate_cloexec(dma_fd);
	if (duplicated != -1) {
		return duplicated;
	}

	static zenith::diagnostics::FenceFailures fcntl_failures;
	fcntl_failures.record("F_DUPFD_CLOEXEC", errno, 0, dma_fd);
	return -1;
}

// https://registry.khronos.org/EGL/extensions/ANDROID/EGL_ANDROID_native_fence_sync.txt
// Calls `glFence()` and extracts the file descriptor from it, so we can receive a notification
// through the event loop when all GPU commands finish.
int extract_fd_from_native_fence(EGLSyncKHR* sync_out) {
	assert(sync_out != nullptr);
	if (zenith::egl::gl_context_serialization_enabled()) {
		*sync_out = EGL_NO_SYNC_KHR;
		return -1;
	}

	zenith::egl::TryGlContextGuard gl_guard;
	if (!gl_guard.owns_lock()) {
		*sync_out = EGL_NO_SYNC_KHR;
		return -1;
	}

	wlr_egl* egl = wlr_gles2_renderer_get_egl(ZenithServer::instance()->renderer);
	if (!egl || !wlr_egl_make_current(egl, nullptr)) {
		*sync_out = EGL_NO_SYNC_KHR;
		return -1;
	}

	return export_native_fence(wlr_egl_get_display(egl), sync_out);
}

void commit_surface(SurfaceCommitMessage* commit_message) {
	auto* server = ZenithServer::instance();
	size_t id = commit_message->view_id;
	zenith::render::trace_frame_sample("surface-texture", "clients", 0, !commit_message->texture_changed);
	if (!commit_message->texture_changed) {
		// Keep the same registry frame and Flutter image for callback/metadata
		// commits. Skia flushes and resets its GL context when resolving an
		// invalidated external texture, even if the pixels have not changed.
		// Retain the existing fence ordering and still deliver all geometry,
		// viewport, input and opacity changes to Flutter.
		commit_message->buffer.reset();
		server->embedder_state->commit_surface(*commit_message);
		if (commit_message->frame_callback_pending) {
			// A client can ask for its next animation tick without changing
			// pixels. Preserve the existing presented-frame callback path,
			// but repaint with cached textures instead of invalidating them.
			server->embedder_state->schedule_frame();
		}
		server->output_manager->schedule_compositor_frame();
		return;
	}

	std::shared_ptr<SurfaceBufferChain<wlr_buffer>> buffer_chain;
	auto it = server->surface_buffer_chains.find(id);
	if (it == server->surface_buffer_chains.end()) {
		buffer_chain = std::make_shared<SurfaceBufferChain<wlr_buffer>>();
		server->surface_buffer_chains.insert(std::pair(id, buffer_chain));
		server->embedder_state->register_external_texture((int64_t) id);
	} else {
		buffer_chain = it->second;
	}

	buffer_chain->commit_buffer(std::move(commit_message->buffer));
	// This runs after the client's fence is ready. Resolve wlroots metadata
	// here so the raster thread never has to synchronously call into Wayland.
	auto buffer = buffer_chain->start_read();
	auto* client_buffer = buffer ? wlr_client_buffer_get(buffer.get()) : nullptr;
	auto* texture = client_buffer ? client_buffer->texture : nullptr;
	if (texture != nullptr && wlr_texture_is_gles2(texture)) {
		wlr_gles2_texture_attribs attribs{};
		wlr_gles2_texture_get_attribs(texture, &attribs);
		if (attribs.tex != 0 && texture->width > 0 && texture->height > 0) {
			auto frame = std::shared_ptr<const ExternalTextureFrame>(
				new ExternalTextureFrame{attribs.target, attribs.tex,
					static_cast<size_t>(texture->width), static_cast<size_t>(texture->height),
					std::move(buffer)},
				[server](const ExternalTextureFrame* frame) {
					if (is_main_thread()) {
						delete frame;
					} else {
						server->callable_queue.enqueue([frame] { delete frame; });
					}
				});
			server->embedder_state->external_textures.publish(id, std::move(frame));
		}
	}
	server->embedder_state->mark_external_texture_frame_available((int64_t) id);
	server->embedder_state->commit_surface(*commit_message);

	// Surface updates must trigger a compositor frame even without input
	// events, otherwise new client content can stay invisible until pointer
	// movement schedules a frame.
	server->output_manager->schedule_compositor_frame();
}

// Commits the buffer when the file descriptor becomes readable.
PendingSurfaceCommit::~PendingSurfaceCommit() {
	if (source)
		wl_event_source_remove(source);
}

void schedule_buffer_commit_on_fd(int fd, std::unique_ptr<SurfaceCommitMessage> commit_message) {
	auto* server = ZenithServer::instance();
	auto pending = std::make_unique<PendingSurfaceCommit>();
	pending->message = std::move(commit_message);
	auto* key = pending.get();
	pending->source = wl_event_loop_add_fd(wl_display_get_event_loop(server->display), fd,
		WL_EVENT_READABLE | WL_EVENT_HANGUP | WL_EVENT_ERROR, [](int, uint32_t mask, void* data) {
		auto* server = ZenithServer::instance();
		auto node = server->pending_surface_commits.extract(static_cast<PendingSurfaceCommit*>(data));
		auto& pending = node.mapped();
		if (!server->is_shutting_down() && (mask & WL_EVENT_READABLE) &&
		    !(mask & (WL_EVENT_ERROR | WL_EVENT_HANGUP)) &&
		    server->surfaces.count(pending->message->view_id))
			commit_surface(pending->message.get());
		return 0;
	}, key);

	if (!pending->source) {
		static zenith::diagnostics::FenceFailures failures;
		failures.record("watch-client-fence", errno, 0, fd);
		return;
	}

	server->pending_surface_commits.emplace(key, std::move(pending));
}
