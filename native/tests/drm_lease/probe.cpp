#include "client.hpp"
#include <xf86drm.h>
#include <xf86drmMode.h>

using namespace probe;

int main(int argc, char** argv) {
	const std::string mode = argc > 2 ? argv[2] : "release";
	check(argc <= 3 && (mode == "release" || mode == "hold" || mode == "disconnect" || mode == "deny"),
	      "Usage: probe [CONNECTOR [release|hold|disconnect|deny]]");
	Client client(wl_display_connect(nullptr));
	auto sync = [&] { check(wl_display_roundtrip(client.display) >= 0, "Wayland roundtrip failed"); };
	sync();
	sync();
	std::printf("%zu DRM lease device(s)\n", client.devices.size());
	for (const auto& offer : client.connectors)
		std::printf("%s (connector %u)\n", offer.name.c_str(), offer.id);
	if (argc == 1)
		return 0;

	auto* offer = client.find(argv[1]);
	check(offer, "No matching connector");
	{
		auto* pending = request(*offer);
		Lease granted(request(*offer));
		sync();
		Lease competing(pending);
		sync();
		check(competing.fd < 0 && competing.finished == 1, "Expected one denial of competing request");
		if (mode == "deny") {
			check(granted.fd < 0 && granted.finished == 1, "Expected denial");
			return 0;
		}
		check(granted.fd >= 0 && !granted.finished && offer->withdrawn, "Expected grant and withdrawal");
		auto* objects = drmModeGetLease(granted.fd);
		check(objects, "drmModeGetLease failed");
		bool found = false;
		for (uint32_t i = 0; i < objects->count; ++i)
			found |= objects->objects[i] == offer->id;
		drmFree(objects);
		check(found, "Connector missing from lease");
		std::puts("Lease verified");
		if (mode == "disconnect")
			std::_Exit(0);
		if (mode == "hold") {
			while (!granted.finished)
				check(wl_display_dispatch(client.display) >= 0, "Disconnected while waiting for revocation");
			check(granted.finished == 1, "Expected one finished event");
			return 0;
		}
	}
	for (int i = 0; i < 100; ++i) {
		sync();
		if (client.find(argv[1]))
			return 0;
		usleep(20000);
	}
	check(false, "Connector was not re-offered within two seconds");
}
