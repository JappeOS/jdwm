// White-box test for the JappeOS wlroots patches. Use wlroots' own private
// implementations and object files, with libdrm calls supplied below.
#include "backend/drm/backend.c"
#include "backend/drm/drm.c"

static uint32_t ids[] = {11, 12};
static drmModeRes resources = {.count_connectors = 2, .connectors = ids};
static drmModeConnector connector = {.connection = DRM_MODE_CONNECTED};
static int probes, revoked;
static bool fail;

drmModeRes *drmModeGetResources(int fd) {
	probes++;
	return &resources;
}
void drmModeFreeResources(drmModeRes *res) { assert(res == &resources); }
drmModeConnector *drmModeGetConnectorCurrent(int fd, uint32_t id) { return &connector; }
void drmModeFreeConnector(drmModeConnector *conn) { assert(conn == &connector); }

int drmModeCreateLease(int fd, const uint32_t *objects, int count, int flags, uint32_t *id) {
	assert(count == 6);
	// The second output can only use the first CRTC.
	const uint32_t expected[] = {12, 21, 31, 11, 22, 32};
	assert(memcmp(objects, expected, sizeof(expected)) == 0);
	*id = 42;
	return fail ? -1 : 7;
}

int drmModeRevokeLease(int fd, uint32_t id) {
	assert(id == 42);
	revoked++;
	return 0;
}

static struct wlr_drm_connector *add(struct wlr_drm_backend *drm, int index) {
	struct wlr_drm_connector *conn = calloc(1, sizeof(*conn));
	conn->backend = drm;
	conn->id = ids[index];
	conn->status = DRM_MODE_CONNECTED;
	conn->possible_crtcs = index == 0 ? 3 : 1;
	wl_list_insert(&drm->connectors, &conn->link);
	wlr_output_init(&conn->output, &drm->backend, &output_impl, drm->session->event_loop, NULL);
	return conn;
}

enum action { DISCONNECT, DISAPPEAR, PAUSE, DESTROY, LOST };

drmModeLesseeListRes *drmModeListLessees(int fd) {
	return calloc(1, sizeof(drmModeLesseeListRes));
}

static void exercise(enum action action) {
	struct wlr_session session = {.active = true, .event_loop = wl_event_loop_create()};
	struct wlr_drm_plane planes[] = {{.id = 31}, {.id = 32}};
	struct wlr_drm_crtc crtcs[] = {
		{.id = 21, .primary = planes}, {.id = 22, .primary = planes + 1},
	};
	struct wlr_drm_backend drm = {
		.backend.impl = &backend_impl, .session = &session, .name = "test",
		.num_crtcs = 2, .crtcs = crtcs,
	};
	wl_list_init(&drm.connectors);
	wl_list_init(&drm.page_flips);
	struct wlr_drm_connector *a = add(&drm, 0), *b = add(&drm, 1);
	struct wlr_output *outputs[] = {&a->output, &b->output};
	int fd = -1;
	fail = true;
	assert(!wlr_drm_create_lease(outputs, 2, &fd));
	assert(!a->lease && !b->lease && !a->crtc && !b->crtc && fd == -1);
	fail = false;
	struct wlr_drm_lease *lease = wlr_drm_create_lease(outputs, 2, &fd);
	assert(lease && lease == a->lease && lease == b->lease && fd == 7);
	assert((available_crtcs(&drm) & 3) == 0);

	probes = revoked = 0;
	resources.count_connectors = 2;
	connector.connection = DRM_MODE_CONNECTED;
	struct wlr_device_hotplug_event event = {.connector_id = 99};
	scan_drm_connectors(&drm, &event);
	scan_drm_connectors(&drm, NULL);
	assert(wl_list_length(&drm.connectors) == 2 && !revoked && probes == 2);

	switch (action) {
	case DISCONNECT:
		connector.connection = DRM_MODE_DISCONNECTED;
		event.connector_id = ids[0];
		scan_drm_connectors(&drm, &event);
		break;
	case DISAPPEAR:
		resources.count_connectors = 1;
		scan_drm_connectors(&drm, NULL);
		break;
	case PAUSE:
		session.active = false;
		wlr_drm_lease_terminate(lease);
		break;
	case DESTROY:
		drm.destroying = true;
		destroy_drm_connector(b);
		break;
	case LOST:
		scan_drm_leases(&drm);
		break;
	}
	assert(!a->lease && !crtcs[0].lease && !crtcs[1].lease);
	assert(revoked == (action != LOST));
	assert(probes == 2 + (action == DISCONNECT || action == DISAPPEAR));
	if (action == PAUSE || action == DESTROY) {
		assert(!drm.lease_rescan);
	} else {
		assert(drm.lease_rescan);
		resources.count_connectors = 0;
		int before = probes;
		wl_event_loop_dispatch_idle(session.event_loop);
		assert(!drm.lease_rescan && probes == before + 1);
	}
	struct wlr_drm_connector *conn, *tmp;
	wl_list_for_each_safe(conn, tmp, &drm.connectors, link) {
		destroy_drm_connector(conn);
	}
	wl_event_loop_destroy(session.event_loop);
}

#ifdef WLR_JAPPEOS_DRM_CURSOR_COMMIT_V1
static int atomic_errno, properties, submissions;
static void *flip_data;

int drmModeAtomicAddProperty(drmModeAtomicReqPtr req, uint32_t object,
		uint32_t property, uint64_t value) {
	assert(object == 32);
	if (properties++ == 0) {
		assert(property == 41 && (int64_t)value == -4);
	} else {
		assert(property == 42 && value == 80);
	}
	return properties;
}

int drmModeAtomicCommit(int fd, const drmModeAtomicReqPtr req, uint32_t flags, void *data) {
	assert(flags == (DRM_MODE_ATOMIC_NONBLOCK | DRM_MODE_PAGE_FLIP_EVENT));
	assert(properties == 2);
	properties = 0;
	submissions++;
	if (atomic_errno) {
		errno = atomic_errno;
		return -1;
	}
	flip_data = data;
	return 0;
}

static void exercise_cursor(void) {
	struct wlr_session session = {.active = true, .event_loop = wl_event_loop_create()};
	struct wlr_drm_backend drm = {
		.backend.impl = &backend_impl, .session = &session, .name = "test", .iface = &atomic_iface,
	};
	wl_list_init(&drm.connectors);
	wl_list_init(&drm.page_flips);
	struct wlr_drm_connector *conn = add(&drm, 0);
	struct wlr_output *output = &conn->output;
	struct wlr_drm_fb desktop = {0}, image = {0}, overlay = {0};
	struct wlr_drm_plane primary = {.id = 31, .current_fb = &desktop};
	struct wlr_drm_plane cursor = {
		.id = 32, .current_fb = &image, .props.crtc_x = 41, .props.crtc_y = 42,
	};
	struct wlr_drm_crtc crtc = {.id = 21, .primary = &primary, .cursor = &cursor};
	struct wlr_drm_layer layer = {.current_fb = &overlay};
	wl_list_init(&crtc.layers);
	wl_list_insert(&crtc.layers, &layer.link);
	struct wlr_output_cursor hardware = {.enabled = true, .visible = true};
	output->hardware_cursor = &hardware;
	output->enabled = output->needs_frame = true;
	output->width = 1920;
	output->height = 1080;
	conn->crtc = &crtc;
	conn->refresh = 60000;
	conn->cursor_enabled = conn->cursor_plane_active = true;
	conn->cursor_width = conn->cursor_height = 64;
	conn->cursor_x = -4;
	conn->cursor_y = 80;

	session.active = false;
	assert(wlr_drm_output_commit_cursor(output) == WLR_DRM_CURSOR_COMMIT_UNSUPPORTED);
	session.active = true;
	struct wlr_drm_lease lease = {0};
	crtc.lease = &lease;
	assert(wlr_drm_output_commit_cursor(output) == WLR_DRM_CURSOR_COMMIT_UNSUPPORTED);
	crtc.lease = NULL;
	conn->cursor_pending_fb = &image;
	assert(wlr_drm_output_commit_cursor(output) == WLR_DRM_CURSOR_COMMIT_UNSUPPORTED);
	conn->cursor_pending_fb = NULL;
	assert(!submissions);
	atomic_errno = EBUSY;
	assert(wlr_drm_output_commit_cursor(output) == WLR_DRM_CURSOR_COMMIT_BUSY);
	atomic_errno = EINVAL;
	assert(wlr_drm_output_commit_cursor(output) == WLR_DRM_CURSOR_COMMIT_FAILED);
	assert(!conn->pending_page_flip && wl_list_empty(&drm.page_flips));
	assert(!output->frame_pending && output->needs_frame && !output->commit_seq);
	atomic_errno = 0;
	assert(wlr_drm_output_commit_cursor(output) == WLR_DRM_CURSOR_COMMIT_SUCCESS);
	assert(output->commit_seq == 1 && output->frame_pending && !output->needs_frame);
	assert(conn->pending_page_flip == flip_data);
	assert(wlr_drm_output_commit_cursor(output) == WLR_DRM_CURSOR_COMMIT_BUSY);
	handle_page_flip(0, 1, 1, 0, crtc.id, flip_data);
	assert(!output->frame_pending && !conn->pending_page_flip);
	assert(primary.current_fb == &desktop && cursor.current_fb == &image);
	assert(!primary.queued_fb && !cursor.queued_fb && layer.current_fb == &overlay);
	assert(wlr_drm_output_commit_cursor(output) == WLR_DRM_CURSOR_COMMIT_UNSUPPORTED);
	assert(submissions == 3 && wl_list_empty(&drm.page_flips));
	output->hardware_cursor = NULL;
	output->enabled = false;
	conn->crtc = NULL;
	destroy_drm_connector(conn);
	wl_event_loop_destroy(session.event_loop);
}
#endif

int main(void) {
#ifdef WLR_JAPPEOS_DRM_CURSOR_COMMIT_V1
	exercise_cursor();
#endif
	for (int i = DISCONNECT; i <= LOST; ++i) {
		exercise(i);
	}
}
