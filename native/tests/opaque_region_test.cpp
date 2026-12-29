#include "surfaces/opaque_region.hpp"
#include <cassert>

int main() {
	pixman_region32_t region;
	pixman_region32_init(&region);
	assert(surface_opaque_rects(&region).empty());
	// A rounded client can advertise a large interior and narrow edge strips.
	pixman_region32_union_rect(&region, &region, 50, 60, 1000, 700);
	assert(surface_opaque_rects(&region).size() == 1);
	pixman_region32_union_rect(&region, &region, 60, 50, 980, 10);
	auto rects = surface_opaque_rects(&region);
	assert(rects.size() == 2);
	const auto result = rects.front();
	assert(result.x1 == 50 && result.y1 == 60 && result.x2 == 1050 && result.y2 == 760);
	assert(pixman_region32_contains_rectangle(&region, &result) == PIXMAN_REGION_IN);
	// A transparent hole must never be included by taking region extents.
	pixman_region32_t hole;
	pixman_region32_init_rect(&hole, 200, 100, 300, 400);
	pixman_region32_subtract(&region, &region, &hole);
	rects = surface_opaque_rects(&region);
	assert(rects.size() > 2);
	for (auto rect: rects) {
		assert(pixman_region32_contains_rectangle(&region, &rect) == PIXMAN_REGION_IN);
		assert(pixman_region32_contains_rectangle(&hole, &rect) == PIXMAN_REGION_OUT);
	}

	pixman_region32_clear(&region);
	assert(surface_opaque_rects(&region).empty());
	for (int width = 1; width <= 32; ++width) {
		pixman_region32_union_rect(&region, &region, 0, width * 2, width, 1);
	}
	rects = surface_opaque_rects(&region);
	assert(rects.size() == 16);
	for (int i = 0; i < 16; ++i) assert(rects[i].x2 == 32 - i);
	pixman_region32_fini(&hole);
	pixman_region32_fini(&region);
}
