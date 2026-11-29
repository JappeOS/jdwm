#include "input/client_input_gate.hpp"
#include <cassert>

int main() {
	zenith::ClientInputGate gate;
	assert(!gate.enabled());
	gate.set_enabled(true);
	const auto before_lock = gate.token();
	assert(gate.allows(before_lock));
	gate.set_enabled(false);
	const auto during_lock = gate.token();
	assert(!gate.allows(before_lock));
	assert(!gate.allows(during_lock));
	gate.set_enabled(true);
	assert(!gate.allows(before_lock));
	assert(!gate.allows(during_lock));
	assert(gate.allows(gate.token()));
}
