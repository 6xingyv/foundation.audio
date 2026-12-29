# Built-in binaural renderer

The built-in headphone bank uses SADIE II D1 (Neumann KU100), not a
listener's personalized ear measurements. It is a different render path from
a stereo downmix, and never opts in on an unverified device. No BRIR or
third-party application audio is included. See [dataset attribution and
license](../third_party/sadie-ii-model/NOTICE).

## Compact direct response

The 48 kHz asset covers 354 directions on a 32-azimuth, 13-elevation grid,
including two unique poles. Each direction has 96 stereo taps stored as
signed 16-bit coefficients. The offline tool rotates the prepared snapshot
to listener-local (+X front, +Y left, +Z up), finds nearby measurements,
crops a shared time window, tapers the edges, and uses one fixed gain for
both ears and all directions. Measurement timing between the ears is not
independently aligned or reconstructed. At 48 kHz the magnitude shape at
grid nodes differs by 0.71 dB RMS between 0.5–16 kHz versus the same
uncropped reference (relative response floor −40 dB). This is not a
perceptual listening score or an interpolation accuracy bound.

One immutable 135,960-byte resource is linked in each native binary:
407,880 bytes total across three Android ABIs, before ZIP compression. The
control worker owns decoding and sample-rate conversion; the rendering
thread reads only the provisioned immutable coefficients. Four-cell
interpolation wraps in azimuth and converges at the poles; existing FIR
coefficient fades preserve continuous playback. Outside 32–96 kHz the
spherical-head plus parametric pinna fallback remains; it does not use a
corpus or add the built-in early reflections.

## Synthetic early reflections

The software headphone renderer drives six independent first-order wall
returns from object locations, named PCM speaker directions, or a fixed
world-axis FOA projection. It derives fractional delays and gains for a
nominal one-metre source and fixed walls. The returns are grouped onto wall
normals for binaural output instead of convolving each source image
separately. This reduces CPU cost but is an approximation of arrival angle.
Head pose rotates both direct and reflected direction into listener space.

Every wall has a bounded delay and a short low-pass; no feedback or
look-ahead is involved. Delays are relative to the existing direct path,
with typical nonzero reflection arrivals within ~20 ms. The reflection
buffers are reserved ahead of use and cleared on discontinuity. The
optional user-adjustable diffuse late room tail remains a separate stage.
The default early return is quiet and does not slide with the late-room
setting. External FAHRIR01 banks and the dry speaker/Android path do not get
this synthetic addition.

## Stereo PCM output headroom

Ordinary stereo virtualizes two speakers. Correlated samples can sum above
full scale even though the convolution is accurate. After the direct HRTF
and both room returns, stereo PCM on this route uses a linked soft-knee
sample-peak guard. It has no lookahead or added delay, leaves quiet samples
alone outside gain recovery, and preserves the instantaneous ear-to-ear
ratio. It is not a true-peak limiter. Dry PCM and authored scenes bypass it.

For a listening test, verify the active software path, switch off the
optional late tail, and compare the same authored broadband object on the
same headphones. Localization and externalization can vary by listener.

## 48 kHz headphone object scenes

With the built-in grid, object scenes use a 6,018-direction interpolation of
the compact bank. This count includes both poles. It describes lookup density,
not measurement density. Ordinary PCM and user-supplied HRIRs do not enter
this path. The early return uses a symmetric four-bus kernel. The optional
late return follows the existing room strength preference.

For each directional object and non-LFE bed lane, the early send is taken
before the rear correction. The listener-relative unit vector controls a
single peak applied to the direct mono signal before both ear filters. Its
amplitude is proportional to max(0, -x), up to +2 dB directly behind. The
center shifts from 1120 Hz at ear level to 800 Hz at a rear polar offset of
45 degrees. Below ear level the center stays at 1120 Hz. The diffuse signal
bypasses this peak. Every lane owns its filter state, cleared on reuse.
There is no virtual head movement.

Nakamura and Iida (2025), [Applied Acoustics 229, 110370](https://doi.org/10.1016/j.apacoust.2024.110370),
motivated the low-frequency rear cue. The gain cap, Q of 2.35 and directional
interpolation are engineering choices. Their effect on front/back errors with
music has not been established by a listener study.
