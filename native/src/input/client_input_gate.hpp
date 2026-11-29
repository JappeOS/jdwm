#pragma once
#include <atomic>
#include <cstdint>

namespace zenith {
// Tokens prevent delayed Flutter replies from delivering keys from an earlier
// visibility interval after windows have been shown again.
class ClientInputGate {
public:
	uint64_t token() const { return state.load(std::memory_order_acquire); }
	bool enabled() const { return token() & 1; }
	bool allows(uint64_t value) const { return (value & 1) && value == token(); }

	void set_enabled(bool enabled) {
		const auto old = token();
		state.store(((old & ~uint64_t{1}) + 2) | (enabled ? 1 : 0), std::memory_order_release);
	}

private:
	// Fail closed until the shell has explicitly configured window visibility.
	std::atomic<uint64_t> state{0};
};
}
