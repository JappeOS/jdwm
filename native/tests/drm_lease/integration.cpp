#include "server.hpp"
#include "client.hpp"
#include "drm_lease_manager.hpp"
#include <cassert>
#include <sys/socket.h>

extern "C" {
wlr_backend* test_backend();
extern int grants, revocations;
extern bool fail_grant;
}

using namespace probe;

static wl_display* connect_client(wl_display* server) {
	int pair[2];
	assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
	assert(wl_client_create(server, pair[0]));
	return wl_display_connect_to_fd(pair[1]);
}

// Pump both ends on one thread. A sync event ensures dispatch never waits
// for a protocol event that a regression may have suppressed.
static void pump(wl_display* server, Client& client) {
	auto* callback = wl_display_sync(client.display);
	static const wl_callback_listener done{
		[](void*, wl_callback* cb, uint32_t) { wl_callback_destroy(cb); }
	};
	wl_callback_add_listener(callback, &done, nullptr);
	assert(wl_display_flush(client.display) >= 0);
	assert(wl_event_loop_dispatch(wl_display_get_event_loop(server), 0) >= 0);
	wl_display_flush_clients(server);
	assert(wl_display_dispatch(client.display) >= 0);
}

int main() {
	alarm(10);
	wlr_session session{};
	wl_signal_init(&session.events.active);
	wl_signal_init(&session.events.destroy);
	ZenithServer server{wl_display_create(), test_backend(), &session};
	wlr_output a{}, b{};
	char name_a[] = "DP-1", name_b[] = "DP-2";
	a.name = a.description = name_a;
	b.name = b.description = name_b;
	wl_signal_init(&a.events.destroy);
	wl_signal_init(&b.events.destroy);
	{
		zenith::DrmLeaseManager manager(&server);
		a.non_desktop = true;
		assert(!manager.handle_output(&a)); // non-DRM
		a.backend = b.backend = server.backend;
		assert(!manager.handle_output(&b)); // desktop
		b.non_desktop = true;
		assert(manager.handle_output(&a) && manager.handle_output(&b));
		Client first(connect_client(server.display)), second(connect_client(server.display));
		auto sync = [&] { pump(server.display, first); pump(server.display, second); };
		sync();
		sync();
#ifdef TEST_LEGACY
		assert(first.devices.empty() && second.devices.empty());
#else
		assert(first.connectors.size() == 2 && second.connectors.size() == 2);
		auto* one = first.find(name_a);
		auto* two = first.find(name_b);
		auto both = [&] {
			auto* req = request(*one);
			wp_drm_lease_request_v1_request_connector(req, two->proxy);
			return req;
		};
		auto denied = [&] {
			Lease lease(both());
			sync();
			assert(lease.fd < 0 && lease.finished == 1);
		};
		denied(); // inactive
		session.active = true;
		server.stopping = true;
		denied();
		server.stopping = false;
		ZenithOutput desktop{&b};
		server.outputs.push_back(&desktop);
		denied();
		server.outputs.clear();
		b.non_desktop = false;
		denied();
		b.non_desktop = true;
		assert(grants == 0 && !one->withdrawn && !two->withdrawn);
		fail_grant = true;
		denied();
		fail_grant = false;
		assert(grants == 1);

		auto* stale = request(*second.find(name_a));
		sync();
		Lease winner(both());
		sync();
		assert(winner.fd >= 0 && !winner.finished && one->withdrawn && two->withdrawn);
		Lease loser(stale);
		sync();
		assert(loser.fd < 0 && loser.finished == 1 && grants == 2);
		session.active = false;
		wl_signal_emit_mutable(&session.events.active, nullptr);
		sync();
		assert(winner.finished == 1 && revocations == 1);
		session.active = true;
		wl_signal_emit_mutable(&session.events.active, nullptr);

		assert(manager.handle_output(&a));
		sync();
		auto* unplug = request(*first.find(name_a));
		sync();
		wl_signal_emit_mutable(&a.events.destroy, &a);
		Lease gone(unplug);
		sync();
		assert(gone.fd < 0 && gone.finished == 1 && grants == 2);
		// Explicit release and connection loss both terminate the kernel lease.
		assert(manager.handle_output(&a));
		sync();
		{
			Lease released(request(*first.find(name_a)));
			sync();
			assert(released.fd >= 0);
		}
		sync();
		assert(revocations == 2);
		assert(manager.handle_output(&a));
		{
			Client transient(connect_client(server.display));
			pump(server.display, transient);
			pump(server.display, transient);
			Lease abandoned(request(*transient.find(name_a)));
			pump(server.display, transient);
			assert(abandoned.fd >= 0);
			// Disconnect without flushing the destroy request.
		}
		sync();
		assert(revocations == 3);
		assert(manager.handle_output(&a) && manager.handle_output(&b));
		sync();
		Lease left(request(*first.find(name_a))), right(request(*second.find(name_b)));
		sync();
		assert(left.fd >= 0 && right.fd >= 0);
		wl_signal_emit_mutable(&session.events.destroy, nullptr);
		sync();
		assert(revocations == 5 && left.finished == 1 && right.finished == 1);
#endif
	}
	assert(wl_list_empty(&session.events.active.listener_list));
	assert(wl_list_empty(&session.events.destroy.listener_list));
	wl_display_destroy_clients(server.display);
	wl_signal_emit_mutable(&server.backend->events.destroy, nullptr);
	wl_display_destroy(server.display);
}
