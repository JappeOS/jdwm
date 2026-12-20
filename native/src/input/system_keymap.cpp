#include "system_keymap.hpp"
#include "server.hpp"

#include <stdexcept>
#include <cstring>

extern "C" {
#include <wlr/util/log.h>
}

namespace {
constexpr char service[] = "org.freedesktop.locale1";
constexpr char path[] = "/org/freedesktop/locale1";
constexpr std::array<const char*, 4> properties{"X11Model", "X11Layout", "X11Variant", "X11Options"};
}

SystemKeymap::SystemKeymap(ZenithServer& server, wl_event_loop* loop) : server(server) {
	context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
	if (context)
		keymap = xkb_keymap_new_from_names(context, nullptr, XKB_KEYMAP_COMPILE_NO_FLAGS);

	if (!keymap) {
		xkb_context_unref(context);
		throw std::runtime_error("Cannot compile default keyboard map");
	}

	bus = dbus_bus_get_private(DBUS_BUS_SYSTEM, nullptr);
	if (!bus) {
		wlr_log(WLR_INFO, "System bus unavailable, using default keyboard map");
		return;
	}
	dbus_connection_set_exit_on_disconnect(bus, false);

	int fd;
	if (!dbus_connection_get_unix_fd(bus, &fd) ||
	    !dbus_connection_add_filter(bus, signal, this, nullptr))
		return;

	source = wl_event_loop_add_fd(loop, fd, WL_EVENT_READABLE, dispatch, this);
	if (!source)
		return;

	dbus_bus_add_match(
		bus,
		"type='signal',sender='org.freedesktop.locale1',path='/org/freedesktop/locale1',"
	    "interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='org.freedesktop.locale1'",
		nullptr);
	dbus_bus_add_match(
		bus,
		"type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',"
	    "member='NameOwnerChanged',arg0='org.freedesktop.locale1'",
		nullptr);

	refresh();
}

SystemKeymap::~SystemKeymap() {
	if (source)
		wl_event_source_remove(source);

	if (pending) {
		dbus_pending_call_cancel(pending);
		dbus_pending_call_unref(pending);
	}

	if (bus) {
		dbus_connection_close(bus);
		dbus_connection_unref(bus);
	}

	xkb_keymap_unref(keymap);
	xkb_context_unref(context);
}

int SystemKeymap::dispatch(int, uint32_t mask, void* data) {
	auto* self = static_cast<SystemKeymap*>(data);
	if ((mask & (WL_EVENT_HANGUP | WL_EVENT_ERROR)) || !dbus_connection_read_write(self->bus, 0)) {
		wl_event_source_remove(self->source);
		self->source = nullptr;
		return 0;
	}
	while (dbus_connection_dispatch(self->bus) == DBUS_DISPATCH_DATA_REMAINS) {}
	return 0;
}

DBusHandlerResult SystemKeymap::signal(DBusConnection*, DBusMessage* message, void* data) {
	auto* self = static_cast<SystemKeymap*>(data);

	if (dbus_message_is_signal(message, DBUS_INTERFACE_PROPERTIES, "PropertiesChanged") &&
	    dbus_message_has_path(message, path)) {
		self->refresh();
	} else if (dbus_message_is_signal(message, DBUS_INTERFACE_DBUS, "NameOwnerChanged") &&
	           dbus_message_has_sender(message, DBUS_SERVICE_DBUS)) {
		const char *name, *old_owner, *new_owner;
		if (dbus_message_get_args(
			message,
			nullptr,
			DBUS_TYPE_STRING,
			&name,
			DBUS_TYPE_STRING,
			&old_owner,
		    DBUS_TYPE_STRING,
			&new_owner,
			DBUS_TYPE_INVALID) &&
		    std::strcmp(name, service) == 0 && *new_owner)
			self->refresh();
	}

	return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
}

void SystemKeymap::refresh() {
	if (pending) {
		dbus_pending_call_cancel(pending);
		dbus_pending_call_unref(pending);
		pending = nullptr;
	}

	auto* request = dbus_message_new_method_call(service, path, DBUS_INTERFACE_PROPERTIES, "GetAll");
	if (!request)
		return;

	const char* interface = service;
	if (dbus_message_append_args(request, DBUS_TYPE_STRING, &interface, DBUS_TYPE_INVALID) &&
	    dbus_connection_send_with_reply(bus, request, &pending, 5000) && pending) {
		dbus_pending_call_set_notify(pending, received, this, nullptr);
		dbus_connection_flush(bus);
	}

	dbus_message_unref(request);
}

void SystemKeymap::received(DBusPendingCall* call, void* data) {
	auto* self = static_cast<SystemKeymap*>(data);
	auto* reply = dbus_pending_call_steal_reply(call);
	if (reply) {
		if (dbus_message_has_signature(reply, "a{sv}"))
			self->apply(reply);
		dbus_message_unref(reply);
	}
	self->pending = nullptr;
	dbus_pending_call_unref(call);
}

void SystemKeymap::apply(DBusMessage* reply) {
	std::array<std::string, 4> values{};
	DBusMessageIter args, entries;

	dbus_message_iter_init(reply, &args);
	dbus_message_iter_recurse(&args, &entries);
	while (dbus_message_iter_get_arg_type(&entries) == DBUS_TYPE_DICT_ENTRY) {
		DBusMessageIter entry, value;

		dbus_message_iter_recurse(&entries, &entry);

		const char* name;
		dbus_message_iter_get_basic(&entry, &name);
		dbus_message_iter_next(&entry);
		dbus_message_iter_recurse(&entry, &value);

		for (size_t i = 0; i < properties.size(); ++i) {
			if (std::strcmp(name, properties[i]) == 0 && dbus_message_iter_get_arg_type(&value) == DBUS_TYPE_STRING) {
				const char* text;
				dbus_message_iter_get_basic(&value, &text);
				values[i] = text;
			}
		}

		dbus_message_iter_next(&entries);
	}

	if (settings == values)
		return;

	xkb_rule_names names{};
	names.model = values[0].c_str();
	names.layout = values[1].c_str();
	names.variant = values[2].c_str();
	names.options = values[3].c_str();

	auto* next = xkb_keymap_new_from_names(context, &names, XKB_KEYMAP_COMPILE_NO_FLAGS);
	if (!next) {
		wlr_log(WLR_ERROR, "Cannot compile system keyboard layout %s (%s)", names.layout, names.variant);
		return;
	}

	for (const auto& keyboard : server.keyboards)
		wlr_keyboard_set_keymap(wlr_keyboard_from_input_device(keyboard->device), next);

	xkb_keymap_unref(keymap);
	keymap = next;
	settings = std::move(values);
}
