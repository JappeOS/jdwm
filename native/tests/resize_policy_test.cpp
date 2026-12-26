#include "surfaces/resize_policy.hpp"

#include <cassert>

int main() {
	using zenith::allows_resize;

	assert(!allows_resize(320, 180, 320, 180));
	assert(allows_resize(320, 180, 640, 480));
	assert(allows_resize(320, 180, 320, 480));
	assert(allows_resize(320, 180, 640, 180));

	// Unset or partially specified dimensions never lock both axes.
	assert(allows_resize(0, 0, 0, 0));
	assert(allows_resize(-1, -1, -1, -1));
	assert(allows_resize(320, 180, 0, 0));
	assert(allows_resize(320, -1, 320, -1));
	assert(allows_resize(0, 180, 0, 180));
}
