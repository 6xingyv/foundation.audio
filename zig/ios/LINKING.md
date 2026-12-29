# Foundation Audio on iOS (device)

Production playback is the existing Foundation Zig decoder, graph, render
callback, and Core Audio RemoteIO output. No AVPlayer, Kotlin, or Swift PCM
callback is involved. Keep this archive loaded for process lifetime, as the
retained source API can finish closing network contexts after a handle retires.

## Build inputs and output

Use the repository-pinned Zig, an authorized iPhoneOS SDK supplied
explicitly by the builder (not in this repository), a Clang supporting arm64
iPhoneOS, ld64.lld, llvm-ar, llvm-ranlib, llvm-nm, and the FFmpeg Git checkout
at the pinned revision. For example, from Linux/WSL:

    IOS_MIN_VERSION=17.0 bash tools/build-ios-device.sh --development-only \
      /path/to/authorized/iPhoneOS.sdk /path/to/pinned/ffmpeg /path/to/new/output

Compiler overrides: ZIG, IOS_CLANG, IOS_LD, IOS_AR, IOS_RANLIB, IOS_NM,
and IOS_JOBS. The app and every linked archive must use compatible device
deployment targets. This target does not produce a simulator or Mac Catalyst
binary, an SDK, an Xcode project, or a signed app.

The result ios-arm64/include contains foundation_audio.h and the Clang
module map, so import CFoundationAudio needs no Objective-C bridging header.
Add that directory to the app's header/Swift Clang import search path.
Link the archives from ios-arm64/lib in this order:

    libfoundation_audio.a
    libavformat.a
    libavcodec.a
    libswresample.a
    libavutil.a
    -framework AudioToolbox -framework AVFoundation -framework CoreFoundation -framework Foundation -framework CoreMotion -lobjc

These are private development/static-link inputs. The existing replaceable
shared FFmpeg Android/Desktop builds are unchanged. Redistribution needs
a matching FFmpeg source/config and a separate LGPL relinking,
app-distribution and codec review. See https://ffmpeg.org/legal.html.
Do not designate these static archives as a release/distribution product.

## Optional local SwiftPM binary target

The ordered archive output does not need an XCFramework. To provide a local
SwiftPM binary target for the SwiftUI host, run the separate packager:

    python3 tools/package-ios-xcframework.py pack --development-only \
      /path/to/output/ios-arm64 /path/to/Bell/ios/iosApp/AudioLink/Artifacts/CFoundationAudio.xcframework

Set IOS_LIBTOOL if llvm-libtool-darwin is not on PATH. The packager verifies
the recorded FFmpeg source archive, patch, configure files, and hashes of the
five device archives plus C headers. It rejects mixed platforms/arm64e,
a newer minimum OS, unexpected archive formats, modified inputs, or an
existing output. The XCFramework contains only the merged arm64 iPhoneOS
archive and its three C import files, not a simulator, SDK or signing assets.
The build-output provenance is an unsigned consistency record, not a
third-party attestation; retain the ordered output and matching FFmpeg source
archive privately.

Use a SwiftPM binaryTarget named CFoundationAudio with path
Artifacts/CFoundationAudio.xcframework, and declare the local package's
library product in the actual app target of iosApp/*.xcodeproj. The module
map records the Apple framework and Objective-C autolink entries; also keep
those links on the package source/link target. A plain .a slice is linked, not
embedded as a runtime framework. This integration is supported by xcross
v2.3.2's SwiftPM and SwiftUI host path as documented, but this repository has
not proved a device link through xcross. See https://xcross.sh/docs/swiftpm/
and https://xcross.sh/docs/compose-swiftui/. SDK usage is subject to Apple's
SDK license; xcross's ability to run on Linux/WSL is not SDK authorization.

## Optional private CPU separator

The default archive provides playback, pitch and normal AutoMix but has no
LiteRT provider. To compile the native separator, point IOS_LITERT_PREFIX at
an authorized matching iPhoneOS arm64 **static** TensorFlow Lite/LiteRT C
runtime: include/tensorflow/lite/c/c_api.h (and its official included
headers), lib/libtensorflowlite_c.a with its static dependency objects,
and LICENSE. Set IOS_LITERT_ARCHIVE_SHA256 to the approved archive digest.
Do not pass a CocoaPods dynamic framework or device+simulator archive.
Matching official headers and runtime revision are the builder's
responsibility; no source or SDK is fetched by this script.

The optional ordered link adds libtensorflowlite_c.a after the Foundation
and FFmpeg archives, plus -lc++ and -framework Accelerate. The local
XCFramework packer checks each optional runtime archive member, adds it
and its system autolinks, and records the archive/notice hashes. The
provider is CPU-only; no vendor GPU/Metal/CoreML delegation is inferred.

The model is not in this output. Supply the original Bell resource only
where privately authorized (4,902,660 bytes, SHA-256
5c26862181c29cc24d0f39c247910195eaf1fa685451b88748c497dba7b664e5).
Release/redistribution permission is distinct and not established by this
integration. The native adapter verifies the exact bytes and all 29
float32 tensor layouts, shares immutable model bytes, and keeps independent
recurrent state and one interpreter per deck. Tensor copies stay inside
the native C runtime adapter; no tensor or callback crosses Swift/Kotlin. CPU inference/lifetime are on the existing graph
worker, not on CoreAudio. Open models only for actual vocal or planned-stem
demand and retire only once the real native program and its delayed tail
are idle. Read fa_ios_engine_separator_status_v1: a runtime or prepared
model alone is not evidence that an effect was audible. Authored tracks
and unverified wide-bus output must not advertise ordinary vocal/pitch
processing; pitch alone doesn't need a runtime or a model.

## Host contract

Use one serialized non-real-time control owner per engine. Activate the
host's AVAudioSession with the playback category before local sound.
Add UIBackgroundModes = audio if audible playback continues behind the
lock screen. Do not start local audio on foreground/activity transitions
alone or use an active audio session only for remote controls.

* fa_engine_create(false) uses RemoteIO, and fails rather than falling
  back to a silent device. fa_engine_play_path accepts a local path and can
  open paused; fa_engine_seek handles local paths. Never pass an authenticated
  server URL to the local path operation.
* With the session active, fa_ios_engine_output_route_status_v1 reports
  Apple's actual current hardware-rate and channel-count observations and a
  strict labeled map when available. Hardware rate, callback rate, OS
  output latency, I/O buffer duration and Foundation graph latency are
  distinct; don't add them as a sample-accurate timestamp. Display LFE/height
  only from a proved labeled layout; never infer a physical bus from a
  downmix or output requested width.
* fa_ios_engine_set_wired_headphones_v1 can arm the actual built-in HRTF
  and existing room-strength control on one verified wired FL/FR endpoint,
  after activation/reprobe. It reads OS spatial capability and refuses
  ambiguous, multiport, spatial-capable or contradictory routes. Process-
  lifetime notification counters revoke headphone authorization without
  calling a live engine or Apple from the real-time render lane. Reapply
  user intent only after route/spatial/interruption events settle. The
  HRTF can be armed before a currently active scene has adopted it; only
  the reported renderer indicates wet output.
* The existing Core Motion bridge can be compiled with the iPhoneOS SDK.
  Runtime capabilities do not prove that the moving accessory is the
  selected audio endpoint and don't authorize a motion permission prompt.
  RemoteIO's AVAudioSession renderingMode does not attest Apple system
  head tracking. Do not equate A2DP or deviceMotionAvailable with a
  paired headphone route, default to the system result there, and do not
  add a games-only system-spatial bypass. Apple-positioned head tracking
  through AUSpatialMixer is a separate entitlement/target integration;
  this build does not claim that output or personalize Apple spatial
  profiles. A correct production calibration and route association
  are prerequisites for any custom native motion lane.

* Read fa_ios_engine_transport_status_v1 on the serialized non-RT host
  lane. Match the app generation and the native media_revision after load
  or seek. A reported position is an initial clock anchor, not an ack:
  MEDIA_READY requires real decoded playable data for that revision.
  PRESENTATION_READY adds a native render point for playback.generation,
  not evidence of physical speaker time. For a positioned paused load
  or seek, use fa_ios_engine_paused_seek_point_v1 only if the exact seek
  revision has positive decoder timing. Current proof is conservative:
  the first queued, ordinary matching-rate PCM must have a checked PTS
  and a real post-preroll sample; other paths can play without exposing
  paused checkpoint proof. A false result isn't itself a decode error.
  Defer checkpoint writes until a matching render if proof is absent.
  fa_engine_presentation_clock
  falls back to native render time if hardware queue time is not measured.
* For ordinary pause, keep AVAudioSession active until the same media
  revision is still requested paused and OUTPUT_QUIESCENT is observed.
  The worker records Core Audio's IsRunning result after open/stop; a
  logical miniaudio stop or an unobserved pause is not enough. This query
  never waits for the device lock; if no evidence arrives within the
  host's finite polling window, leave the session alone rather than
  cutting the fade or hard-parking an unrelated revision.
* fa_engine_pause is a soft transport pause and parks RemoteIO after fade
  and drain. fa_ios_engine_pause_and_quiesce is a synchronous non-RT command
  for interruptions/route loss/session deactivation; it disarms native
  rendering immediately and retains the program, decoder and position.
  After the host successfully restores the session, resume with
  fa_engine_pause(engine, false). fa_engine_stop clears the active source.
  Treat completed/error states as distinct from user stop.
* The Swift owner registers AVAudioSession route, interruption and service
  reset notifications. On old route loss pause rather than migrating audible
  output unasked. Preserve user pause intent; use Apple's should-resume
  result only if the previous local session was playing and is still current.
  On media-services reset discard the old output, reconstruct configuration
  and wait for an explicit new user playback action. Miniaudio does not own
  category, activation, deactivation or these observers in this iOS build.
  For a confirmed route change, park first, then call
  fa_engine_set_output_layout(engine, FA_OUTPUT_LAYOUT_AUTO, 0) to reprobe
  the output without changing the existing graph rate. Resume only if the
  session is active, the change succeeded, and playback is still wanted.
* fa_ios_engine_play_http_range_v1 uses iOS URLSession and the existing
  retained source/FFmpeg AVIO worker. Use a sanitized direct media URL plus
  X-Emby-Token header for Jellyfin/Emby or X-Plex-Token for Plex, never a
  credential in the Swift URL. Stock Subsonic direct streams use
  fa_ios_engine_play_subsonic_http_range_v1: the sanitized original stream
  URI is reconstructed with u/s/t only inside native NSURLSession.
  A valid byte-range response, 206 with a known resource length, is required.
  The authenticated playback façade must authorize the initial origin. The
  C transport receives that URL; it does not have a second expected origin.
  No redirects, process cookie/cache, ATS bypass, AVPlayer, or full-download
  fallback. A strong ETag, if supplied, pins subsequent ranges. Without one,
  equal resource length cannot detect every version change. Reopen through
  that API with a new position to seek safely.
  The input is non-RT and cancellation/close follow fa_engine_play_source_v2.
  Do not call it with transcodes/CDNs that cannot honor direct byte ranges.
* For a cross-actor handoff, construct a single-use native
  fa_ios_direct_offer_http_v1 or fa_ios_direct_offer_subsonic_v1 inside the
  KMP credential callback. On return keep only its opaque pointer, move
  it to the serialized audio lane, then consume once via
  fa_ios_engine_play_direct_offer_v1 or fa_ios_engine_prepare_direct_offer_v1
  (success or failure consumes it). Discard instead on stale account/track
  or cancelled operation. Nothing connects to the server until Foundation
  opens the accepted decoder source. Do not retain URL/token strings in
  an async Swift task, model, diagnostic or notification.
* Prefer fa_ios_engine_play_http_direct_v1 and
  fa_ios_engine_play_subsonic_http_direct_v1 for a fresh position-zero load.
  When the initial RANGE request returns a clean, identity-coded 200, the
  same response feeds a forward-only native FFmpeg input (256 KiB copied
  body, URLSession suspend/resume backpressure). No random access, retries
  that splice different responses, whole-file disk fallback, or credentials
  in diagnostics. ffmpeg still needs a streamable container (an MP4 with
  metadata at the end may require range support). For nonzero restore/seek
  these direct APIs are range-only; disable random seek when the accepted
  playback generation reports REMOTE_SEQUENTIAL. Do not retry at zero and
  call it a successful restore. A failed transfer signals source error.
* The matching fa_ios_engine_prepare_*_transition_v1 functions use the same
  retained source for the native successor. Their acceptance does not prove
  a crossfade or a promoted track; use the presented overlap/transition ID.
  Keep the device/account generation fence in the KMP-authorized caller.
* For zero-overlap handoff, configure crossfade duration zero first and
  prepare the chosen successor with null hints and an occurrence ID. Local
  successors use fa_ios_engine_prepare_path_transition_v1: the source
  worker predecodes the file as it does HTTP, before the outgoing source
  reaches EOF. Keep the exact existing equal-power crossfade / AutoMix logic
  for nonzero durations. Native events, not acceptance or wall time, commit
  the new occurrence. For a strict native occurrence fence, read
  fa_ios_engine_presented_transition_v1: the ID and render clock are
  a single coherent record, so a render callback cannot supply the old
  ID with the new clock (or the reverse). Its first position can be zero.
  Keep the caller's account and media-source revision association, and
  commit each expected ID only once. Request withdrawal through
  fa_ios_engine_withdraw_transition_v1 and observe the same ID and source
  with fa_ios_engine_transition_state_v1. A callback can win while a
  scene withdrawal is pending: KMP may discard only an exact WITHDRAWN,
  and COMMITTED alone is not a C11 rendered handoff. Don't replace a
  pending native proposal or forcibly restart local audio just to obtain
  an acknowledgment. A genuine externally requested teardown is distinct.
  The existing generic clock and
  overlap accessors remain useful for lyrics/display. A late or invalid
  successor can still reach genuine
  EOF; do not report gapless presentation from admission alone.
  A promoted local prepared item reports LOCAL_REOPEN; for a subsequent
  seek reopen its original validated local path in paused state, then call
  the positioned decoder seek as for a fresh local load. Do not retain or
  reopen a stale route or guessed path.
* Read the existing fa_engine_visual_spectrum only while a visualizer is
  drawable, and call fa_ios_engine_cancel_visual_spectrum_v1 when the host
  removes it. FFT work itself runs on the reader. This also cuts off native
  visual-only capture at the next render block without touching level meters.
