# Spatial audio: reference and validation boundaries

The spatial coordinate basis follows SOFA: +X front, +Y left, +Z up. An
active head orientation maps head-local to world directions; rendering in
head space uses its inverse. Object metadata uses media time. A head-pose
consumer instead samples the predicted monotonic presentation time, with
device delay and graph latency accounted for once each. A missing or stale
head-pose feed is a fixed pose, not a claim of headset tracking.

## Reference sources

| Source | Use and limits |
| --- | --- |
| [AOM Open Audio Renderer](https://github.com/AOMediaCodec/oar) / [libiamf](https://github.com/AOMediaCodec/libiamf) | Renderer/layout oracle and IAMF decoder/conformance oracle, respectively. Source uses BSD-3-Clause-Clear with separate AOM patent terms. Pin an exact reference revision and compatible vectors; the vectors are not vendored here. |
| [EBU ADM Renderer](https://github.com/ebu/ebu_adm_renderer) / [libear](https://github.com/ebu/libear) | Separate renderers for validating speaker layouts and ADM gain behavior. EAR Python is BSD-3-Clause-Clear; libear is Apache-2.0 with documented feature limits. |
| [Spatial Audio Framework](https://github.com/leomccormack/Spatial_Audio_Framework/blob/master/LICENSE.md) | Core modules are ISC; some optional modules are GPLv2. Check the source-level terms of any code actually reused. |
| [OpenJOC](https://github.com/chyinan/OpenJOC/tree/366fc10a744cb4244b66611d295758832ec3fa19) | Apache-2.0. Reconstruction-basis rows are not automatically authored object PCM. In particular, consult the binding contract in `openjoc-scene` before associating OAMD IDs or metadata. The pinned FFmpeg public AC-3/E-AC-3 decoder does not expose a JOC reconstruction basis. |
| [TrueHDD](https://github.com/truehdd/truehdd/tree/e004cb7965c6d8ac79a3a59484650f8f789291d9) | Apache-2.0. The TrueHD crate exposes up to 16 labeled PCM lanes per access unit, OAMD payloads, and duplicate/gap timing. `oamd` is a separate dependency. Presence of a payload or an ISF flag does not prove a supported mapping to discrete object signals. |

These are reference and test sources, not bundled implementations. Keep
software terms, codec patent scope, and individual HRIR/vector licenses
separate. If a reference is adapted rather than only compared, retain the
required source notices and attribution.

## Device and codec verification

* Ordinary FFmpeg PCM playback is not evidence of Atmos or IAMF object
  support. A decoder fixture must compare both PCM samples and timestamped
  scene metadata, including unsupported modes, stream parameters, layouts,
  seek, EOF/flush, and discontinuities. Validate independent track state
  around dual-track transitions.
* Compare negotiated output format at the callback, backend native/internal
  format, and advertised capabilities separately. Do not infer a physical
  route or speaker layout from a channel count alone. Use headphone
  binaural rendering or platform spatialization, not both.
* [Apple Core Motion](https://developer.apple.com/documentation/coremotion/cmheadphonemotionmanager)
  provides headphone motion updates on supported combinations.
  [AOSP Sensor.TYPE_HEAD_TRACKER](https://android.googlesource.com/platform/frameworks/base/+/refs/heads/main/core/java/android/hardware/Sensor.java)
  is typically unavailable to ordinary apps; capability-test on the actual
  device. [Windows spatial-audio object APIs](https://learn.microsoft.com/en-us/windows/win32/coreaudio/render-spatial-sound-using-spatial-audio-objects)
  expose a system renderer, not proof of an application-level raw pose feed.
* For live validation, record configured and actual device layout, a
  per-channel identification stimulus, underruns, and the presented media
  timestamp across pause/resume, seek, device change, and a two-track
  transition. Repeat SyncPlay with an unmodified group peer and Sing on/off.

## Running the optional public IAMF conformance cases

With Zig pinned by `.zig-version` and the pinned shared FFmpeg built with
`tools/ffmpeg-audio-config.json` (including the IAMF demuxer):

```sh
fixture_dir="$(python3 tools/fetch-iamf-conformance.py /tmp/fa-iamf-fixtures)"
FA_IAMF_CONFORMANCE_DIR="$fixture_dir" \
  LD_LIBRARY_PATH="/path/to/ffmpeg/lib" \
  zig build integration -Dffmpeg=/path/to/ffmpeg
```

Fetching fixtures is explicit; an ordinary build does not download or bundle
them. The Opus WAV oracle is uncompressed source audio, so waveform error from
lossy coding is not a decoder conformance mismatch by itself. Check exact
sample duration/trim, codec-decoded reference PCM where available, and the
published signal comparison separately.
