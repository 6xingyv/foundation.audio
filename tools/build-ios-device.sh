#!/usr/bin/env bash
# Build the arm64 iPhoneOS Foundation/FFmpeg link inputs. No download or signing.
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

if [[ $# != 4 || $1 != --development-only ]]; then
    fail "Usage: bash tools/build-ios-device.sh --development-only <iPhoneOS SDK> <FFmpeg git checkout> <new output directory>"
fi
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
sdk=$(realpath -e -- "$2")
ffmpeg_repo=$(realpath -e -- "$3")
output=$(realpath -m -- "$4")
[[ "$output" != / && ! -e "$output" && ! -L "$output" ]] || fail "Choose a new output directory."
[[ -f "$sdk/usr/include/TargetConditionals.h" && -f "$sdk/usr/lib/libSystem.tbd" &&
   -f "$sdk/System/Library/Frameworks/AudioToolbox.framework/Headers/AudioToolbox.h" ]] ||
    fail "An authorized, complete iPhoneOS SDK is required (headers, stubs, frameworks)."

# Do not link a simulator/Mac SDK or a host FFmpeg install.
python3 - "$sdk/SDKSettings.json" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as file:
    sdk = json.load(file)
name = sdk.get("CanonicalName", "")
if sdk.get("PlatformName") not in (None, "iphoneos") or not name.startswith("iphoneos"):
    raise SystemExit("SDKSettings.json is not from iPhoneOS.")
PY

ios_min=${IOS_MIN_VERSION:-17.0}
[[ "$ios_min" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail "IOS_MIN_VERSION needs major.minor[.patch]."
jobs=${IOS_JOBS:-4}
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || fail "IOS_JOBS must be positive."
zig=$(command -v "${ZIG:-zig}") || fail "A project-pinned Zig executable is required."
clang=$(command -v "${IOS_CLANG:-clang}") || fail "Clang with arm64 iPhoneOS support is required."
ar=$(command -v "${IOS_AR:-llvm-ar}") || fail "llvm-ar is required."
ranlib=$(command -v "${IOS_RANLIB:-llvm-ranlib}") || fail "llvm-ranlib is required."
nm=$(command -v "${IOS_NM:-llvm-nm}") || fail "llvm-nm is required."
linker=$(command -v "${IOS_LD:-ld64.lld}") || fail "A Darwin ld64.lld is required."
for input in "$root" "$sdk" "$output" "$ffmpeg_repo" "$clang" "$ar" "$ranlib" "$nm" "$linker"; do
    [[ "$input" != *[[:space:]]* ]] || fail "Use paths without whitespace for the FFmpeg configure toolchain."
done
[[ "$("$zig" version)" == "$(tr -d '[:space:]' < "$root/.zig-version")" ]] ||
    fail "Zig must match the pinned .zig-version."

base=$(tr -d '[:space:]' < "$root/third_party/ffmpeg-joc-skip-fields.base")
patch="$root/third_party/ffmpeg-joc-skip-fields.patch"
patch_sha=8ac6bcb75f653227ec9f3aa2728c7eb19668fefe28aac905e9be54f2539febe7
mkdir -p -- "$output/work/ffmpeg-build"
work="$output/work"
ffmpeg_prefix="$work/ffmpeg-prefix"
ffmpeg_source="$work/ffmpeg-source"
bash "$root/tools/build-ffmpeg-android.sh" "$ffmpeg_repo" "$base" "$patch" "$patch_sha" "$ffmpeg_source"

# Keep the existing decoder/demuxer profile. Replace only the linkage and
# transport flags locally. ATS/TLS/auth belong to the iOS host transport.
python3 - "$root/tools/ffmpeg-audio-config.json" > "$work/profile" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as file:
    profile = json.load(file)
for flag in profile["flags"]:
    if flag not in ("--disable-static", "--enable-shared"):
        print(flag)
for codec in profile["decoders"]:
    print("--enable-decoder=" + codec)
PY
mapfile -t profile < "$work/profile"
target="arm64-apple-ios$ios_min"
configure_args=(
    "--prefix=$ffmpeg_prefix" "--arch=aarch64" --target-os=darwin --enable-cross-compile
    "--cc=$clang" "--as=$clang --target=$target" "--ld=$clang" "--ar=$ar" "--ranlib=$ranlib" "--nm=$nm"
    "--sysroot=$sdk"
    "--extra-cflags=--target=$target"
    "--extra-ldflags=--target=$target --ld-path=$linker"
    --disable-shared --enable-static --enable-pic --enable-pthreads --disable-network --enable-protocol=file
    --disable-audiotoolbox --disable-videotoolbox --disable-avfoundation --disable-securetransport
    "${profile[@]}"
)
(
    cd -- "$work/ffmpeg-build"
    "$ffmpeg_source/configure" "${configure_args[@]}"
    grep -qx 'CONFIG_STATIC=yes' ffbuild/config.mak
    if grep -Eq '^CONFIG_(SHARED|NETWORK|GPL|NONFREE|VERSION3)=yes$' ffbuild/config.mak; then
        fail "The iOS private development profile must be static, network-free and retain the LGPL profile."
    fi
    make -j "$jobs"
    make install
)

artifact="$work/artifact"
lite_flags=()
litert=${IOS_LITERT_PREFIX:-}
if [[ -n "$litert" ]]; then
    litert=$(realpath -e -- "$litert")
    [[ "${IOS_LITERT_ARCHIVE_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] ||
        fail "Pin the authorized iPhoneOS LiteRT static archive with IOS_LITERT_ARCHIVE_SHA256."
    [[ -f "$litert/include/tensorflow/lite/c/c_api.h" && -f "$litert/LICENSE" &&
       -f "$litert/lib/libtensorflowlite_c.a" && ! -L "$litert/lib/libtensorflowlite_c.a" ]] ||
        fail "LiteRT private development input requires official matching C headers, one device static archive with dependencies, and LICENSE."
    actual_litert_sha=$(sha256sum -- "$litert/lib/libtensorflowlite_c.a")
    [[ "${actual_litert_sha%% *}" == "$IOS_LITERT_ARCHIVE_SHA256" ]] || fail "LiteRT archive digest does not match the authorized input."
    lite_flags=("-Dios-litert-include=$litert/include")
fi
# An optional, caller-authorized evaluation asset is private to this build.
# Keep the default off and never infer authorization from checkout files.
joc_flags=("-Djoc-mode=off")
if [[ -n "${IOS_JOC_EVALUATION_ASSET:-}" ]]; then
    [[ -f "$IOS_JOC_EVALUATION_ASSET" && ! -L "$IOS_JOC_EVALUATION_ASSET" ]] ||
        fail "JOC evaluation requires a regular, non-symlink asset."
    joc_asset=$(realpath -e -- "$IOS_JOC_EVALUATION_ASSET")
    [[ $(wc -c < "$joc_asset" | tr -d '[:space:]') == 4896 ]] ||
        fail "JOC evaluation asset has the wrong size."
    joc_hash=$(sha256sum -- "$joc_asset")
    [[ "${joc_hash%% *}" == "328db7a2580a0278e22305591101a6efab13c1ebefcbad7c7a442049b4305794" ]] ||
        fail "JOC evaluation asset digest does not match the authorized table set."
    joc_flags=("-Djoc-mode=evaluation" "-Djoc-asset=$joc_asset")
    printf '%s\n' "JOC private evaluation build; do not distribute."
fi
(
    cd -- "$root"
    ZIG_LOCAL_CACHE_DIR="$work/zig-cache" ZIG_GLOBAL_CACHE_DIR="$work/zig-global-cache" "$zig" build --sysroot "$sdk" -Dtarget="aarch64-ios.$ios_min" -Doptimize=ReleaseSafe \
        -Dapple-sdk="$sdk" -Dios-clang="$clang" -Dffmpeg="$ffmpeg_prefix" "${lite_flags[@]}" "${joc_flags[@]}" \
        --prefix "$artifact"
)
for name in avformat avcodec swresample avutil; do
    [[ -s "$ffmpeg_prefix/lib/lib$name.a" ]] || fail "Missing iPhoneOS archive: lib$name.a."
    cp -- "$ffmpeg_prefix/lib/lib$name.a" "$artifact/lib/"
done
if [[ -n "$litert" ]]; then
    mkdir -p -- "$artifact/share/litert"
    cp -- "$litert/lib/libtensorflowlite_c.a" "$artifact/lib/"
    cp -- "$litert/LICENSE" "$artifact/share/litert/LICENSE"
    printf '%s\n' "$IOS_LITERT_ARCHIVE_SHA256" > "$artifact/share/litert/archive-sha256.txt"
fi
[[ -s "$artifact/include/foundation_audio.h" && -s "$artifact/include/foundation_audio_ios.h" &&
   -s "$artifact/include/module.modulemap" ]] ||
    fail "Missing C import files."
"$nm" -g --defined-only "$artifact/lib/libfoundation_audio.a" > "$artifact/foundation-symbols.txt"
for symbol in fa_abi_version fa_engine_create fa_engine_destroy fa_engine_play_path fa_engine_play_source_v2 \
    fa_engine_state fa_engine_status fa_engine_presentation_clock fa_engine_pause fa_engine_seek fa_engine_stop \
    fa_ios_engine_pause_and_quiesce fa_ios_engine_play_http_range_v1 fa_ios_engine_transport_status_v1 \
    fa_ios_engine_play_subsonic_http_range_v1 fa_ios_engine_prepare_http_transition_v1 \
    fa_ios_engine_prepare_subsonic_http_transition_v1 fa_ios_engine_play_http_direct_v1 \
    fa_ios_engine_play_subsonic_http_direct_v1 fa_ios_engine_prepare_http_direct_transition_v1 \
    fa_ios_engine_prepare_subsonic_http_direct_transition_v1 fa_ios_engine_prepare_path_transition_v1 \
    fa_ios_engine_cancel_visual_spectrum_v1 fa_ios_engine_separator_status_v1 \
    fa_ios_engine_configure_separator_v1 fa_ios_engine_set_vocal_gain_v1 fa_ios_engine_set_pitch_v1 \
    fa_ios_engine_output_route_status_v1 fa_ios_engine_set_wired_headphones_v1 \
    fa_ios_engine_presented_transition_v1 fa_ios_engine_paused_seek_point_v1 \
    fa_ios_engine_transition_state_v1 fa_ios_engine_withdraw_transition_v1 \
    fa_ios_direct_offer_http_v1 fa_ios_direct_offer_subsonic_v1 fa_ios_direct_offer_http_v2 fa_ios_direct_offer_subsonic_v2 fa_ios_direct_offer_discard_v1 \
    fa_ios_direct_offer_set_cache_key_v1 fa_ios_engine_play_direct_offer_v1 fa_ios_engine_prepare_direct_offer_v1 fa_ios_engine_prepare_direct_offer_v2; do
    grep -Eq "[[:space:]]_${symbol}$" "$artifact/foundation-symbols.txt" ||
        fail "Missing public arm64 Mach-O symbol: $symbol."
done

mkdir -p -- "$artifact/share/ffmpeg"
for notice in COPYING.LGPLv2.1 LICENSE.md; do
    cp -- "$ffmpeg_source/$notice" "$artifact/share/ffmpeg/"
done
cp -- "$work/ffmpeg-build/ffbuild/config.mak" "$artifact/share/ffmpeg/config.mak"
cp -- "$patch" "$artifact/share/ffmpeg/"
printf '%s\n' "$base" > "$artifact/share/ffmpeg/source-revision.txt"
# This tree was exported from the pinned FFmpeg git object above. It never
# contains the SDK, signing assets, app sources or credentials.
source_date=$(git -C "$ffmpeg_repo" show -s --format=%ct "$base")
tar --format=gnu --sort=name --numeric-owner --owner=0 --group=0 --mtime="@$source_date" \
    -cf - -C "$ffmpeg_source" . | gzip -n > "$artifact/share/ffmpeg/ffmpeg-source.tar.gz"
printf '%s\n' "${configure_args[@]}" > "$artifact/share/ffmpeg/configure-args.txt"
{
    printf '%s\n' "arm64-apple-ios$ios_min; device only; development only"
    "$zig" version
    "$clang" --version
    "$linker" --version
} > "$artifact/build-toolchain.txt"
cp -- "$root/zig/ios/LINKING.md" "$artifact/"
python3 "$root/tools/package-ios-xcframework.py" record --development-only "$artifact" "$ios_min"
mv -- "$artifact" "$output/ios-arm64"
printf '%s\n' "Arm64 iPhoneOS link inputs: $output/ios-arm64"
