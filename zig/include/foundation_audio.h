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
    float speed;
    uint64_t generation;
} fa_playback_status;
uint32_t fa_abi_version(void);
/* A headless engine is driven by fa_engine_render, at 48kHz stereo float32.
 * Serialize manual render with control calls. Device-backed engines render
 * automatically at the negotiated device rate: never call fa_engine_render on them.
 * Destroy only after all
 * application callers have stopped using the engine. */
fa_engine *fa_engine_create(bool headless);
void fa_engine_destroy(fa_engine *engine);
bool fa_engine_play(fa_engine *engine, const char *utf8_path);
/* Descriptors are duplicated; the caller retains ownership. Seekable readers
 * have independent logical cursors. The descriptor's current offset is the
 * start of the media object on Unix; reads leave that kernel offset unchanged.
 * Windows CRT descriptors address whole files starting at byte zero. */
bool fa_engine_play_fd(fa_engine *engine, int fd);
bool fa_engine_play_stream(fa_engine *engine, int fd, bool paused);
typedef struct {
    void *context;
    /* Positive byte count, 0 at EOF, or a negative value for errors. */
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
bool fa_engine_separator(fa_engine *, const fa_separator_model *);
// Paired AutoMix mode takes two independent model contexts, lanes 0 and 1.
bool fa_engine_automix_separator(fa_engine *, uint32_t lane, const fa_separator_model *);
/* Transpose both decks by -6..+6 semitones without changing their media clocks. */
bool fa_engine_sing_pitch(fa_engine *engine, int32_t semitones);
bool fa_engine_stem_gain(fa_engine *, uint32_t stem, float gain);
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
/* 0 stopped, 1 playing, 2 paused, 3 buffering. */
uint32_t fa_engine_state(fa_engine *);
bool fa_engine_source_failed(fa_engine *);
void fa_engine_pause(fa_engine *engine, bool paused);
bool fa_engine_stop(fa_engine *engine);
bool fa_engine_seek(fa_engine *engine, int64_t milliseconds);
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
