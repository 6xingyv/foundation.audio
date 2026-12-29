#ifndef FOUNDATION_AUDIO_H
#define FOUNDATION_AUDIO_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
/* Inference runs on its own worker. On success the engine owns the context. */
typedef struct {
    void *context;
    bool (*infer)(void *, const float *spectrogram, float *stems, bool reset);
    void (*close)(void *);
} fa_separator_model;
typedef struct {
    uint64_t media_time_us, graph_frame, render_time_ns, generation;
    uint32_t sample_rate, latency_frames;
    uint64_t presentation_time_ns;
} fa_presentation_clock;
#ifdef __cplusplus
extern "C" {
#endif
typedef struct fa_engine fa_engine;
typedef struct {
    uint64_t position_ms, duration_ms;
    uint32_t paused;
    float speed; /* nominal transport rate, zero while paused/stopped */
    uint64_t generation;
} fa_playback_status;
/* Optional, active-lane-only counters since the separator was allocated.
 * Counters wrap modulo 2^32; queue depths are instantaneous, not cumulative.
 * Non-real-time control query: do not call it from a source/model callback. */
typedef struct {
    uint32_t graph_latency_frames, input_dropped_frames, output_dropped_frames;
    uint32_t inference_failures, fallback_frames, expired_frames;
    uint32_t input_waiting_frames, output_waiting_frames, last_inference_us;
} fa_separator_stats_v1;
bool fa_engine_separator_stats_v1(fa_engine *engine, uint32_t lane, fa_separator_stats_v1 *output);
uint32_t fa_abi_version(void);
/* A headless engine is driven by fa_engine_render, at 48kHz stereo float32.
 * Concurrent manual render/control that cannot acquire the render lane writes
 * silence rather than blocking. Device-backed engines render automatically.
 * Stop publishing new calls before destroying a handle. Calls admitted before
 * close drain; no call may use a stale handle after destroy returns. */
fa_engine *fa_engine_create(bool headless);
void fa_engine_destroy(fa_engine *engine);
bool fa_engine_play(fa_engine *engine, const char *utf8_path);
/* Descriptors are duplicated; the caller retains ownership. Seekable readers
 * have independent logical cursors. The descriptor's current offset is the
 * start of the media object on Unix; reads leave that kernel offset unchanged.
 * Windows CRT descriptors address whole files starting at byte zero. */
bool fa_engine_play_fd(fa_engine *engine, int fd);
typedef struct {
    void *context;
    /* Positive byte count, 0 at EOF, or a negative value for errors.
     * Callbacks must not synchronously invoke engine control APIs. */
    int (*read_at)(void *, int64_t offset, uint8_t *buffer, int count);
    /* Length in bytes, or -1 when unknown. */
    int64_t (*get_size)(void *);
    /* Thread-safe and nonblocking. Must wake outstanding read_at/get_size calls. */
    void (*cancel)(void *);
    /* Called once after all reads have returned. */
    void (*close)(void *);
} fa_source;
/* The presentation clock maps one presented media sample to graph frames and
 * the monotonic backend clock. No point is available before audio is rendered. */
bool fa_engine_presentation_clock(fa_engine *, fa_presentation_clock *);
/* Actual PCM overlap, after graph delay. 1 = conventional crossfade,
 * 2 = planned AutoMix; the backend clock quality is separate (0 =
 * render-only, 1 = backend queue estimate). No output when unavailable. */
typedef struct {
    uint64_t outgoing_us, incoming_us, render_time_ns, presentation_time_ns;
    uint64_t observed_time_ns, generation, next_transition_id;
    float progress;
    uint32_t mode, device_clock, reserved;
} fa_presented_overlap_point_v1;
bool fa_engine_presented_overlap_v1(fa_engine *, fa_presented_overlap_point_v1 *);
/* Negotiated output snapshot. Complete callback format is distinct from
 * backend-stream format, confirmed system mix and verified endpoint. An
 * unknown/stale/headless snapshot is not reported as a physical device. */
enum {
    FA_OUTPUT_MAP_CAPACITY = 32, FA_OUTPUT_FORMAT_CAPACITY = 64,
    FA_OUTPUT_SYSTEM_MIX_KNOWN = 1u, FA_OUTPUT_ENDPOINT_KNOWN = 2u,
    FA_OUTPUT_ADVERTISED_KNOWN = 4u,
    FA_OUTPUT_DEVICE_UNKNOWN = 0, FA_OUTPUT_DEVICE_VIRTUAL = 1,
    FA_OUTPUT_DEVICE_SPEAKERS = 2, FA_OUTPUT_DEVICE_HEADPHONES = 3,
    FA_OUTPUT_DEVICE_DIGITAL = 4, FA_OUTPUT_DEVICE_LINE = 5,
    FA_OUTPUT_CHOICE_EXPLICIT = 0, FA_OUTPUT_CHOICE_VERIFIED_ENDPOINT = 1,
    FA_OUTPUT_CHOICE_STEREO_FALLBACK = 2,
    FA_OUTPUT_ENCODING_UNKNOWN = 0, FA_OUTPUT_ENCODING_U8 = 1,
    FA_OUTPUT_ENCODING_S16 = 2, FA_OUTPUT_ENCODING_S24 = 3,
    FA_OUTPUT_ENCODING_S32 = 4, FA_OUTPUT_ENCODING_F32 = 5,
    FA_OUTPUT_LAYOUT_AUTO = 0, FA_OUTPUT_LAYOUT_MONO = 1,
    FA_OUTPUT_LAYOUT_STEREO = 2, FA_OUTPUT_LAYOUT_5_1 = 3,
    FA_OUTPUT_LAYOUT_7_1 = 4, FA_OUTPUT_LAYOUT_5_1_4 = 5,
    FA_OUTPUT_LAYOUT_7_1_4 = 6,
    FA_OUTPUT_CHANNEL_UNKNOWN = 0, FA_OUTPUT_CHANNEL_MONO = 1,
    FA_OUTPUT_CHANNEL_FRONT_LEFT = 2, FA_OUTPUT_CHANNEL_FRONT_RIGHT = 3,
    FA_OUTPUT_CHANNEL_FRONT_CENTER = 4, FA_OUTPUT_CHANNEL_LFE = 5,
    FA_OUTPUT_CHANNEL_BACK_LEFT = 6, FA_OUTPUT_CHANNEL_BACK_RIGHT = 7,
    FA_OUTPUT_CHANNEL_FRONT_LEFT_OF_CENTER = 8, FA_OUTPUT_CHANNEL_FRONT_RIGHT_OF_CENTER = 9,
    FA_OUTPUT_CHANNEL_BACK_CENTER = 10, FA_OUTPUT_CHANNEL_SIDE_LEFT = 11,
    FA_OUTPUT_CHANNEL_SIDE_RIGHT = 12, FA_OUTPUT_CHANNEL_TOP_CENTER = 13,
    FA_OUTPUT_CHANNEL_TOP_FRONT_LEFT = 14, FA_OUTPUT_CHANNEL_TOP_FRONT_CENTER = 15,
    FA_OUTPUT_CHANNEL_TOP_FRONT_RIGHT = 16, FA_OUTPUT_CHANNEL_TOP_BACK_LEFT = 17,
    FA_OUTPUT_CHANNEL_TOP_BACK_CENTER = 18, FA_OUTPUT_CHANNEL_TOP_BACK_RIGHT = 19
};
typedef struct {
    uint32_t rate, channels, encoding, map_known;
    uint8_t channel_map[FA_OUTPUT_MAP_CAPACITY];
} fa_output_pcm_info;
typedef struct { fa_output_pcm_info pcm; uint32_t exclusive; } fa_output_advertised_info;
typedef struct {
    int64_t presentation_delay_ns; /* -1 if not measured */
    uint32_t route_generation, kind, layout_choice, flags, advertised_count, reserved;
    fa_output_pcm_info callback, backend_stream, system_mix, verified_endpoint;
    fa_output_advertised_info advertised[FA_OUTPUT_FORMAT_CAPACITY];
    char backend_name[32], device_name[256];
} fa_output_info;
/* This record is also copied byte-for-byte into the JNI direct buffer. */
#if defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(fa_output_info) == 3840 && offsetof(fa_output_info, advertised) == 224 &&
              offsetof(fa_output_info, backend_name) == 3552, "Unexpected output wire layout");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(fa_output_info) == 3840 && offsetof(fa_output_info, advertised) == 224 &&
               offsetof(fa_output_info, backend_name) == 3552, "Unexpected output wire layout");
#endif
/* Control-thread only. False leaves the output untouched. */
bool fa_engine_output_info(fa_engine *, fa_output_info *);
/* AUTO or an ordered layout override. Zero rate preserves callback rate; a
 * nonzero different rate is rejected until the engine supports live re-rate. */
bool fa_engine_set_output_layout(fa_engine *, uint32_t layout, uint32_t requested_rate);
bool fa_engine_set_output_channels(fa_engine *, const uint8_t *channel_map,
                                   size_t count, uint32_t requested_rate);
/* Install a preconverted FAHRIR01 bank on an approved software-headphone
 * route. Input borrowed only during call; size zero disables. */
bool fa_engine_set_headphone_hrir(fa_engine *, const uint8_t *bank, size_t size);
/* Select the compact measured HRTF (analytic fallback outside 32–96 kHz) after
 * approving a software headphone route. Same guards as a supplied bank. */
bool fa_engine_use_builtin_headphone_hrir(fa_engine *);
/* Fixed-pose, verified WASAPI/CoreAudio stereo headphones only. The getter:
 * 0 no output, 1 ineligible, 2 eligible, 3 armed (not rendering wet), 4 rendering wet. */
bool fa_engine_desktop_headphones_v1(fa_engine *, bool enabled);
uint32_t fa_engine_desktop_headphone_status_v1(fa_engine *);
/* Synthetic diffuse return only for software binaural output. [0,1], default off. */
void fa_engine_set_room_tail_strength(fa_engine *, float strength);
/* Load the exact offline-converted Annex A.1 coefficient asset while no
 * decoder borrows it. Input is borrowed only for this call; NULL + 0 clears.
 * Success is NOT evidence of JOC decoding for a particular stream. */
bool fa_engine_prepare_joc_asset(fa_engine *, const uint8_t *asset, size_t size);
/* Head-pose source control (non-render thread). Only select SOFTWARE_HEADPHONES
 * after the host confirms a headphone route and opts this output out of OS
 * spatialization. An unclassified or system-spatialized route never enables
 * the software renderer. Supply a calibrated Apple basis only for native Apple
 * input; other platforms use external or fixed pose.
 * Enable/reconfigure after route changes, or configure UNCLASSIFIED on loss.
 * The platform may show its motion permission prompt after explicit enable.
 * No bits here promise that a track is rendered in a spatial graph. */
enum {
    FA_POSE_ROUTE_UNCLASSIFIED = 0,
    FA_POSE_ROUTE_SYSTEM_SPATIALIZED = 1,
    FA_POSE_ROUTE_SOFTWARE_HEADPHONES = 2,
    FA_POSE_SOURCE_FIXED = 0,
    FA_POSE_SOURCE_EXTERNAL = 1,
    FA_POSE_SOURCE_APPLE_HEADPHONES = 2,
    FA_POSE_CAP_EXTERNAL = 1u << 0,
    FA_POSE_CAP_APPLE_BRIDGE_BUILT = 1u << 1,
    FA_POSE_CAP_APPLE_HEADPHONE_AVAILABLE = 1u << 2,
    FA_POSE_CAP_TRACKING_FRESH = 1u << 3,
    FA_POSE_CAP_SOFTWARE_HEADPHONES = 1u << 4
};
typedef struct {
    float sofa_to_native_w, sofa_to_native_x, sofa_to_native_y, sofa_to_native_z;
    uint32_t attitude_is_world_to_head; /* 0=active head-to-world, 1=inverse */
} fa_apple_pose_calibration;
uint64_t fa_engine_head_pose_monotonic_ns(void);
uint32_t fa_engine_head_pose_capabilities(const fa_engine *);
bool fa_engine_head_pose_configure(fa_engine *, uint32_t route, uint32_t source,
                                  const fa_apple_pose_calibration *apple_calibration);
/* Use the above monotonic epoch. SOFA axes: +X front, +Y left, +Z up;
 * w,x,y,z rotates head coordinates to world coordinates. */
bool fa_engine_head_pose_push(fa_engine *, uint64_t monotonic_ns, float w, float x, float y, float z);
bool fa_engine_head_pose_recenter(fa_engine *);
void fa_engine_head_pose_clear(fa_engine *);
bool fa_engine_separator(fa_engine *, const fa_separator_model *);
// Paired AutoMix mode takes two independent model contexts, lanes 0 and 1.
bool fa_engine_automix_separator(fa_engine *, uint32_t lane, const fa_separator_model *);
/* Transpose both decks by -6..+6 semitones without changing their media clocks. */
bool fa_engine_sing_pitch(fa_engine *engine, int32_t semitones);
bool fa_engine_stem_gain(fa_engine *, uint32_t stem, float gain);
/* Published software graph latency; excludes backend/device buffering. */
uint32_t fa_engine_processing_latency_ms(const fa_engine *);
// Per track: BPM x100 (0 keeps native tempo), key, beat time, cue time in ms.
bool fa_engine_mix_hints(fa_engine *, const int32_t hints[8]);
// The ninth value is the outgoing handoff point in ms, or 0 to follow EOF.
bool fa_engine_mix_plan(fa_engine *, const int32_t hints[9]);
// The tenth value is the accompaniment ratio x10000 (zero for native tempo),
// plus 100000 for a bass swap, 200000 for a percussion bridge, 300000 for
// a drum loop, or 400000 for a quiet intro. A drum loop uses the incoming
// beat field for its period in ms.
bool fa_engine_mix_plan_v2(fa_engine *, const int32_t hints[10]);
bool fa_engine_prepare_source(fa_engine *, const fa_source *, bool seekable, uint64_t duration_ms);
/* The nonzero ID identifies one preparation. It is presented with the new
 * source's PCM after the graph delay, independently of queue index changes. */
bool fa_engine_prepare_transition_path(fa_engine *, const char *path, uint64_t id, const int32_t hints[10]);
bool fa_engine_prepare_transition_source(fa_engine *, const fa_source *, bool seekable, uint64_t duration_ms,
                                         uint64_t id, const int32_t hints[10]);
/* False if the decoder already committed this preparation. */
bool fa_engine_cancel_prepared_transition(fa_engine *, uint64_t id);
uint64_t fa_engine_presented_transition(fa_engine *);
bool fa_engine_play_path(fa_engine *, const char *path, bool paused);
/* Starts asynchronous probing and decoding. All callbacks are required. The
 * engine copies the table and owns its context on success. To seek, replace
 * the source. For sequential input use a stream at the desired position or
 * request a decode skip via seek_ms. start_ms is the absolute playback position. */
bool fa_engine_play_source(fa_engine *, const fa_source *, bool seekable,
                           uint64_t start_ms, uint64_t seek_ms, uint64_t duration_ms, bool paused);
/* Opt-in retained sources. The fa_source table and v1 semantics are unchanged.
 * On true, transfer context ownership to Foundation until close; cancel and
 * close can happen on a separate worker even after stop/seek/replacement or
 * Engine destruction returns. close is called once after cancel and all
 * reads have returned. On false, the caller still owns the context and no
 * callback was started. Use heap/retained callback state, do not call an Engine
 * from these callbacks, and keep this shared library and callback code loaded
 * for process lifetime. Admission may fail while other sources are retiring.
 * cancel retains its v1 thread-safe/prompt contract; an uncooperative callback
 * does not permit destroying memory it still uses. */
bool fa_engine_play_source_v2(fa_engine *, const fa_source *, bool seekable,
                             uint64_t start_ms, uint64_t seek_ms, uint64_t duration_ms, bool paused);
bool fa_engine_prepare_transition_source_v2(fa_engine *, const fa_source *, bool seekable,
                                           uint64_t duration_ms, uint64_t id, const int32_t hints[10]);
/* 0 stopped, 1 playing, 2 paused, 3 buffering. */
uint32_t fa_engine_state(fa_engine *);
bool fa_engine_source_failed(fa_engine *);
void fa_engine_pause(fa_engine *engine, bool paused);
bool fa_engine_stop(fa_engine *engine);
bool fa_engine_seek(fa_engine *engine, int64_t milliseconds);
/* App-only post-mix linear attenuation (0 = mute, 1 = unity). Does not alter
 * the operating system volume, playback timing, or analysis levels. */
bool fa_engine_set_output_gain(fa_engine *engine, float gain);
void fa_engine_render(fa_engine *engine, float *stereo, size_t frames);
void fa_engine_status(fa_engine *engine, fa_playback_status *output);
/* Read-only stereo output energy. Capture allocates nothing and never changes PCM. */
typedef struct { float low, mid, high; uint32_t sequence; } fa_spectrum_power;
bool fa_engine_spectrum(fa_engine *engine, fa_spectrum_power *output);
/* Normalized FFT shares for visualization. Call off the audio thread. */
bool fa_engine_visual_spectrum(fa_engine *engine, fa_spectrum_power *output);
bool fa_engine_add_path(fa_engine *engine, const char *utf8_path);
bool fa_engine_add_fd(fa_engine *engine, int fd);
bool fa_engine_clear_queue(fa_engine *engine);
bool fa_engine_select(fa_engine *engine, int32_t index);
int32_t fa_engine_queue_index(fa_engine *engine);
bool fa_engine_move(fa_engine *engine, int32_t from, int32_t to);
bool fa_engine_next(fa_engine *engine, bool previous);
/* 0: once, 1: list loop, 2: single loop, 3: shuffle */
bool fa_engine_mode(fa_engine *engine, uint32_t mode);
bool fa_engine_crossfade(fa_engine *engine, uint32_t milliseconds, bool soundstage);
void fa_engine_equalizer(fa_engine *engine, uint32_t settings);
bool fa_engine_album_replay_gain(fa_engine *engine, bool album);
bool fa_engine_replay_gain(fa_engine *engine, bool enabled);
/* NaN explicitly selects unity gain, suppressing embedded ReplayGain tags. */
bool fa_engine_queue_gain(fa_engine *engine, int32_t index, float db);
bool fa_engine_silence(fa_engine *engine, bool enabled, float threshold_dbfs, uint32_t minimum_ms);
float fa_engine_rms(fa_engine *engine);
/* Last failure, or an empty static string. No allocation or ownership transfer. */
const char *fa_engine_error(fa_engine *engine);
#ifdef __cplusplus
}
#endif
#endif
