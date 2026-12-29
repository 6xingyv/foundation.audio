/* Stub only the private C device boundary; Zig runs the real open/negotiation
 * code. Assertions verify what each successive route actually requested. */
#include "../zig/include/device.h"
#include <assert.h>
#include <string.h>

typedef struct {
    uint32_t rate, channels, generation;
    uint8_t map[FA_OUTPUT_MAX_CHANNELS];
    fa_output_formats snapshot;
    uint8_t reject;
} step;
typedef struct {
    fa_render_fn render;
    void *user;
    uint32_t channels, generation;
    uint8_t live;
} device;

static step steps[8];
static device devices[8];
static unsigned count, opened, closed;
void fa_output_test_reset(void) {
    assert(opened == count);
    for (unsigned i = 0; i < opened; ++i) assert(!devices[i].live);
    count = opened = closed = 0;
    memset(steps, 0, sizeof(steps));
    memset(devices, 0, sizeof(devices));
}
void fa_output_test_expect(uint32_t rate, uint32_t channels, const uint8_t *map,
    const fa_output_formats *snapshot, uint32_t generation, uint8_t reject) {
    assert(count < (sizeof(steps) / sizeof(steps[0])) && channels <= FA_OUTPUT_MAX_CHANNELS);
    step *s = &steps[count++];
    s->rate = rate;
    s->channels = channels;
    memcpy(s->map, map, channels);
    s->snapshot = *snapshot;
    s->generation = generation;
    s->reject = reject;
}
uint32_t fa_output_test_closed(void) { return closed; }
void *fa_device_open_config(fa_render_fn render, void *user, uint32_t sample_rate,
    uint32_t channels, const uint8_t *channel_map, bool never_spatialize, fa_output_formats *formats) {
    (void)never_spatialize;
    assert(opened < count);
    step *s = &steps[opened++];
    assert(s->rate == sample_rate && s->channels == channels && !memcmp(s->map, channel_map, channels));
    /* The initial probing stream cannot coexist with its replacement. */
    for (unsigned i = 0; i + 1 < opened; ++i) assert(!devices[i].live);
    if (s->reject) return NULL;
    *formats = s->snapshot;
    device *d = &devices[opened - 1];
    *d = (device){render, user, s->snapshot.callback.channels, s->generation, 1};
    return d;
}
int fa_device_start(void *opaque) {
    device *d = opaque;
    assert(d->live && d->channels != 0 && d->channels <= FA_OUTPUT_MAX_CHANNELS);
    float samples[2 * FA_OUTPUT_MAX_CHANNELS] = {0};
    d->render(d->user, samples, 2);
    for (uint32_t i = 0; i < 2 * d->channels; ++i) assert(samples[i] == 71);
    assert(2 * d->channels == 2 * FA_OUTPUT_MAX_CHANNELS || samples[2 * d->channels] == 0);
    return 0;
}
void fa_device_stop(void *opaque) { assert(((device *)opaque)->live); }
void fa_device_close(void *opaque) {
    device *d = opaque;
    assert(d->live);
    d->live = 0;
    ++closed;
}
uint32_t fa_device_route_generation(void *opaque) { return ((device *)opaque)->generation; }
void fa_device_set_route_wakeup(void *opaque, fa_route_wake_fn wake) {
    device *d = opaque;
    if (wake && d->generation) wake(d->user);
}
int64_t fa_device_output_delay_ns(void *opaque) {
    (void)opaque;
    return -1;
}

int32_t fa_device_unspatialized_android_route(void *device) { (void)device; return 0; }
