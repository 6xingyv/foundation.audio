#!/bin/sh
# Deterministic Linux host tests, without audio hardware or FFmpeg dependencies.
set -eu
cd "$(dirname "$0")/.."
zig=${ZIG:-zig}
cc=${CC:-cc}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
export ZIG_GLOBAL_CACHE_DIR=${ZIG_GLOBAL_CACHE_DIR:-"$tmp/cache"}
"$cc" -O1 -pthread -I zig/include tools/test-output-device-c.c -o "$tmp/shim" -lm -ldl
"$tmp/shim"
"$cc" -std=c11 -I zig/include -c tools/test-output-device-fake.c -o "$tmp/fake.o"
"$zig" translate-c -lc zig/include/device.h > "$tmp/device.zig"
"$zig" test -lc "$tmp/fake.o" --dep native -Mroot=zig/src/output_route_harness.zig -Mnative="$tmp/device.zig"
