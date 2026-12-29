#!/usr/bin/env bash
# Use a debug wlroots DRM/GLES2 build without Xwayland, Vulkan or X11.
set -eu
src=$(realpath "${1:?Supply the patched wlroots source directory}")
build=$(realpath "${2:-$src/build}")
cd "$(dirname "$0")"
out=$(mktemp -d)
# The private DRM entry points are hidden by the shared library version script.
ar rcs "$out/wlroots.a" "$build"/libwlroots-0.19.so.p/*.o
deps=(wayland-server wayland-client libdrm pixman-1 xkbcommon egl gbm glesv2
      lcms2 libudev libseat libdisplay-info libliftoff libinput)
cc -g -DWLR_USE_UNSTABLE -DWLR_PRIVATE= -I"$src" -I"$src/include" -I"$build/include" \
   -I"$build/protocol" kms.c "$out/wlroots.a" $(pkg-config --cflags --libs "${deps[@]}") \
   -lm -o "$out/kms"
"$out/kms"
echo "DRM lease backend tests passed"
