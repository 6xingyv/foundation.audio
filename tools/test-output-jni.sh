#!/bin/sh
# Linux/JVM exercising the real C and JNI implementations and only the null audio device.
set -eu
cd "$(dirname "$0")/.."
: "${FFMPEG_DIR:?Use the same FFmpeg prefix as zig build}"
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to the NDK directory for jni.h}"
zig=${ZIG:-zig}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
export ZIG_GLOBAL_CACHE_DIR=${ZIG_GLOBAL_CACHE_DIR:-"$tmp/cache"}
export LD_LIBRARY_PATH="$FFMPEG_DIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
jni="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/jni.h"
test -r "$jni"
printf '#include "native.h"\n#include "%s"\n' "$jni" > "$tmp/native-jni.h"
"$zig" translate-c -lc -I "$FFMPEG_DIR/include" -I zig/include "$tmp/native-jni.h" > "$tmp/native-jni.zig"
build_library() {
    "$zig" build-lib -dynamic -search_dylibs_only -lavformat -lavcodec -lswresample -lavutil \
        -cflags -std=c11 -DMA_ENABLE_ONLY_SPECIFIC_BACKENDS -DMA_ENABLE_NULL -- zig/device.c \
        -I "$FFMPEG_DIR/include" -I zig/vendor -I zig/include -L "$FFMPEG_DIR/lib" \
        --dep native "$@" -lc
}
printf 'pub const apple_head_motion = false;\npub const bundled_joc = false;\n' > "$tmp/options.zig"
build_library --dep build_options -Mroot=zig/src/root.zig -Mnative="$tmp/native-jni.zig" \
    -Mbuild_options="$tmp/options.zig" --name foundation_audio -femit-bin="$tmp/libfoundation_audio.so"
"${CC:-cc}" -std=c11 -Wall -Werror -I zig/include tools/test-output-abi.c \
    -L"$tmp" -lfoundation_audio -o "$tmp/consumer"
LD_LIBRARY_PATH="$tmp:$LD_LIBRARY_PATH" "$tmp/consumer"
build_library --dep build_options -Mroot=zig/src/jni.zig -Mnative="$tmp/native-jni.zig" \
    -Mbuild_options="$tmp/options.zig" -femit-bin="$tmp/libjni_bridge.so"
# AudioEngine.init only needs this type in its JNI signature. No Android services
# or NDK Android runtime libraries are linked in this host-level contract check.
printf 'package android.content\nclass Context\n' > "$tmp/Context.kt"
src=android/app/src/main/java/com/mocharealm/foundation/audio
set -- "$tmp/Context.kt" tools/OutputJniTest.kt "$src/AudioEngine.kt" "$src/PlaybackStatus.kt" "$src/PlayMode.kt" "$src/TrackMetadata.kt" "$src/HeadTrackerSamples.kt"
if [ -n "${KOTLIN_COMPILER_CP:-}" ]; then
    : "${KOTLIN_STDLIB:?Provide Kotlin stdlib for the embeddable compiler}"
    java -cp "$KOTLIN_COMPILER_CP" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
        -no-stdlib -no-reflect -classpath "$KOTLIN_STDLIB" -d "$tmp/out" "$@"
    classes="$tmp/out:$KOTLIN_STDLIB"
else
    kotlinc "$@" -include-runtime -d "$tmp/check.jar"
    classes="$tmp/check.jar"
fi
java -Xcheck:jni -Djava.library.path="$tmp" -cp "$classes" OutputJniTestKt
