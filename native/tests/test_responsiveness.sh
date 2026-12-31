#!/usr/bin/env bash
# Standalone tests against a configured, patched JappeOS wlroots source tree.
set -euo pipefail
src=$(realpath "${1:?Supply the patched wlroots source directory}")
build=$(realpath "${2:-$src/build}")
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf -- "$out"' EXIT
read -ra deps <<< "$(pkg-config --cflags pixman-1 libdrm wayland-server)"
flags=(-std=c++17 -Wall -Wextra -Werror -pthread -fsanitize=address,undefined
       -DWLR_USE_UNSTABLE -Isrc -I"$src/include" -I"$build/include" -I"$build/protocol")
scheduler=(src/output/output_scheduler.cpp src/output/presentation_timing.cpp)

run_test() {
    local name=$1
    shift
    clang++ "${flags[@]}" "${deps[@]}" "tests/${name}_test.cpp" "$@" -o "$out/$name" -lwayland-server
    timeout 15 "$out/$name"
    echo "$name passed"
}

run_test egl_priority src/util/egl/create_shared_egl_context.cpp
run_test cursor_presentation src/output/cursor_presentation.cpp "${scheduler[@]}"
run_test presentation_scheduler "${scheduler[@]}"
run_test cursor_repaint
run_test swap_chain_readiness
run_test swap_chain_read_lease
run_test swap_chain_damage
run_test swap_chain_backpressure
run_test output_configuration
run_test shutdown_primitives src/util/rethreading/callable_queue.cpp
