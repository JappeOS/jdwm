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

int main(void) {
	for (int i = DISCONNECT; i <= LOST; ++i) {
		exercise(i);
	}
}
