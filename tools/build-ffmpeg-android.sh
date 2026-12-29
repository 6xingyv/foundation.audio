#!/usr/bin/env bash
# Prepare the exact FFmpeg source used by the Android Gradle cross-build.
# All writes are to the dedicated native build cache, not the submodule.
set -euo pipefail

repo=$1
base=$2
patch=$3
expected_hash=$4
stage=$5
test "$(git -C "$repo" rev-parse HEAD)" = "$base"
printf '%s  %s\n' "$expected_hash" "$patch" | sha256sum --check -
test "$(git apply --numstat "$patch" | cut -f3-)" = "libavcodec/ac3dec.c"

mkdir -p "$(dirname "$stage")"
tmp=$(mktemp -d "${stage}.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
git -C "$repo" archive --format=tar "$base" | tar -xf - -C "$tmp"
(cd "$tmp"; git apply --no-index --whitespace=error "$patch")
# This namespaced directory is ours; don't overwrite arbitrary existing paths.
if [ -e "$stage" ]; then
    test -f "$stage/.foundation-audio-source"
    mv "$stage" "$tmp/previous"
fi
printf '%s\n%s\n' "$base" "$expected_hash" > "$tmp/.foundation-audio-source"
mv "$tmp" "$stage"
tmp="$stage/previous"
