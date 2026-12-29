#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")"
out=$(mktemp -d)
xml="$(pkg-config --variable=pkgdatadir wayland-protocols)/staging/drm-lease/drm-lease-v1.xml"
wayland-scanner client-header "$xml" "$out/drm-lease-v1-client.h"
wayland-scanner private-code "$xml" "$out/protocol.c"
cc -c "$out/protocol.c" -o "$out/protocol.o" $(pkg-config --cflags wayland-client)
c++ -std=c++17 -Wall -Wextra -Werror -I"$out" probe.cpp "$out/protocol.o" \
    $(pkg-config --cflags --libs wayland-client libdrm) -o "$out/probe"
echo "$out/probe"
