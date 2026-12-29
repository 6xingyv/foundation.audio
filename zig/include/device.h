#ifndef FOUNDATION_AUDIO_DEVICE_H
#define FOUNDATION_AUDIO_DEVICE_H
#include <stdint.h>
#include <stdbool.h>
typedef void (*fa_render_fn)(void *user, float *samples, uint32_t frames);
typedef void (*fa_route_wake_fn)(void *user);
/* Private Miniaudio output contract; not part of the engine API/ABI. */
#define FA_OUTPUT_MAX_CHANNELS 32
#define FA_OUTPUT_MAX_ADVERTISED_FORMATS 64
enum fa_output_channel {
    FA_CHANNEL_UNKNOWN, FA_CHANNEL_MONO, FA_CHANNEL_FL, FA_CHANNEL_FR, FA_CHANNEL_FC,
    FA_CHANNEL_LFE, FA_CHANNEL_BL, FA_CHANNEL_BR, FA_CHANNEL_FLC, FA_CHANNEL_FRC,
    FA_CHANNEL_BC, FA_CHANNEL_SL, FA_CHANNEL_SR, FA_CHANNEL_TC, FA_CHANNEL_TFL,
    FA_CHANNEL_TFC, FA_CHANNEL_TFR, FA_CHANNEL_TBL, FA_CHANNEL_TBC, FA_CHANNEL_TBR
};
enum fa_output_encoding { FA_ENCODING_UNKNOWN, FA_ENCODING_U8, FA_ENCODING_S16, FA_ENCODING_S24, FA_ENCODING_S32, FA_ENCODING_F32 };
enum fa_output_kind { FA_OUTPUT_KIND_UNKNOWN, FA_OUTPUT_KIND_VIRTUAL, FA_OUTPUT_KIND_SPEAKERS, FA_OUTPUT_KIND_HEADPHONES, FA_OUTPUT_KIND_DIGITAL, FA_OUTPUT_KIND_LINE };
typedef struct {
    uint32_t sample_rate;
    uint32_t channels;
    uint8_t encoding;
    uint8_t channel_map[FA_OUTPUT_MAX_CHANNELS];
} fa_output_pcm;
typedef struct {
    fa_output_pcm pcm;
    uint8_t exclusive;
} fa_output_advertised;
typedef struct {
    fa_output_pcm callback;
    fa_output_pcm backend_stream;
    fa_output_pcm system_mix;
    fa_output_pcm verified_endpoint; /* Explicit endpoint map, never defaulted. */
    uint8_t kind;
    uint8_t advertised_available;
    uint32_t advertised_count;
    fa_output_advertised advertised[FA_OUTPUT_MAX_ADVERTISED_FORMATS];
    char backend_name[32];
    char device_name[256];
} fa_output_formats;
/* channels must describe an explicit ordered F32 callback layout; sample_rate 0
 * asks Miniaudio to choose the callback rate. No physical layout is inferred. */
void *fa_device_open_config(fa_render_fn render, void *user, uint32_t sample_rate,
    uint32_t channels, const uint8_t *channel_map, bool never_spatialize, fa_output_formats *formats);
void *fa_device_open(fa_render_fn render, void *user, uint32_t *sample_rate);
/* Advances on observed reroutes only; the open-time endpoint snapshot is
 * stale thereafter. Not all backends report reroutes. */
uint32_t fa_device_route_generation(void *device);
bool fa_device_desktop_route_stable(void *device);
/* >0: verified dry device ID, -1: dry stream without ID, 0: unverified. */
int32_t fa_device_unspatialized_android_route(void *device);
/* Best-effort nonblocking worker notification. The original user pointer
 * remains valid until fa_device_close returns; a wake can race disarming. */
void fa_device_set_route_wakeup(void *device, fa_route_wake_fn wake);
int fa_device_start(void *device);
void fa_device_stop(void *device);
/* iPhoneOS host-session build only. Cached RemoteIO evidence, no API call. */
bool fa_device_ios_output_quiescent(void *device);
void fa_device_close(void *device);
/* Remaining presentation delay as measured/reported by the backend.
 * Query from a worker thread. Returns -1 when no reliable estimate is available. */
int64_t fa_device_output_delay_ns(void *device);
/* Native monotonic estimate for the first frame of the current callback;
 * only valid on its calling thread for a measured WASAPI shared packet. */
uint64_t fa_callback_playback_queue_time_ns(void);
void fa_sleep_ms(uint32_t milliseconds);
uint64_t fa_atomic_load64(const uint64_t *value);
void fa_atomic_store64(uint64_t *value, uint64_t next);
uint64_t fa_atomic_swap64(uint64_t *value, uint64_t next);
uint64_t fa_atomic_add64(uint64_t *value, uint64_t next);
bool fa_atomic_compare_exchange64(uint64_t *value, uint64_t expected, uint64_t next);
int fa_read_fd(int fd, void *buffer, int size, const uint32_t *epoch, uint32_t expected);
int fa_write_fd(int fd, const void *buffer, int size, const uint32_t *epoch, uint32_t expected);
uint64_t fa_monotonic_ns(void);
/* Positional decode inputs must be regular files; -1 for other descriptors.
 * Sequential streams use fa_read_fd with a caller-owned cancellation epoch. */
int64_t fa_fd_size(int fd);
int64_t fa_fd_position(int fd);
int fa_read_at(int fd, void *buffer, int size, int64_t offset);
void *fa_fopen_utf8(const char *path);
#endif
