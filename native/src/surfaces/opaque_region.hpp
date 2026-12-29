#pragma once

#include <algorithm>
#include <cstdint>
#include <pixman.h>
#include <vector>

// Bound both the commit payload and Flutter's mask work. Pixman rectangles
// are disjoint. Their extents could contain transparent holes.
inline std::vector<pixman_box32_t> surface_opaque_rects(pixman_region32_t* region) {
	constexpr int limit = 16;
	int count = 0;
	const auto* rects = pixman_region32_rectangles(region, &count);
	if (!count)
		return {};
	if (count == 1)
		return {rects[0]};

	auto area = [](const pixman_box32_t& box) {
		return uint64_t(int64_t(box.x2) - box.x1) * uint64_t(int64_t(box.y2) - box.y1);
	};

	std::vector<pixman_box32_t> result(std::min(count, limit));

	// Largest first for legacy readers. Break ties in scan order to avoid
	// spurious metadata changes when equal-sized rectangles are present.
	std::partial_sort_copy(
		rects,
		rects + count,
		result.begin(),
		result.end(),
		[area](const auto& a, const auto& b) {
			if (area(a) != area(b))
				return area(a) > area(b);
			if (a.y1 != b.y1)
				return a.y1 < b.y1;
			return a.x1 < b.x1;
		}
	);

	return result;
}
