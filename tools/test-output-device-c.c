/* Linux-host shim test, no physical device discovery or audio I/O. Including
 * the implementation lets us reproduce vendor notification/callback ordering
 * without making private functions part of the engine library API. */
#include "../zig/device.c"
#include <assert.h>
#include <pthread.h>

typedef struct {
    unsigned layout_channels;
    unsigned rendered;
    unsigned wake_count;
    unsigned wake_posts;
    uint32_t handled_generation;
    int work_pending;
} fixture;

static void fake_render(void *opaque, float *samples, uint32_t frames) {
    fixture *f = opaque;
    for (uint32_t i = 0; i < frames * f->layout_channels; ++i) samples[i] = 1;
    ++f->rendered;
}
static void test_wake(void *opaque) {
    fixture *f = opaque;
    ++f->wake_count;
    if (!f->work_pending) {
        ++f->wake_posts;
        f->work_pending = 1;
    }
}

typedef struct {
    fa_device *stream;
    uint32_t entered, finish, stopped;
    float output[3];
} race;

/* Simulate a backend which reports "stopped" while the old callback is
 * already inside the engine. The blocking callback is test-only. */
static void held_render(void *opaque, float *output, uint32_t frames) {
    race *r = opaque;
    assert(frames == 1);
    assert(__atomic_exchange_n(&r->entered, 1, __ATOMIC_ACQ_REL) == 0);
    while (!__atomic_load_n(&r->finish, __ATOMIC_ACQUIRE)) ma_sleep(1);
    output[0] = output[1] = 1;
}
static void *deliver(void *opaque) {
    race *r = opaque;
    callback(&r->stream->device, r->output, NULL, 1);
    return NULL;
}
static void *stop(void *opaque) {
    race *r = opaque;
    fa_device_stop(r->stream);
    __atomic_store_n(&r->stopped, 1, __ATOMIC_RELEASE);
    return NULL;
}
static void test_stop_barrier(void) {
    race r = {0};
    r.stream = calloc(1, sizeof(*r.stream));
    assert(r.stream);
    r.stream->render = held_render;
    r.stream->user = &r;
    ma_device_config cfg = ma_device_config_init(ma_device_type_playback);
    cfg.playback.channels = 2;
    cfg.playback.format = ma_format_f32;
    cfg.sampleRate = 48000;
    cfg.pUserData = r.stream;
    cfg.dataCallback = callback;
    ma_backend only = ma_backend_null;
    assert(ma_device_init_ex(&only, 1, NULL, &cfg, &r.stream->device) == MA_SUCCESS);
    allow_render(r.stream, 1);
    pthread_t render_thread, control_thread;
    assert(pthread_create(&render_thread, NULL, deliver, &r) == 0);
    for (int i = 0; i < 2000 && !__atomic_load_n(&r.entered, __ATOMIC_ACQUIRE); ++i) ma_sleep(1);
    assert(__atomic_load_n(&r.entered, __ATOMIC_ACQUIRE));
    deliver(&r); /* Cannot reenter the same SPSC consumer. */
    assert(pthread_create(&control_thread, NULL, stop, &r) == 0);
    for (int i = 0; i < 2000 && (__atomic_load_n(&r.stream->render_state, __ATOMIC_ACQUIRE) & FA_RENDER_ENABLED); ++i) ma_sleep(1);
    assert(__atomic_load_n(&r.stream->render_state, __ATOMIC_ACQUIRE) == FA_RENDER_ACTIVE);
    assert(!__atomic_load_n(&r.stopped, __ATOMIC_ACQUIRE));
    deliver(&r);
    __atomic_store_n(&r.finish, 1, __ATOMIC_RELEASE);
    assert(pthread_join(control_thread, NULL) == 0);
    assert(r.output[0] == 1 && r.output[1] == 1 && r.output[2] == 0);
    assert(pthread_join(render_thread, NULL) == 0);
    assert(__atomic_load_n(&r.stream->render_state, __ATOMIC_ACQUIRE) == 0);
    deliver(&r);
    fa_device_close(r.stream);
}

int main(void) {
    fixture f = {.layout_channels = 2};
    fa_device old = {.render = fake_render, .user = &f};
    fa_device next = {.render = fake_render, .user = &f};
    old.device.pUserData = &old;
    next.device.pUserData = &next;
    ma_device_notification event = {.pDevice = &old.device, .type = ma_device_notification_type_started};
    notification(&event);
    assert(fa_device_route_generation(&old) == 0 && f.wake_count == 0);

    event.type = ma_device_notification_type_rerouted;
    notification(&event); /* Observer attaches after a route event. */
    fa_device_set_route_wakeup(&old, test_wake);
    notification(&event);
    notification(&event);
    assert(fa_device_route_generation(&old) == 3 && f.wake_count == 3 && f.wake_posts == 1);
    f.handled_generation = fa_device_route_generation(&old);
    f.work_pending = 0;
    assert(f.handled_generation == 3);

    float old_output[7] = {0};
    float next_output[7] = {0};
    callback(&old.device, old_output, NULL, 1);
    assert(f.rendered == 0); /* No callback allowed before engine activation. */
    allow_render(&old, 1);
    callback(&old.device, old_output, NULL, 1);
    assert(f.rendered == 1 && old_output[0] == 1 && old_output[1] == 1 && old_output[2] == 0);

    allow_render(&old, 0); /* Engine stopped old while native stream was rerouting. */
    f.layout_channels = 6; /* Mapper published to the same app context. */
    allow_render(&next, 1);
    callback(&old.device, old_output, NULL, 1); /* Native old stream restarts after notify. */
    assert(f.rendered == 1 && old_output[2] == 0);
    callback(&next.device, next_output, NULL, 1);
    assert(f.rendered == 2 && next_output[5] == 1 && next_output[6] == 0);
    allow_render(&next, 0);
    callback(&next.device, next_output, NULL, 1);
    assert(f.rendered == 2);

    fa_device_set_route_wakeup(&old, NULL);
    notification(&event);
    assert(fa_device_route_generation(&old) == 4 && f.wake_count == 3 && f.wake_posts == 1);
    test_stop_barrier();
    return 0;
}
