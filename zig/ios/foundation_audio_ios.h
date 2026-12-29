#ifndef FOUNDATION_AUDIO_IOS_H
#define FOUNDATION_AUDIO_IOS_H
#include "foundation_audio.h"

#ifdef __cplusplus
extern "C" {
#endif

/* iPhoneOS device builds only. On the host's serialized control lane, park
 * RemoteIO synchronously while retaining the current queue, decode buffers,
 * media position and program. Use for system interruptions, route loss or
 * before deactivating AVAudioSession; regular user pause should use
 * fa_engine_pause and let the existing fade run. After audio-session
 * activation, resume with fa_engine_pause(engine, false). Never call from
 * a render, source, or inference callback. False means not admitted. */
bool fa_ios_engine_pause_and_quiesce(fa_engine *engine);

enum {
    FA_IOS_TRANSPORT_MEDIA_READY = 1u,
    FA_IOS_TRANSPORT_PRESENTATION_READY = 2u,
    FA_IOS_TRANSPORT_OUTPUT_QUIESCENT = 4u,
    FA_IOS_TRANSPORT_SOURCE_FAILED = 8u,
    FA_IOS_TRANSPORT_REMOTE_RANGE = 16u,
    FA_IOS_TRANSPORT_REMOTE_SEQUENTIAL = 32u,
    FA_IOS_TRANSPORT_LOCAL_REOPEN = 64u
};
typedef struct {
    fa_playback_status playback;
    uint64_t media_revision; /* Per source replacement/seek/stop, not pause. */
    uint32_t state;          /* Same values as fa_engine_state. */
    uint32_t flags;
} fa_ios_transport_status_v1;
#if defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(fa_ios_transport_status_v1) == 48 &&
              offsetof(fa_ios_transport_status_v1, flags) == 44, "Unexpected iOS status wire layout");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(fa_ios_transport_status_v1) == 48 &&
               offsetof(fa_ios_transport_status_v1, flags) == 44, "Unexpected iOS status wire layout");
#endif
/* Non-blocking, device engines only. Call on the serialized host control
 * lane; false leaves output untouched. MEDIA_READY confirms this revision
 * has produced real playable PCM/a scene packet; requested position alone
 * is not proof of readiness. PRESENTATION_READY additionally means a native
 * render point exists for playback.generation, not speakers-at-this-instant.
 * OUTPUT_QUIESCENT requires confirmed RemoteIO stop, the latest pause
 * request serviced and no scheduled start; absence can also mean unknown. For ordinary pause,
 * deactivate only if the requested media revision and paused intent still
 * match and this bit is observed. Never resume concurrently with that decision.
 * REMOTE_RANGE/SEQUENTIAL describe the same published playback.generation
 * when known, not a loaded successor. Both absent also covers local media,
 * undecided transport, and a pending transition. LOCAL_REOPEN means a
 * local item came through the prepared worker: seek by reopening the same
 * authorized path, not by using fa_engine_seek on that worker. Range transport does not
 * guarantee that every codec has timestamped seek points. */
bool fa_ios_engine_transport_status_v1(fa_engine *engine, fa_ios_transport_status_v1 *output);

/* One real handoff occurrence and matching native render clock point read
 * together. Initial media time may be exactly zero. Use the same caller/
 * media revision and the expected nonzero transition_id, and dedup it.
 * A pending/cancelled successor, a temporarily inconsistent read or a
 * not-yet-presented generation supplies no event. device_clock: 0 render
 * only, 1 backend queue estimate; neither means an acoustic observation. */
typedef struct {
    uint64_t transition_id, media_revision;
    fa_presentation_clock point;
    uint32_t device_clock, reserved;
} fa_ios_presented_transition_v1;
#if defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(fa_ios_presented_transition_v1) == 72 &&
              offsetof(fa_ios_presented_transition_v1, device_clock) == 64, "Unexpected iOS transition wire layout");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(fa_ios_presented_transition_v1) == 72 &&
               offsetof(fa_ios_presented_transition_v1, device_clock) == 64, "Unexpected iOS transition wire layout");
#endif
bool fa_ios_engine_presented_transition_v1(fa_engine *engine, fa_ios_presented_transition_v1 *output);

/* One typed iOS successor lease. Use the same nonzero preparation ID
 * and active media_revision. UNKNOWN (including replacement) is not a
 * receipt. WITHDRAWING can still race with a scene callback winning the
 * handoff. Only WITHDRAWN proves it cannot become primary; it doesn't undo
 * an already mixed overlap. COMMITTED is sticky decoder/scene promotion,
 * not proof of actual presentation: use the same ID in the accessor above
 * before telling the queue it is current. No legacy cancel bool is proof. */
enum {
    FA_IOS_TRANSITION_UNKNOWN = 0u,
    FA_IOS_TRANSITION_PREPARED = 1u,
    FA_IOS_TRANSITION_WITHDRAWING = 2u,
    FA_IOS_TRANSITION_WITHDRAWN = 3u,
    FA_IOS_TRANSITION_COMMITTED = 4u
};
/* Both non-real-time on the serialized host control lane. Pending means
 * sample again later within a finite caller window, not force a restart. */
uint32_t fa_ios_engine_transition_state_v1(
    fa_engine *engine, uint64_t expected_media_revision, uint64_t transition_id);
uint32_t fa_ios_engine_withdraw_transition_v1(
    fa_engine *engine, uint64_t expected_media_revision, uint64_t transition_id);

/* Positive decoder seek evidence for one paused, not-yet-presented media
 * revision. The first actual queued sample had authoritative ordinary
 * PCM timing at the engine rate. It is not a request echo or acoustic
 * playback. Match requested_ms, native media_revision and generation to
 * the caller's exact seek proposal; persist decoded_position_us, not the
 * requested target on a mismatch. False can mean timing is unknown, the
 * source is sequential/authored, or the renderer already presented it. */
typedef struct {
    uint64_t media_revision, generation, requested_ms, decoded_position_us;
} fa_ios_paused_seek_point_v1;
bool fa_ios_engine_paused_seek_point_v1(fa_engine *engine, fa_ios_paused_seek_point_v1 *output);

/* Single serialized visual meter owner: call after stopping Swift polling
 * when hidden/backgrounded. Our visual-only PCM capture stops at the next
 * graph block. Other meters/audio/capture stay unchanged. */
bool fa_ios_engine_cancel_visual_spectrum_v1(fa_engine *engine);

/* Start or seek a direct HTTP(S) resource supporting standard byte ranges.
 * The URL and optional paired header strings are borrowed during the call
 * and copied only for this source. Use X-Emby-Token for Jellyfin/Emby and
 * X-Plex-Token for Plex. Do not pass a URL containing credentials.
 * Redirects and non-206 responses are
 * refused. The OS supplies trust and ATS policy. True means the retained
 * asynchronous request was accepted, not that playback has started.
 * Use state/status/source_failed on the serialized host control lane. */
bool fa_ios_engine_play_http_range_v1(fa_engine *engine, const char *url,
                                       const char *header_name, const char *header_value,
                                       uint64_t position_ms, uint64_t duration_ms, bool paused);

/* Stock direct Subsonic streaming. sanitized_url is the already-authorized
 * /rest/stream.view original endpoint, with only v/c/f/id/format=raw.
 * This transport alone reconstructs u/s/t; never pass them in the URL or
 * retain those credentials in a public playback/screen/log payload. */
bool fa_ios_engine_play_subsonic_http_range_v1(
    fa_engine *engine, const char *sanitized_url,
    const char *username, const char *salt, const char *token,
    uint64_t position_ms, uint64_t duration_ms, bool paused);

/* The same authenticated source contracts for a prepared successor. An
 * accepted id is not yet a handoff; use fa_engine_presented_transition
 * and fa_engine_presented_overlap_v1. Hints may be null; otherwise pass
 * the existing ten-element Foundation MixPlan wire. */
bool fa_ios_engine_prepare_http_transition_v1(
    fa_engine *engine, const char *url, const char *header_name, const char *header_value,
    uint64_t duration_ms, uint64_t transition_id, const int32_t hints[10]);
bool fa_ios_engine_prepare_subsonic_http_transition_v1(
    fa_engine *engine, const char *sanitized_url, const char *username, const char *salt, const char *token,
    uint64_t duration_ms, uint64_t transition_id, const int32_t hints[10]);

/* Opaque, single-owner direct offer. Constructors copy transient strings
 * under the KMP origin/credential lease and do not start HTTP. They may
 * refuse more than four outstanding offers. Transfer only this handle to
 * the serialized native control lane, never the transient strings. There
 * is no API to read the URL, headers or query back from the offer.
 * Every USE or DISCARD consumes a non-null offer exactly once, even on
 * failure; callers must serialize consumption and never reuse a pointer.
 * Prepare requires a position-zero offer and nonzero transition ID. */
typedef struct fa_ios_direct_offer fa_ios_direct_offer;
fa_ios_direct_offer *fa_ios_direct_offer_http_v1(
    const char *url, const char *header_name, const char *header_value,
    uint64_t position_ms, uint64_t duration_ms);
fa_ios_direct_offer *fa_ios_direct_offer_subsonic_v1(
    const char *sanitized_url, const char *username, const char *salt, const char *token,
    uint64_t position_ms, uint64_t duration_ms);
/* A verified nonzero server origin must match position and the validated
 * protocol URL; the decoder sees a fresh body starting at decoder time zero. */
fa_ios_direct_offer *fa_ios_direct_offer_http_v2(
    const char *url, const char *header_name, const char *header_value,
    uint64_t position_ms, uint64_t duration_ms, uint64_t time_origin_ms);
fa_ios_direct_offer *fa_ios_direct_offer_subsonic_v2(
    const char *sanitized_url, const char *username, const char *salt, const char *token,
    uint64_t position_ms, uint64_t duration_ms, uint64_t time_origin_ms);
/* Optional non-secret account+representation digest pair. Before consuming
 * the offer only; attaching a key performs no network or disk I/O. */
void fa_ios_direct_offer_set_cache_key_v1(fa_ios_direct_offer *offer, const char *key);
bool fa_ios_engine_prepare_direct_offer_v2(
    fa_engine *engine, fa_ios_direct_offer *offer, uint64_t transition_id, const int32_t hints[10], bool require_range);
void fa_ios_direct_offer_discard_v1(fa_ios_direct_offer *offer);
bool fa_ios_engine_play_direct_offer_v1(fa_engine *engine, fa_ios_direct_offer *offer, bool paused);
bool fa_ios_engine_prepare_direct_offer_v1(
    fa_engine *engine, fa_ios_direct_offer *offer, uint64_t transition_id, const int32_t hints[10]);

/* Prepare an app-authorized absolute local file as the asynchronous incoming
 * decoder, not a local output route. Accepts a regular file, not a URL.
 * Set fa_engine_crossfade(engine, 0, false) and pass null hints for no overlap;
 * zero overlap is also available on typed iOS HTTP successors. True does not
 * mean the decoder was ready by EOF. Await the actual transition ID. */
bool fa_ios_engine_prepare_path_transition_v1(
    fa_engine *engine, const char *absolute_utf8_path,
    uint64_t transition_id, const int32_t hints[10]);

/* Direct device playback, same authorization as the range variants. Prefer a
 * verified 206. Only a new load at position zero (or zero-position prepared
 * successor) may accept the initial uncompressed HTTP 200 as a forward-only
 * stream. It is not downloaded to disk. A nonzero load/seek still requires
 * real range support; the host must not turn a sequential slider into an
 * admitted seek. Keep the existing source until user intent is known. */
bool fa_ios_engine_play_http_direct_v1(
    fa_engine *engine, const char *url, const char *header_name, const char *header_value,
    uint64_t position_ms, uint64_t duration_ms, bool paused);
bool fa_ios_engine_play_subsonic_http_direct_v1(
    fa_engine *engine, const char *sanitized_url,
    const char *username, const char *salt, const char *token,
    uint64_t position_ms, uint64_t duration_ms, bool paused);
bool fa_ios_engine_prepare_http_direct_transition_v1(
    fa_engine *engine, const char *url, const char *header_name, const char *header_value,
    uint64_t duration_ms, uint64_t transition_id, const int32_t hints[10]);
bool fa_ios_engine_prepare_subsonic_http_direct_transition_v1(
    fa_engine *engine, const char *sanitized_url,
    const char *username, const char *salt, const char *token,
    uint64_t duration_ms, uint64_t transition_id, const int32_t hints[10]);

/* Optional native 29-tensor Bell separator (no Swift PCM or model callbacks).
 * Runtime means compiled C dependency, not an available/licensed model.
 * STEREO_PROGRAM excludes extended buses; AUTHORED_LANE must not be offered
 * ordinary vocal/pitch controls. READY_GRAPH is a published graph, not
 * evidence that an inference output was actually presented. */
enum {
    FA_IOS_SEPARATOR_RUNTIME = 1u,
    FA_IOS_SEPARATOR_STEREO_PROGRAM = 2u,
    FA_IOS_SEPARATOR_MODELS_BOUND = 4u,
    FA_IOS_SEPARATOR_READY_GRAPH = 8u,
    FA_IOS_SEPARATOR_AUTHORED_LANE = 16u
};
enum {
    FA_IOS_SEPARATOR_OK = 0u,
    FA_IOS_SEPARATOR_RUNTIME_UNAVAILABLE = 1u,
    FA_IOS_SEPARATOR_ASSET_REJECTED = 2u,
    FA_IOS_SEPARATOR_MODEL_UNUSABLE = 3u,
    FA_IOS_SEPARATOR_INSTALL_REJECTED = 4u
};
uint32_t fa_ios_engine_separator_status_v1(fa_engine *engine);
/* Non-real-time, serialized host lane. The authorized exact app resource is
 * borrowed by name during the call. Null unloads only at true native idle;
 * soft pause/active fades keep their alignment history. An already bound
 * exact model is an idempotent success, not a path replacement. */
uint32_t fa_ios_engine_configure_separator_v1(fa_engine *engine, const char *absolute_model_path);
/* Unity/zero always clears; pitch needs no separator. */
bool fa_ios_engine_set_vocal_gain_v1(fa_engine *engine, float gain);
bool fa_ios_engine_set_pitch_v1(fa_engine *engine, int32_t semitones);

/* Hardware/session observations. No route UI strings, raw identifiers or
 * claimed physical speaker timing. AVAudioSession values and negotiated
 * fa_engine_output_info callback format are separate. */
enum {
    FA_IOS_ROUTE_SESSION_ACTIVE = 1u,
    FA_IOS_ROUTE_SINGLE_PORT = 2u,
    FA_IOS_ROUTE_WIRED_HEADPHONES = 4u,
    FA_IOS_ROUTE_BUILTIN = 8u,
    FA_IOS_ROUTE_BLUETOOTH = 16u,
    FA_IOS_ROUTE_AIRPLAY = 32u,
    FA_IOS_ROUTE_DIGITAL = 64u,
    FA_IOS_ROUTE_SYSTEM_SPATIAL_CAPABILITY = 128u,
    FA_IOS_ROUTE_LABELS_KNOWN = 256u,
    FA_IOS_ROUTE_HRTF_CANDIDATE = 512u,
    FA_IOS_ROUTE_HRTF_ARMED = 1024u,
    FA_IOS_ROUTE_HRTF_RENDERING = 2048u,
    FA_IOS_ROUTE_BLUETOOTH_A2DP = 4096u,
    FA_IOS_ROUTE_HEADPHONE_LABELS = 8192u
};
typedef struct {
    uint64_t route_epoch; /* Process-local invalidation token, not route UID. */
    double hardware_sample_rate; /* 0 if unknown, never a preferred rate. */
    int64_t io_buffer_duration_ns, output_latency_ns; /* -1 if unknown. */
    uint32_t ports, output_channels, maximum_output_channels, flags;
    uint8_t channel_map[FA_OUTPUT_MAP_CAPACITY];
} fa_ios_output_route_status_v1;
#if defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(fa_ios_output_route_status_v1) == 80 &&
              offsetof(fa_ios_output_route_status_v1, channel_map) == 48, "Unexpected iOS route wire layout");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(fa_ios_output_route_status_v1) == 80 &&
               offsetof(fa_ios_output_route_status_v1, channel_map) == 48, "Unexpected iOS route wire layout");
#endif
/* Serialized non-RT host lane. The AVAudioSession owner supplies whether its
 * session is active. False leaves output untouched (changed while reading).
 * Engine may be null for a route-only snapshot. */
bool fa_ios_engine_output_route_status_v1(
    fa_engine *engine, bool session_active, fa_ios_output_route_status_v1 *output);
/* Requires a single verified wired FL/FR route and no system spatial
 * capability currently reported; turns off on unknown/multiport routes.
 * The native graph and session must agree. True on enable means armed, not
 * every track uses HRTF. Never activates audio or sets a preferred route. */
bool fa_ios_engine_set_wired_headphones_v1(fa_engine *engine, bool enabled, bool session_active);
/* A2DP includes speakers. The optional UID must come from the user's explicit
 * confirmation of the current Bluetooth media headphone. Exact headphone
 * channel labels also identify a headset. HFP/LE, unknown/mono/multiple ports
 * and system spatialization are never admitted. Tracking is optional and falls
 * back to fixed if the motion source is unsupported or denied. */
bool fa_ios_engine_set_headphones_v2(fa_engine *engine, bool enabled, bool session_active,
                                      const char *confirmed_bluetooth_uid, bool head_tracking);

#ifdef __cplusplus
}
#endif
#endif
