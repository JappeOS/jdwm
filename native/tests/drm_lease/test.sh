#!/usr/bin/env bash
set -eu
src=$(realpath "${1:?Supply the patched wlroots source directory}")
build=$(realpath "${2:-$src/build}")
cd "$(dirname "$0")"
probe=$(bash build_probe.sh)
out=$(dirname "$probe")
flags=(-g -fsanitize=address -Wall -Wextra -Werror -Wno-unused-parameter
       -DWLR_USE_UNSTABLE -I"$src/include" -I"$build/include" -I"$build/protocol"
       -I"$out" -I. -I../../src/output)
read -ra deps <<< "$(pkg-config --cflags pixman-1 libdrm wayland-server wayland-client)"
clang "${flags[@]}" "${deps[@]}" -DWLR_PRIVATE= -c "$src/types/wlr_drm_lease_v1.c" -o "$out/lease.o"
clang "${flags[@]}" "${deps[@]}" -DWLR_PRIVATE= -c backend.c -o "$out/backend.o"
for variant in patched legacy; do
    extra=("$out/lease.o")
    if [[ $variant == legacy ]]; then
        mkdir -p "$out/wlr/types"
        sed '/^#define WLR_JAPPEOS_DRM_LEASE_V1/d' "$src/include/wlr/types/wlr_drm_lease_v1.h" > "$out/wlr/types/wlr_drm_lease_v1.h"
        extra=(-DTEST_LEGACY -I"$out")
    fi
    clang++ -std=c++17 "${extra[@]}" "${flags[@]}" "${deps[@]}" integration.cpp \
        ../../src/output/drm_lease_manager.cpp "$out/backend.o" "$out/protocol.o" \
        -lwayland-client -lwayland-server -o "$out/$variant"
    "$out/$variant"
    echo "$variant lease integration passed"
done
