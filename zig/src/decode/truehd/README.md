# TrueHD fourth-presentation decoder

The TrueHD FBA AU/EMDF and OAMD v0 reader parses the start
of a complete packet, checks major-sync CRC, access-unit directory parity and
Evolution parity, and preserves bounds and the original OAMD payload. It does
not authenticate a proprietary protection digest and does not infer a PTS from
the packet's input FIFO clock. Pass the decoded access unit's actual first
media sample into `oamd.parse`; it adds the EMDF offset, local sample offset
and per-block 32-sample offset, retaining the separately authored ramp duration.
Reset the AU parser on seek and require the next major sync.

The metadata reader returns beds, ISF/dynamic counts, element ordinals and
active/position/size/gain/ramp updates. It preserves raw non-primary and
unsupported elements via the caller's payload; it does not claim to apply all
rendering intent (trim, divergence, headphone, screen and bed metadata).
`Program.supportsIndependentMapping` is only a metadata-structure predicate,
not proof of any PCM mapping. Explicitly reject ISF, multiple or distributed
beds for a direct discrete route until an appropriately validated decoder
and renderer are available.

## Native and fallback paths

The native Zig decoder handles both independent and layered 0x31EC
fourth presentations. The major-sync dependency bits select lower substreams.
Each retains its own FIR/IIR and block state. Only the unmatrixed residual
channels from these substreams feed the top-level matrix; applying their
downmix matrices first would corrupt the authored lanes. A missing, overlapping
or discontinuous channel range is an error. It reads bounded restart/timing/permutation state and verifies
segment (where signaled), restart and accumulated lossless integrity; it
reconstructs Huffman residuals, FIR/IIR prediction, 31EC dither, lossless
matrix interpolation, output shifts and signed 24-bit samples.

The typed backend lends planar authored objects plus a labeled bed, or
labeled PCM for CBI, only when the fourth presentation, validated restart,
compressed output width and major sync program agree. For objects it also
requires matching, usable genuine OAMD. Stable plane IDs are OAMD ordinals
within the decode epoch, not guessed from arbitrary channels. It applies
sample-timed gains and ramps and hands real positions and size to the graph.
It declines unsupported scene directives rather than publishing fake positions. The ordinary FFmpeg decode remains conventional
PCM: its pinned `libavcodec/mlpdec.c` stops before the fourth presentation.

For channel-based immersive (CBI) audio, the 10 assignment groups in the
major-sync fourth program define the order: L/R, C, LFE, Ls/Rs, Lb/Rb,
Tfl/Tfr, Tsl/Tsr, Tbl/Tbr, Lw/Rw, LFE2. Only present groups contribute
channels; the resulting count must match the validated restart width. No
automatic mapping from a numeric channel count to objects or speakers occurs.

The worker calls `probeTrueHd()` to prepare an initial lease, without consuming
the compressed packet. A failed initial probe or unsupported graph shape can
still use ordinary `read()` on that same packet. `readBlock()` commits to
native output. Subsequent unsupported changes fail; never switch representation
mid-epoch or invent missing positions. A codec profile alone is not proof of
object capability. Short anonymous raw inputs get an FFmpeg hint only after
an entire FBA access unit passes the structural, CRC and parity checks.

**Late metadata:** Only raw single-stream 48 kHz TrueHD with exactly one
AU per packet can use the bounded leading-bed bridge. Scan at most 64 AUs
and retain at most 2,048 leading samples. Require a matched, labeled native
FFmpeg S32 base frame of up to eight channels per AU, an LFE slot, and an
authored fourth-presentation LFE-only bed plus a genuine OAMD scene. Prefix
packets are replayable on decline. Prefix slices are capped at 160 frames to fit
the 64-slot TrueHD scene queue without expanding other codecs’ queues. Absent or unproven metadata stays on the
conventional path. No sample is assigned an invented object position.

**Scope:** up to 16 PCM lanes, 160 samples per AU and 32 pending timestamped
updates. Verified at 48 kHz. Accept an absent trim element or normal warp
and default global trim without overrides. Preserve parsed custom trim gains,
balances and bypasses, but reject them for graph rendering. ISF explicitly
returns `UnsupportedIsfPresentation`; multiple/distributed beds, alternate
scenes, non-spherical object sizes, unsupported directives, error-protected
blocks, changing programs and mid-AU restarts are not supported.

Native seek on seekable media replays from the origin on the decode worker.
A codec restart alone cannot reconstruct pending OAMD or partially applied
ramps. At the target AU, slice the PCM, bed, planes and per-sample keys at the
same exact source-clock frame and publish a discontinuity. This is O(elapsed
media duration), not a constant-time random-access index. Nonseekable sources
cannot replay. The implementation never scans or allocates on the audio callback.

## Validation

Portable tests run in `zig build test`. For the Linux FFmpeg integration,
put upstream fixtures from [truehdd e004cb7](https://github.com/truehdd/truehdd/tree/e004cb7965c6d8ac79a3a59484650f8f789291d9/truehd/tests/assets)
in a separate directory (no fixture is bundled):

```sh
base=https://raw.githubusercontent.com/truehdd/truehdd/e004cb7965c6d8ac79a3a59484650f8f789291d9/truehd/tests/assets
for file in fba_atmos_obj.mlp fba_atmos_dimtrim.mlp fba_atmos_cbi.mlp fba_2ch.mlp; do
    curl -fSL "$base/$file" -o "$file" || exit 1
done
curl -fSL https://fate-suite.ffmpeg.org/truehd/atmos.thd -o fate.atmos.thd || exit 1
sha256sum *.mlp fate.atmos.thd
```

| Input | SHA-256 |
| --- | --- |
| `fba_atmos_obj.mlp` | `ba9b095c1e1f9efbd962fcc926c56225660c6b225223b19c8b64d13c10c52041` |
| `fba_atmos_dimtrim.mlp` | `e39283e66ad93106137db1d2f8b436ce47167983fbb8bf0de0d300e85de5d3c1` |
| `fba_atmos_cbi.mlp` | `4bb63a8e0e0b2ae86d4dd58a55ace5ec78fd9ff0ceb514c601e0f413ac25b53c` |
| `fba_2ch.mlp` | `9e2fb1d44668d8392989ef4fa859c5cd521adaf632f3d64d2d5ff5a2aa6fe8c5` |
| `fate.atmos.thd` | `020c9b9e67f80de105663af191740f8b60f550107c9f765b632f4cd5efb1c6ab` |

Generate signed 32-bit left-aligned references using the verified upstream
[truehdd 0.8.0](https://github.com/truehdd/truehdd/releases/tag/v0.8.0)
prebuilt executable (truehd 0.9.0; Linux x86-64 musl archive SHA-256
`2962f4e4ca67b56c83b4be1e576512db67e0d58f950636945f5bdd7bae57efe6`).
The pinned decoder applies 0x31EC matrix delta interpolation. This is not
LibTrueHD's verify mode. The reference tool is for validation only,
not an added toolchain or build dependency:

```sh
truehdd decode --presentation 3 --output-path obj-ref fba_atmos_obj.mlp
truehdd decode --presentation 3 --output-path cbi-ref fba_atmos_cbi.mlp
truehdd decode --presentation 3 --output-path dim-ref fba_atmos_dimtrim.mlp
truehdd decode --presentation 3 --output-path fate-ref fate.atmos.thd
ffmpeg -i fate-ref.atmos.audio -f s32le -c:a pcm_s32le fate.s32
ffmpeg -i dim-ref.atmos.audio -f s32le -c:a pcm_s32le dim.s32
ffmpeg -i obj-ref.atmos.audio -f s32le -c:a pcm_s32le obj.s32
ffmpeg -i cbi-ref.caf -f s32le -c:a pcm_s32le cbi.s32
# From the foundation.audio checkout:
FA_TRUEHD_CONFORMANCE_DIR=/path/to/fixtures zig build integration -Dffmpeg=/path/to/ffmpeg
```

The reference PCM SHA-256 values are
`11001dd97006a44b5bccaaafeb04f0a089ad1a7b3781f58362cb62cc814de4ce`
(object), `6f980aacb1cd732875c7aa9a22b6ef98e2a9dc11272dd3fadae1656c1b2f82a9`
(CBI), `2bf6fffb4cabfbb1b1cdfa4331ccace81f94f5534791e0dfa24166edb942f6a6`
(dimtrim), and `70504e73879511c27676c7776621494512a38630555dd39a6228b4b8a8d308bb`
(FATE). PCM was bit-exact for **430,080 signed 24-bit sample values** at
48 kHz, including restarts: 89,600 independent object, 87,040 CBI, 192,000
dimtrim and 61,440 FATE. The first three upstream Atmos inputs (object,
dimtrim, CBI) cover 676 access units: 140/400/136 units, respectively, with
4/11/0 OAMD payloads. For object and dimtrim, observed 1 bed + 15 dynamic
objects and 1 bed + 11 dynamic objects. 37 authored object updates matched
truehdd DAMF at exact sample positions and all available gain, XYZ, size,
active and ramp fields (float coordinates within 2e-6). The seek tests cover
19 targets across the three files, including before first decode, after EOF,
inside an AU and during the 1,536-frame ramp beginning at sample 15,360.
Both successful and declined probes preserve the first conventional packet.

The FATE input adds 128 AUs, 61,395 nonzero samples and a peak magnitude
of 3,363,024 in signed 24-bit units. Its first DAMF event is at sample 1,021.
The typed path uses the genuine FFmpeg 7.1 base bed over **[0, 1021)**, with
zero object planes. From sample 1,021, preserve only the genuine authored
LFE in that same bed layout and publish eleven authored objects. The tests
check the exact boundary, the eleven DAMF positions, gain/size and 1,536
sample ramp, all remaining PCM, four further seeks, a 7.1.4 graph render with 1,024-frame callback pulls,
a reversible successful probe, and a truncated nonseekable stream that has
no metadata and replays 480 frames through the conventional path.

**Limits of the evidence:** the upstream object clip is silent, the CBI clip
has signal only in the front-left channel and dimtrim peaks at only 16 in
signed 24-bit units. FATE is a richer but short example. These checks do not
establish support for all Atmos features, arbitrary streams or rates, long-
distance seek speed, callback deadlines, loudness matching at the transition,
or perceptual quality. They do not replace listening tests.
