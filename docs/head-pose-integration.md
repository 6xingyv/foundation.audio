# Head-pose integration

The pose provider models an active head-to-world quaternion `(w, x, y, z)`
in SOFA axes (+X front, +Y left, +Z up). Audio callbacks query the bounded
snapshot at their projected **presentation** time; media-timestamped object
motion is independent. The provider interpolates the last two samples,
predicts for at most 30 ms and 15 degrees by default, and falls back to the
fixed forward pose after 250 ms or explicit tracking loss. On an atomic
snapshot race it lets the renderer retain its prior pose for that block.

## Route ownership

Software rendering is opt-in. A host must first confirm a headphone output
and that the stream is excluded from the system spatializer. Configure the
session as software headphones only after that confirmation. System-spatial
and unclassified routes never authorize software binaural rendering, and
reject requests to start the motion input. A route change invalidates the old
pose; notify the engine promptly (unclassified is the conservative fallback).
This explicit policy is not automatic detection, nor proof a host selected a
spatial source on a particular track.

## External sources

The C `fa_engine_head_pose_*` functions and Android JNI `AudioEngine` expose
route selection, capabilities, monotonic clock, pose publication, recenter
and clear. Use a serialized, trusted provider off the audio callback. Translate
the timestamp from the sensor/OS clock into the engine monotonic epoch by
comparing those clocks locally; do not assume another device, a wall clock,
or ## Android

[Sensor.TYPE_HEAD_TRACKER](https://developer.android.com/reference/android/hardware/Sensor#TYPE_HEAD_TRACKER)
is typically unavailable to ordinary apps. The optional Android 13+ bridge
only accepts an actual head tracker, never phone rotation or a synthetic pose.
[Spatializer](https://developer.android.com/reference/android/media/Spatializer)
availability notifications do not supply raw head poses.

1. Inspect `AndroidHeadTracker.candidates(sensorManager)`. The list combines
   static and dynamic trackers. Do not choose the first device by default:
   the host must establish which tracker belongs to the active headphones.
2. Only after verifying the stream is not system-spatialized, select
   `AudioEngine.configureHeadPose(SoftwareHeadphones, externalInput = true)`
   and call `AndroidHeadTracker.start(sensorManager, verifiedSensor, handler)`.
   Use a non-render handler. A null handle means no registration. Even a
   successful registration is not proof of fresh data; check
   `HEAD_POSE_CAP_FRESH`. Without a reliable feed, use fixed pose.
3. Close the handle **before** changing the input or output route. Re-check
   association and system spatialization after a route change. Never run
   another external producer concurrently.

[SensorEvent](https://developer.android.com/reference/android/hardware/SensorEvent#values)
supplies a reference-to-head Euler vector (not Euler angles) in right,
forward, up axes. Inverting and transforming to SOFA maps the rotation vector
to `(-y, x, -z)`. The first valid sample, including after a discontinuity,
defines forward. Sample age comes from Android elapsed realtime and is
subtracted from a paired engine monotonic reading. Invalid or stale samples
and clock comparisons spanning over 2 ms are discarded.

On Android API 32+, the bundled Miniaudio AAudio builder requests
[`AAUDIO_SPATIALIZATION_BEHAVIOR_NEVER`](https://developer.android.com/ndk/reference/group/audio#aaudiostreambuilder_setspatializationbehavior)
for Foundation playback, regardless of the software spatial preference (and
again on reopen). It does not set
[`isContentSpatialized`](https://developer.android.com/ndk/reference/group/audio#aaudiostreambuilder_setiscontentspatialized):
the same stream can carry unprocessed PCM or software-binaural PCM, so declaring
all of its content already spatialized would be incorrect. This opts out of the
Android spatializer, not system mixing, sample-rate conversion, vendor DSP,
headset processing, or other audio effects. Older and non-AAudio backends
remain usable but do not attest to opting out.

Bell prewarms the analytic HRIR while stopped if the opened stereo stream
confirms `NEVER`. Prewarming does not authorize a route. Bell enables software
binaural only after identifying the actual verified headphone endpoint at
runtime; native callbacks bypass immediately on device reroute. On a
prepared eligible route, switching dry/binaural changes the render gate
without reopening AAudio. An unavailable stream/route check or an ambiguous
headset stays non-binaural. Spatial content authored for direct stereo remains
direct stereo.

## Windows

[Microsoft Spatial Sound](https://learn.microsoft.com/en-us/windows/win32/coreaudio/spatial-sound)
object APIs render to the system spatializer. They are not treated as a
raw Bluetooth headset motion source. Use a verified external motion
source or fixed pose with confirmed OS bypass; otherwise select the
system-spatialized or unclassified route.

## Apple Core Motion

An Apple SDK build may explicitly enable `-Dapple-head-motion=true` for
iOS/iPadOS 14+ or macOS 14+. Set `-Dapple-sdk="$(xcrun --sdk macosx --show-sdk-path)"`
for macOS, or select the matching iPhoneOS/simulator SDK for that target. The
bridge links Foundation and CoreMotion from the selected SDK. The host app must include a nonempty `NSMotionUsageDescription` in its
Info.plist. The bridge probes motion availability and authorization and will
not start without that purpose string or if access is denied/restricted.
Start only when the user enables headset tracking. The native bridge uses
[CMHeadphoneMotionManager](https://developer.apple.com/documentation/coremotion/cmheadphonemotionmanager),
not phone/device motion, and uses the
[CMLogItem measurement timestamp](https://developer.apple.com/documentation/coremotion/cmlogitem/timestamp)
to translate sample age to the engine epoch. If timestamp epochs do not
match closely enough to estimate sample age, it drops the sample instead
of inventing a position on the engine timeline.

Pass an explicit `fa_apple_pose_calibration` from the host. It describes the
active rotation from SOFA coordinates to the native headphone attitude
basis and whether incoming attitude is active world-to-head (invert before
conversion). The actual transform is `inverse(basis) * active_attitude * basis`.
The first successful sample after start or reconnect sets forward; the
user can recenter again. A device-specific host integration must verify
left/right yaw and pitch on a real supported headset, plus disconnect,
sleep/resume, and denied-permission behavior, before enabling native pose
by default. The bridge does not default to an unverified device matrix.
