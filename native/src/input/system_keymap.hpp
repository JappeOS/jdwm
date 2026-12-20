#pragma once

#include <dbus/dbus.h>
#include <wayland-server-core.h>
#include <xkbcommon/xkbcommon.h>

#include <array>
#include <string>

struct ZenithServer;

class SystemKeymap {
public:
	explicit SystemKeymap(ZenithServer& server, wl_event_loop* loop);
	~SystemKeymap();
	SystemKeymap(const SystemKeymap&) = delete;
	SystemKeymap& operator=(const SystemKeymap&) = delete;

	xkb_keymap* get() const { return keymap; }

private:
	void refresh();
	void apply(DBusMessage* reply);
	static int dispatch(int fd, uint32_t mask, void* data);
	static DBusHandlerResult signal(DBusConnection*, DBusMessage* message, void* data);
	static void received(DBusPendingCall* call, void* data);

	ZenithServer& server;
	xkb_context* context{};
	xkb_keymap* keymap{};
	DBusConnection* bus{};
	DBusPendingCall* pending{};
	wl_event_source* source{};
	std::array<std::string, 4> settings{};
};
