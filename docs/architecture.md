# Audio engine architecture

- Playback queue, timeline and device output: `zig/src/queue.zig`, `engine.zig` and `ring.zig`.
- DSP and loudness: `zig/src/dsp.zig` and `loudness.zig`.
- FFmpeg decoding, I/O and cast remux: `zig/src/decoder.zig`, `file_io.zig`, `stream_decoder.zig` and `cast.zig`.
- Fabric transport and synchronization: `zig/src/fabric.zig`, `protocol.zig` and `transport.zig`. Consumers inject clock estimates through `protocol.Clock`; JNI retains the identity clock.
- Android JNI: `zig/src/jni.zig`. The JVM method names, 32-byte status buffers and MFD1 metadata format are stable. `tools/jni-abi.txt` lists the required exports.
- Desktop C ABI: `zig/include/foundation_audio.h` and `zig/src/root.zig`.

The device backend uses miniaudio. FFmpeg remains a separate dynamically linked dependency. See [FFmpeg distribution](../zig/FFMPEG-NOTICE.txt) for source, build and license details.

Android consumers invoke `buildAndroidNative` and package the shared libraries in `jniLibs/<abi>` plus the assets under `build/generated/audioAssets`. `tools/verify-native.py` checks JNI exports, FFmpeg linkage, ELF alignment and build provenance.

AI and karaoke inference are disabled. The compatibility methods return Off or no analysis data.

With Crossfade off, playback keeps the decoder's sample rate through timing, queue buffering
and DSP. Tracks at different rates drain before the device backend is reconfigured.
With Crossfade on, queued tracks are converted to a common 384 kHz mixing clock so tracks
with different source rates can overlap. The device backend can adapt either clock to the
hardware route. The manual-render C API maintains its documented 48 kHz clock.
