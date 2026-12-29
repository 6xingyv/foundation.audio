# Spatial graph and playback runtime

The engine plays named PCM and admitted typed scene streams, with a
separate, unchanged fast path for ordinary stereo. A container or codec tag
alone never confers object-audio capability. Playback selects only a decoder
and rendering contract it can actually satisfy.

| Source and renderer | Status |
| --- | --- |
| Named PCM beds | Interleaved mono, stereo, 5.1, 7.1, 5.1.4, 7.1.4, and custom lane order; width-aware buffers, speaker reorder, rate conversion, and branch delay. Downmix is not implicit. |
| Authored object planes to speakers | Direction/gain/spread metadata in media frames; constant-power adjacent-pair VBAP or positive convex-hull triplets with deterministic projection/nearest fallback; LFE only from a labeled bed. |
| PCM bed or authored object planes to headphones | Explicit software HRTF via an offline-loaded bank at its declared rate. Persistent FIR keyed by object ID; a departing tail gives up its slot only when needed by an active ID. Size is an equal-power direct/diffuse approximation. LFE uses explicit mute or equal-power headphone policy. |
| Ambisonics to speakers | Planar ACN/SN3D order 0–4 spherical sampling. No implicit FuMa/N3D interpretation, no LFE synthesis or optimal decoder claim. |
| Ambisonics to headphones | ACN/SN3D order 0–1 only, through six virtual speaker directions and HRTF. Rejects unsupported orders, rate mismatch and incomplete HRIR angular coverage. |
| Negotiated playback engine | Queries endpoint capabilities, uses a verified advertised layout or a documented stereo fallback, and reopens on the control worker. Explicit named overrides and stream/backend/endpoint snapshots are described in [output route API](output-route-integration.md). |

## Clock, buffers and lifetime

- Plan.pull remains the packed stereo fast path. Conflict-free PCM edges alias
  their input; external PCM is borrowed for the pull. Plan.pullPcm takes
  named PCM. Layouts are ordered speaker identities, not inferred hardware.
  The compiler rejects a wide layout at a legacy stereo kernel or a bypass
  that changes layout.
- Plan.pullSignals / Plan.pullSignalsAt take prepared slots. Each compiled
  source edge runs its spatial adapter inline before downstream PCM; it does
  not enqueue a task or allocate. Keep the adapters, HRIR bank, and borrowed
  audio/metadata alive for the plan/pull. Validate scene blocks before
  publication. Scene media frames may have an unrelated graph-clock origin.
- Plan.pullSignalsAt accepts the first hardware presentation timestamp as
  monotonic nanoseconds and adds compiled graph latency for that source block's
  eventual output. The headphone adapter samples pose in that domain and
  rotates from world to listener coordinates. Missing pose/time means fixed
  identity; contention retains the last sampled pose. Coordinates are SOFA:
  +X front, +Y left, +Z up. Never pass media time or wall time as pose time.
- Plan.resetDelays clears PCM edges and marks the next pull as a discontinuity.
  Object IDs have scene scope; seeks, media gaps and plan replacement do not
  carry previous track convolution history. Select software HRTF explicitly
  for a non-spatialized headphone route to avoid applying spatialization twice.

The pull path does not allocate, lock or wait. Direct FIR and directional
search are a correctness baseline; profile actual banks and object counts on
target hardware before enabling them by default.

## Decoding, output, and transitions

- The FFmpeg demuxer, codec, and compatibility PCM output are separate
  lifecycle owners. A demux probe does not consume fallback audio when
  native admission is declined. Decoder blocks have a sample rate, source
  media-frame origin, frame count, discontinuity marker, and named PCM,
  planar HOA, or authored/validated object payload.
- The worker transfers borrowed decoder output through per-track,
  generation-tagged, bounded SPSC slots before reusing its buffers. The
  callback only borrows immutable slots and releases them after their last
  rendered subspan. A seek retires the old generation; decoder state and
  spatial overlap are reset or reconstructed by the supported seek path.
- A scene track renders its own objects/bed/HOA before the final mixer.
  Crossfade applies to the rendered track outputs; spectrum and RMS tap
  that output, not the unsynchronized source planes. The regular stereo
  AutoMix/stem/EQ path retains its existing semantics. Unsupported
  stereo-only effects do not reinterpret surround or authored object lanes.
  Consecutive native scenes crossfade after spatial rendering. Between the
  ordinary PCM graph and a native scene the engine keeps the source's native
  representation and hands off at EOF, rather than flattening the scene or
  routing ordinary stereo around its DSP. AutoMix or Crossfade requesting an
  overlap across those two pipelines falls back to the EOF handoff and reports
  `incompatible_pipeline`. Scheduling of a normal device period at EOF is
  backend-dependent; this policy does not claim an overlapping mix.
- A named multichannel decoded bed can keep its source rate and exact speaker
  roles all the way to the headphone graph; swr only packs its samples for
  that path. Inputs without reliable labels keep the compatibility path.
  Diagnostics distinguish PCM, authored objects and Ambisonics, as well as a
  speaker or software-headphone destination.
- Actual output layout and rate are negotiated independently of the media
  clock. A device reopen does not itself seek, rebase the playback clock,
  or inherit stale physical-route assertions. Only one callback is allowed
  to render into the live graph; rejected negotiation retains or restores
  a compatible route. See [output route API](output-route-integration.md)
  for manual override and explicit HRTF configuration.
- Head orientation is sampled near presentation time, not on the media
  timeline. Use external, supported native, or fixed pose as documented
  in [head-pose integration](head-pose-integration.md). A software-binaural
  route requires independently confirmed OS spatialization opt-out.

## Capability and test boundaries

Individual codec readmes document their admitted profiles, reference
streams and fallbacks. No generalized Atmos/ISF or AC-4 support follows
from a passing packet, a layout count, or a hardware presence flag.
JOC requires an explicitly loaded, validated numeric coefficient asset;
it returns decoded carrier-local IDs, not original authoring identities.
Not all FFmpeg-supported containers expose all spatial streams.
Tests distinguish reference PCM/metadata comparison, mock endpoint and
transition tests, application-facing API compile checks, cross-compiled
Android libraries, and physical listening/route validation. A mock
six-channel callback is not hardware verification.
