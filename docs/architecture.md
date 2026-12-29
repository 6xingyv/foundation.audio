# Audio engine architecture

- Playback orchestration and queue ownership live in `zig/src/engine.zig`, `queue.zig` and `ring.zig`.
- `zig/src/graph/` contains the node and port contracts, compiler, buffer pool, runtime and presentation clock.
- `zig/src/nodes/` contains FFmpeg decoding, resampling, DSP, separation, time stretching and the playback graph assembly.
- `zig/src/transition/` contains Crossfade and AutoMix scheduling. The transition mixer in `nodes/transition.zig` writes the final PCM.
- `zig/src/output/` contains the device contract and the miniaudio adapter.
- Android JNI: `zig/src/jni.zig`. The JVM method names, 32-byte status buffers and MFD1 metadata format are stable. `tools/jni-abi.txt` lists the required exports.
- Desktop C ABI: `zig/include/foundation_audio.h` and `zig/src/root.zig`.

The device backend uses miniaudio. FFmpeg remains a separate dynamically linked dependency. See [FFmpeg distribution](../zig/FFMPEG-NOTICE.txt) for source, build and license details.

Android consumers invoke `buildAndroidNative` and package the shared libraries in `jniLibs/<abi>` plus the assets under `build/generated/audioAssets`. `tools/verify-native.py` checks JNI exports, FFmpeg linkage, ELF alignment and build provenance.

The output device provides the playback clock. The graph compiler propagates its format upstream
and inserts sample-rate and channel conversion where formats differ. The manual-render C API uses a 48 kHz clock.

## Source adaptation and mixing

Input ports use `input_mix` alongside layout, rate and signal type. The default
rejects implicit loss of channels. A neutral stereo edge folds named speakers
before sample-rate conversion. Control ports never use the audio matrix.
The compiled plan identifies external ports with neutral consumers.

Each typed track owns its speaker and optional binaural graphs and its source
clock bridge. The presentation policy selects the headphone route only on an
authorized endpoint. An active separator requests the dry route. The object
renderer pans the authored planes and maps the bed to speakers without HRTF
or room effects. A native multichannel sink keeps its ordered speaker layout
until a stereo input is requested. Stereo processing returns to the named
front pair on such devices.

For AutoMix the engine pulls each track independently at the device rate before
applying the shared schedule. Remote decoders write typed queues and the engine
fills their otherwise unused PCM rings. Presentation metadata follows the DSP
latency so a pre-rendered track is not virtualized twice. The direct scene
callback remains available for playback without these consumers.

For optional object integration tests, set `FA_OBJECT_MUSIC` to a locally
authorized, seekable E-AC-3 JOC song with audio near the start and run
`zig build test integration -Djoc-mode=evaluation` with the evaluation asset
and matching FFmpeg build. The fixture is never bundled.
