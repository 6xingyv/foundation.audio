#!/bin/bash
# Integrated Build Script: FFmpeg Native + Rust JNI Bridge
set -e

# --- Configuration ---
NDK_PATH="$ANDROID_NDK_HOME" # Ensure this env var is set
if [[ -z "$NDK_PATH" ]]; then
    echo "Error: ANDROID_NDK_HOME is not set."
    exit 1
fi

# Detect Host Platform
case "$(uname -s)" in
    Linux*)     HOST_PLATFORM=linux-x86_64;;
    Darwin*)    HOST_PLATFORM=darwin-x86_64;;
    MSYS*|MINGW*) HOST_PLATFORM=windows-x86_64;;
    *)          echo "Unknown host"; exit 1;;
esac

if [[ "$HOST_PLATFORM" == "windows-x86_64" ]]; then
    NDK_PATH="$(cygpath -u "$NDK_PATH")"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FFMPEG_SOURCE_DIR="$SCRIPT_DIR/ffmpeg-src"
FFMPEG_INSTALL_DIR="$SCRIPT_DIR/ffmpeg-android-build"
API_LEVEL=26
DECODERS=(
    "aac" "aac_fixed" "ac3" "eac3" "alac" "flac" "mp3" "mp3float"
    "vorbis" "opus"
    "wmav1" "wmav2" "wmapro" "wmalossless"
    "ape" "wavpack" "tta" "tak"
    "dsd_lsbf" "dsd_lsbf_planar" "dsd_msbf" "dsd_msbf_planar"
    "adpcm_ima_wav" "adpcm_ima_qt" "adpcm_ms"
    "pcm_alaw" "pcm_mulaw"
    "pcm_f16le" "pcm_f24le" "pcm_f32be" "pcm_f32le" "pcm_f64be" "pcm_f64le"
    "pcm_s8" "pcm_s16be" "pcm_s16le" "pcm_s24be" "pcm_s24le"
    "pcm_s32be" "pcm_s32le" "pcm_s64be" "pcm_s64le"
    "pcm_u8" "pcm_u16be" "pcm_u16le" "pcm_u24be" "pcm_u24le"
    "pcm_u32be" "pcm_u32le"
    "qdm2" "qdmc" "mace3" "mace6"
)

# Git for Windows may check shell scripts out as CRLF even though FFmpeg's
# configure scripts require LF. Normalize only for the duration of this build
# and restore the checkout afterwards so the submodule is not left dirty.
CRLF_SHELL_FILES=()
if [ -d "$FFMPEG_SOURCE_DIR" ]; then
    for relative_path in \
        configure \
        ffbuild/libversion.sh \
        ffbuild/pkgconfig_generate.sh \
        ffbuild/version.sh; do
        shell_file="$FFMPEG_SOURCE_DIR/$relative_path"
        if grep -q $'\r$' "$shell_file"; then
            sed -i 's/\r$//' "$shell_file"
            CRLF_SHELL_FILES+=("$shell_file")
        fi
    done
fi

restore_ffmpeg_line_endings() {
    for shell_file in "${CRLF_SHELL_FILES[@]}"; do
        unix2dos -q "$shell_file"
    done
}
trap restore_ffmpeg_line_endings EXIT

# --- 1. Init FFmpeg submodule if needed ---
if [ ! -f "$FFMPEG_SOURCE_DIR/configure" ]; then
    echo "--- Initializing FFmpeg submodule ---"
    git submodule update --init "$FFMPEG_SOURCE_DIR"
fi

# --- 2. Build FFmpeg for Android ---
# We wrap your ref/build-ffmpeg.sh logic here
echo "--- Building FFmpeg for Android ---"

# Create a temporary script based on the one you provided to run the build
# This ensures we use the exact logic you shared.
BUILD_SCRIPT="$(pwd)/build-ffmpeg-tmp.sh"
cat << 'EOF' > "$BUILD_SCRIPT"
#!/bin/bash
set -e
FFMPEG_MODULE_PATH="$1"
NDK_PATH="$2"
HOST_PLATFORM="$3"
ANDROID_ABI_VERSION="$4"
OUTPUT_DIR="$5"
ENABLED_DECODERS=("${@:6}")

COMMON_OPTIONS="
    --target-os=android
    --enable-static
    --disable-shared
    --disable-doc
    --disable-programs
    --disable-everything
    --enable-avdevice
    --enable-avformat
    --enable-avcodec
    --enable-swresample
    --enable-swscale
    --enable-avfilter
    --disable-symver
    --extra-ldexeflags=-pie
    --disable-v4l2-m2m
    --disable-vulkan
    --disable-x86asm
    --enable-demuxer=flac
    --enable-demuxer=mp3
    --enable-demuxer=mov
    --enable-demuxer=aac
    --enable-demuxer=ogg
    --enable-demuxer=wav
    --enable-demuxer=aiff
    --enable-demuxer=asf
    --enable-demuxer=ape
    --enable-demuxer=caf
    --enable-demuxer=dsf
    --enable-demuxer=iff
    --enable-demuxer=tak
    --enable-demuxer=tta
    --enable-demuxer=wv
    --enable-parser=aac
    --enable-parser=aac_latm
    --enable-parser=ac3
    --enable-parser=flac
    --enable-parser=mpegaudio
    --enable-parser=opus
    --enable-parser=tak
    --enable-parser=vorbis
    --enable-muxer=matroska
    --enable-bsf=aac_adtstoasc
    "
TOOLCHAIN_PREFIX="${NDK_PATH}/toolchains/llvm/prebuilt/${HOST_PLATFORM}/bin"
export PATH="${NDK_PATH}/prebuilt/${HOST_PLATFORM}/bin:${PATH}"

for decoder in "${ENABLED_DECODERS[@]}"; do
    COMMON_OPTIONS="${COMMON_OPTIONS} --enable-decoder=${decoder}"
done

cd "$FFMPEG_MODULE_PATH"

build_abi() {
    ABI=$1
    ARCH=$2
    CPU=$3
    CROSS=$4
    EXTRA_C=$5
    EXTRA_L=$6
    
    echo "Building for $ABI..."
    
    # 将参数放入数组，避免引号解析地狱
    CONF_FLAGS=(
        --prefix="$OUTPUT_DIR/$ABI"
        --libdir="$OUTPUT_DIR/$ABI/lib"
        --incdir="$OUTPUT_DIR/$ABI/include"
        --arch=$ARCH
        --cpu=$CPU
        --cross-prefix="${TOOLCHAIN_PREFIX}/${CROSS}"
        --nm="${TOOLCHAIN_PREFIX}/llvm-nm"
        --ar="${TOOLCHAIN_PREFIX}/llvm-ar"
        --ranlib="${TOOLCHAIN_PREFIX}/llvm-ranlib"
        --strip="${TOOLCHAIN_PREFIX}/llvm-strip"
        --cc="${TOOLCHAIN_PREFIX}/${CROSS}clang"
        --cxx="${TOOLCHAIN_PREFIX}/${CROSS}clang++"
        --host-cc=clang
        --enable-cross-compile
        --sysroot="${NDK_PATH}/toolchains/llvm/prebuilt/${HOST_PLATFORM}/sysroot"
    )

    # 只有在非空时才添加额外的 flags
    [[ ! -z "$EXTRA_C" ]] && CONF_FLAGS+=(--extra-cflags="$EXTRA_C")
    [[ ! -z "$EXTRA_L" ]] && CONF_FLAGS+=(--extra-ldflags="$EXTRA_L")

    ./configure "${CONF_FLAGS[@]}" ${COMMON_OPTIONS}
    
    make -j$(nproc)
    make install
    make clean
}

build_abi "arm64-v8a" "aarch64" "armv8-a" "aarch64-linux-android${ANDROID_ABI_VERSION}-" "" ""
build_abi "armeabi-v7a" "arm" "armv7-a" "armv7a-linux-androideabi${ANDROID_ABI_VERSION}-" "-march=armv7-a -mfloat-abi=softfp" "-Wl,--fix-cortex-a8"
build_abi "x86_64" "x86_64" "x86-64" "x86_64-linux-android21-"
EOF

chmod +x "$BUILD_SCRIPT"
# Note: Using 21 as minimum for 64-bit support
"$BUILD_SCRIPT" "$FFMPEG_SOURCE_DIR" "$NDK_PATH" "$HOST_PLATFORM" "$API_LEVEL" "$FFMPEG_INSTALL_DIR" "${DECODERS[@]}"
rm "$BUILD_SCRIPT"

# --- 3. Build Rust JNI Bridge ---
echo "--- Building Rust JNI Bridge ---"

# ffmpeg-sys-next does not track changes under FFMPEG_DIR. Regenerate bindings
# after rebuilding FFmpeg so Cargo cannot reuse bindings from another FFmpeg
# revision with the same install path.
cargo clean -p ffmpeg-sys-next
cargo clean -p ffmpeg-next

export LIBCLANG_PATH="$(find "${NDK_PATH}/toolchains/llvm/prebuilt/${HOST_PLATFORM}" \
    \( -name "libclang.so*" -o -name "libclang.dylib" -o -name "libclang.dll" \) \
    -printf "%h\n" | head -n 1)"
if [ -z "$LIBCLANG_PATH" ]; then
    echo "Warning: libclang.so not found in NDK. It may fail if libclang-dev is not installed on host machine."
else
    echo "Set LIBCLANG_PATH to NDK: $LIBCLANG_PATH"
fi

TARGETS=(
    "aarch64-linux-android:arm64-v8a"
    "armv7-linux-androideabi:armeabi-v7a"
    "x86_64-linux-android:x86_64"
)
JNI_LIBS_DIR="$SCRIPT_DIR/jniLibs"

for item in "${TARGETS[@]}"; do
    IFS=":" read -r rust_target abi <<< "$item"
    echo "Compiling Rust for $abi ($rust_target)..."
    
    # Crucial: Tell ffmpeg-sys-next where to find the headers and libs for this ABI
    export FFMPEG_DIR="$FFMPEG_INSTALL_DIR/$abi"
    
    # Build Rust
    cargo ndk -t "$rust_target" --platform "$API_LEVEL" build --release --package jni-bridge
    
    # Deploy to jniLibs
    mkdir -p "$JNI_LIBS_DIR/$abi"
    cp "target/$rust_target/release/libjni_bridge.so" "$JNI_LIBS_DIR/$abi/"
done

echo "--- All Done! Android assets ready in $JNI_LIBS_DIR ---"
