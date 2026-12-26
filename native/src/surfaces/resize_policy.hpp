#pragma once

#include <cstdint>

namespace zenith {

// XDG uses zero for an unspecified bound. wlroots normalizes missing X11
// size hints to -1. A window with even one free axis is still resizable.
constexpr bool allows_resize(int32_t min_width, int32_t min_height,
                             int32_t max_width, int32_t max_height) {
	return min_width <= 0 || min_height <= 0 ||
		min_width != max_width || min_height != max_height;
}

} // namespace zenith
