# IAMF decoder boundaries

The public decoder entry points are `Decoder.spatialFormat()`, `readBlock()`,
`iamfHeadphonesMode()` and `seek()` in `nodes/decoder.zig`. A block is a
borrowed lease, not an ownership transfer. The downstream queue copies samples
and keys before the next read, seek or close. Demuxing, packet allocation, codec
work and parameter evaluation are confined to the decode worker. The output
callback consumes bounded scene queue storage. The compatibility `read()` path
uses the speaker graph for objects and then converts rates if necessary. It is
**not** a tracked headphone renderer. Do not alternate the two read modes.

## Supported inputs

* FFmpeg IAMF stream groups: one channel-based element (one layer) or
  scene-based element (mono ACN mapping or projection), one presentation,
  one submix. Codec lanes use FFmpeg LPCM, FLAC, AAC or Opus. Rematrixing,
  resampling, and headphone/scene rendering are not part of the native decode.
  AVUtil's headphone hint is defined only for channel elements. A raw seek
  starts at a temporal boundary and trims to the requested sample, reparsing
  the header and flushing codec state on rewind. MP4 uses demuxer seek and
  preroll. The pinned FFmpeg exposes only one mix parameter per packet; dynamic
  parameters with distinct element/output IDs are rejected rather than silently
  losing one.
* Standalone IAMF v2 advanced sequences: because the pinned FFmpeg IAMF parser
  rejects element type 2, `raw.zig` reads the OBUs from the existing AVIO
  context before container admission. It sets up real FFmpeg PCM codec lanes;
  it does not synthesize samples or infer objects from a channel count. One
  object-only or channel-only presentation, or objects plus one single-layer channel
  bed (Advanced-1/2), one submix, one LPCM configuration, up to 8192 coded
  frames per unit. Validated pair ordering is mapped into the named bed layout.
  Object IDs use the authored element ID (31 bits) and bit 31 for the second
  member of a dual-object stream. Higher IDs are rejected, not truncated.
* Position automation: mono/dual polar (great-circle interpolation) and
  Cartesian 8/16-bit (linear), STEP and INTER_LINEAR. Distances are retained
  in the vector magnitude. The renderer may normalize directions; this is
  not an assertion of OAR distance-rendering equivalence. IAMF supplies no
  object width in these position definitions. Stereo/head-locked/world-locked
  directives are distinguished; object modes 0 and 1 both mean world-locked.
  Mixed headphone policies within one scene cannot share the same router.
* Gain definitions on the raw branch use signed Q7.8 dB, support STEP, LINEAR,
  BEZIER and their implicit-start variants, with a shared timeline for identical
  parameter IDs. Object gains stay in keys; the bed's scalar gain is applied
  to its samples. Parameters can span multiple complete coded frames. Missing
  blocks return to the signalled default. Trim applies to samples and metadata
  together. Animated output is sliced to at most 256 frames with sample-exact
  keys, matching the scene queue. Raw object seek replays from the first
  temporal unit; this is linear in the requested position.

Unsupported inputs fail explicitly. This includes compressed or MP4/fMP4 v2
objects, mixed HOA + object scenes, multiple beds/presentations/submixes,
layer reconstruction, selection among alternatives, conflicting parameter
definitions, non-representable positions at the listener origin, mixed
headphone policies, redundant descriptor copies and unsupported rendering
extensions. Never substitute stream zero or label ordinary PCM as an object
scene. A supported decoder configuration is not a claim of complete IAMF profile
conformance or bit-identical OAR output.

## Validation and provenance

This is an independent Zig implementation based on the
[AOM IAMF v2 specification](https://aomediacodec.github.io/iamf/v2.0.0.html)
and the FFmpeg API. No libiamf implementation source or test media is vendored.
The reference repository has the BSD-3-Clause-Clear license and separate
AOM patent terms; see its [pinned revision](https://github.com/AOMediaCodec/libiamf/tree/67eaf127c78e4ca02f84c187a1511e731a459ad4).
Use the pinned fetch script and integration command in
[spatial-validation.md](../../../../docs/spatial-validation.md).

* 003, 032, 072, 076, 203: stereo and 5.1 against official WAVs, including
  complete frame counts and lossy tolerances. 003 MP4 also checks seek.
* 038, 042, 044, 074: HOA plane identity, order, reconstruction and rewind.
* 800–802, 806–808, 812, 815: raw object planes against the original
  `dialog_clip_stereo.wav` and position trajectories against the official
  fixture definitions, including sample 1536 after seek and omitted blocks.
  The compatibility path also checks all 220500 output frames at 44.1 kHz.
* 900, 903: four objects plus mono or 5.1 bed. All channels of the source
  `sine_1000_4oa_48khz.wav` carry the same sine. The test validates the
  independent sample hash, gain, identity and layout. A separate order test
  checks the coupled-stream permutation; identical signals alone cannot prove
  speaker ordering. These are pre-render tests, not comparisons against the
  reference renderer's binaural waveform.
* 1100: head-locked v2 stereo retains both level-adjusted PCM channels
  and a distinct head-lock directive, rather than inferring ordinary stereo.
