// Only the KMS boundary is simulated. The test links the patched protocol code.
#include <assert.h>
#include <fcntl.h>
#include <stdlib.h>
#include <wlr/backend/multi.h>
#include <wlr/util/log.h>
#include "backend/drm/drm.h"
#include "util/global.h"

static struct wlr_drm_backend drm = {.name = "test"};
int grants, revocations;
bool fail_grant;

struct wlr_backend *test_backend(void) {
	wl_signal_init(&drm.backend.events.destroy);
	return &drm.backend;
}

void _wlr_log(enum wlr_log_importance importance, const char *format, ...) {}
bool wlr_backend_is_multi(struct wlr_backend *backend) { return false; }
void wlr_multi_for_each_backend(struct wlr_backend *backend,
		void (*callback)(struct wlr_backend *, void *), void *data) { abort(); }
bool wlr_backend_is_drm(struct wlr_backend *backend) { return backend == &drm.backend; }
bool wlr_output_is_drm(struct wlr_output *output) { return wlr_backend_is_drm(output->backend); }
struct wlr_drm_backend *get_drm_backend_from_backend(struct wlr_backend *backend) {
	assert(backend == &drm.backend);
	return &drm;
}
void wlr_global_destroy_safe(struct wl_global *global) { wl_global_destroy(global); }
uint32_t wlr_drm_connector_get_id(struct wlr_output *output) { return output->name[3]; }
int wlr_drm_backend_get_non_master_fd(struct wlr_backend *backend) {
	return open("/dev/null", O_RDONLY | O_CLOEXEC);
}

struct wlr_drm_lease *wlr_drm_create_lease(struct wlr_output **outputs,
		size_t count, int *fd) {
	grants++;
	if (fail_grant) {
		return NULL;
	}
	struct wlr_drm_lease *lease = calloc(1, sizeof(*lease));
	wl_signal_init(&lease->events.destroy);
	*fd = wlr_drm_backend_get_non_master_fd(&drm.backend);
	for (size_t i = 0; i < count; i++) {
		wl_signal_emit_mutable(&outputs[i]->events.destroy, outputs[i]);
	}
	return lease;
}

void wlr_drm_lease_terminate(struct wlr_drm_lease *lease) {
	revocations++;
	wl_signal_emit_mutable(&lease->events.destroy, NULL);
	free(lease);
}
