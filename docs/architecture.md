# Audio engine architecture

- Playback orchestration and queue ownership live in `zig/src/engine.zig`, `queue.zig` and `ring.zig`.
- `zig/src/graph/` contains the node and port contracts, compiler, buffer pool, runtime and presentation clock.
- `zig/src/nodes/` contains FFmpeg decoding, resampling, DSP, separation, time stretching and the playback graph assembly.
- `zig/src/transition/` contains Crossfade and AutoMix scheduling. The transition mixer in `nodes/transition.zig` writes the final PCM.
- `zig/src/output/` contains the device contract and the miniaudio adapter.
- Fabric transport and synchronization: `zig/src/fabric.zig`, `protocol.zig` and `transport.zig`. Consumers inject clock estimates through `protocol.Clock`; JNI retains the identity clock.
- Android JNI: `zig/src/jni.zig`. The JVM method names, 32-byte status buffers and MFD1 metadata format are stable. `tools/jni-abi.txt` lists the required exports.
- Desktop C ABI: `zig/include/foundation_audio.h` and `zig/src/root.zig`.

The device backend uses miniaudio. FFmpeg remains a separate dynamically linked dependency. See [FFmpeg distribution](../zig/FFMPEG-NOTICE.txt) for source, build and license details.

Android consumers invoke `buildAndroidNative` and package the shared libraries in `jniLibs/<abi>` plus the assets under `build/generated/audioAssets`. `tools/verify-native.py` checks JNI exports, FFmpeg linkage, ELF alignment and build provenance.

The output device provides the playback clock. The graph compiler propagates its format upstream
and inserts sample-rate and channel conversion where formats differ. The manual-render C API uses a 48 kHz clock.
