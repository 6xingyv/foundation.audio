#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#define _LARGEFILE64_SOURCE
/* Device backend only; all playback, queue, decoding and DSP live in Zig.
 * miniaudio 0.11.25 / 9634bedb5b5a2ca38c1ee7108a9358a4e233f14d.
 * Disable codecs: FFmpeg owns decoding and resampling. */
#define MA_NO_DECODING
#define MA_NO_ENCODING
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NODE_GRAPH
#define MA_NO_ENGINE
#define MINIAUDIO_IMPLEMENTATION
#if defined(_WIN32) || defined(__APPLE__)
struct ma_device;
static void fa_miniaudio_playback_route_will_change(struct ma_device *device);
#define FA_MINIAUDIO_DESKTOP_ROUTE_GATE 1
#endif
#if defined(_WIN32)
#include <stdint.h>
#include <wchar.h>
struct ma_device;
static void fa_miniaudio_playback_clock(struct ma_device *device);
static void fa_miniaudio_wasapi_format_changed(struct ma_device *device, const wchar_t *endpoint_id);
static int fa_miniaudio_wasapi_render_error(struct ma_device *device, int32_t hr);
#define FA_MINIAUDIO_PLAYBACK_CLOCK 1
#define FA_MINIAUDIO_WASAPI_ROUTE_EVENTS 1
#endif
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
#include <stdint.h>
#include <mach/mach_time.h>
struct ma_device;
static void fa_miniaudio_apple_clock(struct ma_device *, uint64_t, uint32_t);
#endif
#include "vendor/miniaudio.h"
#include "include/device.h"
#include <stdlib.h>
#include <stdio.h>
#include <sys/stat.h>
typedef struct fa_device {
    ma_device device;
    fa_render_fn render;
    void *user;
    uint32_t route_generation;
    uint32_t render_state;
    uint32_t desktop_route_uncertain;
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    mach_timebase_info_data_t ios_timebase; /* populated before starting the stream */
    uint32_t ios_output_quiescent;
    uint32_t ios_reported_start_failure;
#endif
#if defined(MA_HAS_COREAUDIO) && defined(MA_APPLE_DESKTOP)
    struct fa_device *coreaudio_listener_next;
    AudioObjectID coreaudio_listener_device;
    uintptr_t coreaudio_listener_token;
    uint8_t coreaudio_listener_mask;
#endif
    uintptr_t route_wakeup; /* Function pointer round-trips through pointer-width integer on supported targets. */
#if defined(MA_HAS_WASAPI) && (defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK))
    wchar_t wasapi_endpoint[sizeof(((ma_device_id *)0)->wasapi) / sizeof(wchar_t)];
    uint32_t wasapi_endpoint_ready; /* Release-publishes immutable ID for this Bell lease. */
    uint32_t wasapi_invalidated;
#endif
} fa_device;
enum { FA_RENDER_ENABLED = 1, FA_RENDER_ACTIVE = 2 };
/* The control thread serializes start/stop/close. Closing the gate and
 * acquiring a render lease must share one atomic, otherwise stop can miss
 * a callback which already observed the old enable flag. */
static void allow_render(fa_device *self, uint32_t allow) {
    if (allow) __atomic_fetch_or(&self->render_state, FA_RENDER_ENABLED, __ATOMIC_RELEASE);
    else __atomic_fetch_and(&self->render_state, ~FA_RENDER_ENABLED, __ATOMIC_ACQ_REL);
}
static void await_render_idle(fa_device *self) {
    /* Normally the backend already drained the callback. In particular do
     * not depend on that when stop/start failed or a route was disconnected.
     * Only control can wait; render does not signal, lock, spin or allocate. */
    unsigned delay = 1;
    while (__atomic_load_n(&self->render_state, __ATOMIC_ACQUIRE) & FA_RENDER_ACTIVE) {
        ma_sleep(delay);
        if (delay < 16) delay *= 2;
    }
}
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
extern void fa_ios_log_device_result(int stage, int code);

/* Only the control path calls AudioUnitGetProperty. miniaudio can publish
 * logical "stopped" even if its AudioUnit stop hook failed; that is not
 * evidence that Swift can deactivate AVAudioSession. */
static void refresh_ios_output_quiescence(fa_device *self) {
    AudioUnit unit = (AudioUnit)self->device.coreaudio.audioUnitPlayback;
    UInt32 running = 1;
    UInt32 size = sizeof(running);
    const bool stopped = unit != NULL &&
        AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning,
            kAudioUnitScope_Global, 0, &running, &size) == noErr &&
        size == sizeof(running) && running == 0;
    __atomic_store_n(&self->ios_output_quiescent, (uint32_t)stopped, __ATOMIC_RELEASE);
}
bool fa_device_ios_output_quiescent(void *opaque) {
    const fa_device *self = opaque;
    return __atomic_load_n(&self->ios_output_quiescent, __ATOMIC_ACQUIRE) != 0;
}
#endif
#if defined(_WIN32)
static _Thread_local uint64_t playback_clock_ns;
static _Thread_local uint64_t callback_clock_ns;
static _Thread_local uint64_t playback_clock_frames;
static _Thread_local const ma_device *playback_clock_owner;

/* This runs on WASAPI's data loop before generation of a known shared-mode
 * packet, on the same thread as the client's subsequent writes. The already
 * mapped bytes and consumption from miniaudio's fixed callback buffer are
 * queued ahead of Bell's next callback. Sample-rate converters and input
 * caches do not have this 1:1 mapping. Never manufacture time for them. */
static void fa_miniaudio_playback_clock(ma_device *device) {
    playback_clock_owner = NULL;
    if (!device) return;
#ifdef MA_HAS_WASAPI
    if (device->pContext->backend != ma_backend_wasapi ||
        device->playback.shareMode != ma_share_mode_shared ||
        !ma_atomic_bool32_get(&device->wasapi.isStartedPlayback) ||
        device->sampleRate == 0 || device->sampleRate != device->playback.internalSampleRate ||
        device->playback.pInputCache != NULL) return;
    ma_IAudioClient *client = (ma_IAudioClient *)device->wasapi.pAudioClientPlayback;
    if (!client) return;
    ma_uint32 queued = 0;
    const uint64_t before = fa_monotonic_ns();
    if (ma_IAudioClient_GetCurrentPadding(client, &queued) != S_OK ||
        queued > device->wasapi.actualBufferSizeInFramesPlayback) return;
    const uint64_t after = fa_monotonic_ns();
    if (after < before || after - before > 3000000) return;
    /* QPC midpoint bounds the timestamp of GetCurrentPadding. Windows does
     * not report an acoustic or Bluetooth transport timestamp through here. */
    playback_clock_ns = before + (after - before) / 2;
    playback_clock_frames = (uint64_t)queued + device->wasapi.mappedBufferPlaybackLen +
        device->playback.intermediaryBufferLen;
    playback_clock_owner = device;
#endif
}
#endif

#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
/* RemoteIO first-frame estimate, not an acoustic measurement of a wireless device.
 * A relative mach-absolute interval avoids treating host ticks as CLOCK_MONOTONIC ns.
 * No locks, runtime initialization, allocation or Objective-C calls on the RT thread. */
static _Thread_local ma_device *apple_clock_owner;
static _Thread_local uint64_t apple_clock_base, apple_clock_frames, apple_callback_ns;
static void fa_miniaudio_apple_clock(ma_device *device, uint64_t host, uint32_t offset) {
    apple_clock_owner = NULL;
    apple_callback_ns = 0;
    if (!host || !device || !device->sampleRate || device->sampleRate != device->playback.internalSampleRate ||
        device->playback.pInputCache != NULL) return;
    fa_device *self = device->pUserData;
    const uint32_t n = self->ios_timebase.numer, d = self->ios_timebase.denom;
    if (!n || !d) return;
    const uint64_t before = fa_monotonic_ns(), at = mach_absolute_time(), after = fa_monotonic_ns();
    if (after < before || after - before > 1000000) return;
    const uint64_t ticks = host >= at ? host - at : at - host;
    if (ticks > UINT64_MAX / n) return;
    const uint64_t delta = ticks * n / d, midpoint = before + (after - before) / 2;
    if (delta > 250000000ULL || midpoint < delta || midpoint > UINT64_MAX - delta) return;
    apple_clock_base = host >= at ? midpoint + delta : midpoint - delta;
    apple_clock_frames = (uint64_t)offset + device->playback.intermediaryBufferLen;
    apple_clock_owner = device;
}
#endif

uint64_t fa_callback_playback_queue_time_ns(void) {
#if defined(_WIN32)
    return callback_clock_ns;
#elif defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    return apple_callback_ns;
#else
    return 0;
#endif
}

static void callback(ma_device *device, void *output, const void *input, ma_uint32 frames) {
    (void)input;
    fa_device *self = (fa_device *)device->pUserData;
    /* Miniaudio may internally restart an old stream after posting its
     * asynchronous reroute notification. After owner stop/close that handle
     * must never reach the app's possibly newly sized mapper. Miniaudio keeps
     * its default pre-silenced output in this case. */
    uint32_t expected = FA_RENDER_ENABLED;
    if (!__atomic_compare_exchange_n(&self->render_state, &expected,
            FA_RENDER_ENABLED | FA_RENDER_ACTIVE, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
#if defined(_WIN32)
    if (playback_clock_owner == device) {
        callback_clock_ns = playback_clock_ns + playback_clock_frames * 1000000000ULL / device->sampleRate;
        playback_clock_frames += frames;
    } else callback_clock_ns = 0;
#elif defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    if (apple_clock_owner == device) {
        apple_callback_ns = apple_clock_base + apple_clock_frames * 1000000000ULL / device->sampleRate;
        apple_clock_frames += frames;
    } else apple_callback_ns = 0;
#endif
    self->render(self->user, output, frames);
#if defined(_WIN32)
    callback_clock_ns = 0;
#elif defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    apple_callback_ns = 0;
#endif
    __atomic_fetch_and(&self->render_state, ~FA_RENDER_ACTIVE, __ATOMIC_RELEASE);
}
/* This build pins the Miniaudio map for the named positions below; map
 * explicitly so auxiliary/unnamed or future positions never become speakers. */
static const ma_channel output_channel_map[] = {
    MA_CHANNEL_NONE, MA_CHANNEL_MONO, MA_CHANNEL_FRONT_LEFT, MA_CHANNEL_FRONT_RIGHT,
    MA_CHANNEL_FRONT_CENTER, MA_CHANNEL_LFE, MA_CHANNEL_BACK_LEFT, MA_CHANNEL_BACK_RIGHT,
    MA_CHANNEL_FRONT_LEFT_CENTER, MA_CHANNEL_FRONT_RIGHT_CENTER, MA_CHANNEL_BACK_CENTER,
    MA_CHANNEL_SIDE_LEFT, MA_CHANNEL_SIDE_RIGHT, MA_CHANNEL_TOP_CENTER,
    MA_CHANNEL_TOP_FRONT_LEFT, MA_CHANNEL_TOP_FRONT_CENTER, MA_CHANNEL_TOP_FRONT_RIGHT,
    MA_CHANNEL_TOP_BACK_LEFT, MA_CHANNEL_TOP_BACK_CENTER, MA_CHANNEL_TOP_BACK_RIGHT
};
static uint8_t output_channel(ma_channel channel) {
    for (uint8_t i = 1; i < sizeof(output_channel_map) / sizeof(output_channel_map[0]); ++i) {
        if (output_channel_map[i] == channel) return i;
    }
    return FA_CHANNEL_UNKNOWN;
}
static uint8_t output_encoding(ma_format format) {
    switch (format) {
        case ma_format_u8: return FA_ENCODING_U8;
        case ma_format_s16: return FA_ENCODING_S16;
        case ma_format_s24: return FA_ENCODING_S24;
        case ma_format_s32: return FA_ENCODING_S32;
        case ma_format_f32: return FA_ENCODING_F32;
        default: return FA_ENCODING_UNKNOWN;
    }
}
static fa_output_pcm output_pcm(ma_format format, ma_uint32 rate, ma_uint32 count, const ma_channel *map) {
    fa_output_pcm pcm = {0};
    pcm.sample_rate = rate;
    pcm.channels = count;
    pcm.encoding = output_encoding(format);
    if (map && count <= FA_OUTPUT_MAX_CHANNELS) {
        for (ma_uint32 i = 0; i < count; ++i) pcm.channel_map[i] = output_channel(map[i]);
    }
    return pcm;
}
static void publish_route_change(fa_device *self) {
    __atomic_fetch_add(&self->route_generation, 1, __ATOMIC_SEQ_CST);
    fa_route_wake_fn wake = (fa_route_wake_fn)__atomic_load_n(&self->route_wakeup, __ATOMIC_SEQ_CST);
    if (wake) wake(self->user);
}
#ifdef FA_MINIAUDIO_DESKTOP_ROUTE_GATE
static void fa_miniaudio_playback_route_will_change(ma_device *device) {
    fa_device *self = device->pUserData;
    if (self) __atomic_store_n(&self->desktop_route_uncertain, 1, __ATOMIC_RELEASE);
}
#endif
bool fa_device_desktop_route_stable(void *opaque) {
    fa_device *self = opaque;
    return !__atomic_load_n(&self->desktop_route_uncertain, __ATOMIC_ACQUIRE);
}
static void notification(const ma_device_notification *notice) {
    if (notice->type != ma_device_notification_type_rerouted) return;
    fa_device *self = notice->pDevice->pUserData;
#if defined(MA_HAS_WASAPI) && (defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK))
    if (notice->pDevice->pContext->backend == ma_backend_wasapi)
        __atomic_store_n(&self->wasapi_invalidated, 0, __ATOMIC_RELEASE);
#endif
    publish_route_change(self);
}
#if defined(MA_HAS_WASAPI) && (defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK))
static void fa_miniaudio_wasapi_format_changed(ma_device *d, const wchar_t *endpoint_id) {
    if (!d || !endpoint_id || d->type != ma_device_type_playback) return;
    fa_device *self = d->pUserData;
    if (self && __atomic_load_n(&self->wasapi_endpoint_ready, __ATOMIC_ACQUIRE) &&
        CompareStringOrdinal(endpoint_id, -1, self->wasapi_endpoint, -1, TRUE) == CSTR_EQUAL)
        publish_route_change(self);
}
static int fa_miniaudio_wasapi_render_error(ma_device *d, int32_t hr) {
    /* AUDCLNT_E_DEVICE_INVALIDATED / AUDCLNT_E_RESOURCES_INVALIDATED.
       Do not treat short buffers, intentional stops or ordinary timeouts as reroutes. */
    if ((uint32_t)hr != 0x88890004u && (uint32_t)hr != 0x88890026u) return 0;
    if (!d || d->type != ma_device_type_playback) return 0;
    fa_device *self = d->pUserData;
    if (self && !__atomic_exchange_n(&self->wasapi_invalidated, 1, __ATOMIC_ACQ_REL))
        publish_route_change(self);
    return 1;
}
#endif
static int complete_map(const fa_output_pcm *pcm) {
    if (pcm->channels == 0 || pcm->channels > FA_OUTPUT_MAX_CHANNELS || pcm->sample_rate == 0) return 0;
    for (uint32_t i = 0; i < pcm->channels; ++i) {
        const uint8_t position = pcm->channel_map[i];
        if (position == FA_CHANNEL_UNKNOWN || (position == FA_CHANNEL_MONO && pcm->channels != 1)) return 0;
        for (uint32_t j = 0; j < i; ++j) if (pcm->channel_map[j] == position) return 0;
    }
    return 1;
}
#ifdef MA_HAS_WASAPI
static fa_output_pcm wasapi_pcm(const MA_WAVEFORMATEX *format, size_t available) {
    ma_channel channels[FA_OUTPUT_MAX_CHANNELS] = {0};
    if (available < sizeof(*format)) return (fa_output_pcm){0};
    if (format->wFormatTag == WAVE_FORMAT_EXTENSIBLE) {
        if (available < sizeof(MA_WAVEFORMATEXTENSIBLE) ||
            format->cbSize < sizeof(MA_WAVEFORMATEXTENSIBLE) - sizeof(*format))
            return (fa_output_pcm){0};
        const DWORD mask = ((const MA_WAVEFORMATEXTENSIBLE *)format)->dwChannelMask;
        uint32_t count = 0;
        for (DWORD bits = mask; bits; bits &= bits - 1) ++count;
        if (mask && count == format->nChannels && count <= FA_OUTPUT_MAX_CHANNELS)
            ma_channel_mask_to_channel_map__win32(mask, count, channels);
    }
    return output_pcm(ma_format_from_WAVEFORMATEX(format), format->nSamplesPerSec, format->nChannels, channels);
}

#if defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK)
static fa_output_pcm wasapi_configured_format(ma_device *d) {
    fa_output_pcm pcm = {0};
    /* Use the bound endpoint's actual ID, not a fresh default-device lookup:
       the Windows default role can change while this client is opening. */
    if (!d->playback.id.wasapi[0]) return pcm;
    ma_IMMDevice *endpoint = NULL;
    if (ma_context_get_MMDevice__wasapi(d->pContext, ma_device_type_playback, &d->playback.id, &endpoint) != MA_SUCCESS)
        return pcm;
    ma_IPropertyStore *store = NULL;
    HRESULT result = ma_IMMDevice_OpenPropertyStore(endpoint, STGM_READ, &store);
    ma_IMMDevice_Release(endpoint);
    if (FAILED(result)) return pcm;
    MA_PROPVARIANT value;
    ma_PropVariantInit(&value);
    result = ma_IPropertyStore_GetValue(store, &MA_PKEY_AudioEngine_DeviceFormat, &value);
    if (SUCCEEDED(result) && value.vt == MA_VT_BLOB && value.blob.pBlobData)
        pcm = wasapi_pcm((const MA_WAVEFORMATEX *)value.blob.pBlobData, value.blob.cbSize);
    ma_PropVariantClear(d->pContext, &value);
    ma_IPropertyStore_Release(store);
    return pcm;
}
#endif

static void collect_wasapi_mix(ma_device *d, fa_output_formats *out) {
    MA_WAVEFORMATEX *mix = NULL;
    ma_IAudioClient *client = (ma_IAudioClient *)d->wasapi.pAudioClientPlayback;
    HRESULT result = client ? ma_IAudioClient_GetMixFormat(client, &mix) : E_FAIL;
    if (FAILED(result) || mix == NULL) return;
    const size_t available = mix->wFormatTag == WAVE_FORMAT_EXTENSIBLE
        ? sizeof(MA_WAVEFORMATEXTENSIBLE) : sizeof(*mix);
    out->system_mix = wasapi_pcm(mix, available);
    ma_CoTaskMemFree(d->pContext, mix);
    if (!complete_map(&out->system_mix)) return;
#if defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK)
    const fa_output_pcm configured = wasapi_configured_format(d);
    /* A configured format is not a DAC format either. Its independent channel
       count/map can nevertheless refute a contradictory client capability.
       Keep both measured rows intact; only Automatic consumes eligibility. */
    if (configured.channels && configured.channels != out->system_mix.channels) return;
    if (complete_map(&configured) &&
        memcmp(configured.channel_map, out->system_mix.channel_map, configured.channels) != 0) return;
#endif
    out->verified_endpoint = out->system_mix;
}
#if defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK)
static uint8_t wasapi_endpoint_kind(ma_device *d) {
    static const PROPERTYKEY key = {{0x1da5d803, 0xd492, 0x4edd, {0x8c, 0x23, 0xe0, 0xc0, 0xff, 0xee, 0x7f, 0x0e}}, 0};
    // Resolve the endpoint which produced this stream, not a fresh default
    // endpoint lookup via a NULL pID during a route transition.
    if (!d->playback.id.wasapi[0]) return FA_OUTPUT_KIND_UNKNOWN;
    ma_IMMDevice *endpoint = NULL;
    if (ma_context_get_MMDevice__wasapi(d->pContext, ma_device_type_playback, &d->playback.id, &endpoint) != MA_SUCCESS) return FA_OUTPUT_KIND_UNKNOWN;
    ma_IPropertyStore *store = NULL;
    HRESULT result = ma_IMMDevice_OpenPropertyStore(endpoint, STGM_READ, &store);
    ma_IMMDevice_Release(endpoint);
    if (FAILED(result)) return FA_OUTPUT_KIND_UNKNOWN;
    MA_PROPVARIANT value;
    ma_PropVariantInit(&value);
    result = ma_IPropertyStore_GetValue(store, &key, &value);
    ma_IPropertyStore_Release(store);
    uint32_t form_factor = UINT32_MAX;
    if (SUCCEEDED(result) && value.vt == 19 /* VT_UI4 */) memcpy(&form_factor, value.pad, sizeof(form_factor));
    ma_PropVariantClear(d->pContext, &value);
    switch (form_factor) {
        case 1: return FA_OUTPUT_KIND_SPEAKERS;
        case 2: return FA_OUTPUT_KIND_LINE;
        case 3: case 5: return FA_OUTPUT_KIND_HEADPHONES;
        case 7: case 8: case 9: return FA_OUTPUT_KIND_DIGITAL;
        default: return FA_OUTPUT_KIND_UNKNOWN;
    }
}
#endif
#endif
#ifdef MA_HAS_ALSA
static void collect_alsa_map(ma_device *d, fa_output_formats *out) {
    if (!d->pContext->alsa.snd_pcm_get_chmap || !d->alsa.pPCMPlayback) return;
    ma_snd_pcm_chmap_t *map = ((ma_snd_pcm_get_chmap_proc)d->pContext->alsa.snd_pcm_get_chmap)(d->alsa.pPCMPlayback);
    if (!map) return;
    if (map->channels == out->backend_stream.channels && map->channels <= FA_OUTPUT_MAX_CHANNELS) {
        fa_output_pcm candidate = out->backend_stream;
        for (ma_uint32 i = 0; i < map->channels; ++i) {
            candidate.channel_map[i] = output_channel(ma_convert_alsa_channel_position_to_ma_channel(map->pos[i]));
        }
        if (complete_map(&candidate)) out->verified_endpoint = candidate;
    }
    free(map);
}
#endif
#ifdef MA_HAS_PULSEAUDIO
static void collect_pulse_sink(ma_device *d, fa_output_formats *out) {
    /* The stream map is widened/remapped by Miniaudio according to the request;
     * use the actual server sink's independently reported channel map instead. */
    if (!d->pulse.pStreamPlayback || !d->pContext->pulse.pa_stream_get_device_name) return;
    const char *name = ((ma_pa_stream_get_device_name_proc)d->pContext->pulse.pa_stream_get_device_name)(d->pulse.pStreamPlayback);
    if (!name) return;
    ma_pa_sink_info sink = {0};
    if (ma_context_get_sink_info__pulse(d->pContext, name, &sink) != MA_SUCCESS) return;
    const uint32_t count = sink.sample_spec.channels;
    if (count == 0 || count > FA_OUTPUT_MAX_CHANNELS || !sink.sample_spec.rate) return;
    ma_channel map[FA_OUTPUT_MAX_CHANNELS] = {0};
    if (sink.channel_map.channels == count) {
        for (uint32_t i = 0; i < count; ++i)
            map[i] = ma_channel_position_from_pulse(sink.channel_map.map[i]);
    }
    out->system_mix = output_pcm(ma_format_from_pulse(sink.sample_spec.format), sink.sample_spec.rate, count, map);
    if (complete_map(&out->system_mix)) out->verified_endpoint = out->system_mix;
}
#endif
#if defined(MA_HAS_COREAUDIO) && defined(MA_APPLE_DESKTOP)
/* A callback queued before removal never dereferences an old clientData
 * pointer. Look up its unique token in a process-lifetime, control-only
 * registry. Only the RT route predicate reads the published generation. */
static ma_spinlock coreaudio_listener_lock;
static fa_device *coreaudio_listeners;
static uintptr_t coreaudio_next_token;
static const AudioObjectPropertyAddress coreaudio_output_selectors[] = {
    {kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, AUDIO_OBJECT_PROPERTY_ELEMENT},
    {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, AUDIO_OBJECT_PROPERTY_ELEMENT},
};
static OSStatus coreaudio_output_route_changed(AudioObjectID id, UInt32 count,
    const AudioObjectPropertyAddress *addresses, void *token) {
    (void)count;
    (void)addresses;
    ma_spinlock_lock(&coreaudio_listener_lock);
    for (fa_device *d = coreaudio_listeners; d; d = d->coreaudio_listener_next) {
        if (d->coreaudio_listener_device == id && d->coreaudio_listener_token == (uintptr_t)token) {
            fa_miniaudio_playback_route_will_change(&d->device);
            publish_route_change(d);
            break;
        }
    }
    ma_spinlock_unlock(&coreaudio_listener_lock);
    return noErr;
}
static void coreaudio_watch_output(ma_device *d) {
    fa_device *self = d->pUserData;
    const AudioObjectID id = d->coreaudio.deviceObjectIDPlayback;
    if (id == kAudioObjectUnknown || !d->pContext->coreaudio.AudioObjectAddPropertyListener ||
        !d->pContext->coreaudio.AudioObjectRemovePropertyListener) return;
    ma_spinlock_lock(&coreaudio_listener_lock);
    if (++coreaudio_next_token == 0) ++coreaudio_next_token;
    self->coreaudio_listener_token = coreaudio_next_token;
    self->coreaudio_listener_device = id;
    self->coreaudio_listener_next = coreaudio_listeners;
    coreaudio_listeners = self;
    ma_spinlock_unlock(&coreaudio_listener_lock);
    ma_AudioObjectAddPropertyListener_proc add =
        (ma_AudioObjectAddPropertyListener_proc)d->pContext->coreaudio.AudioObjectAddPropertyListener;
    for (unsigned i = 0; i < sizeof(coreaudio_output_selectors)/sizeof(coreaudio_output_selectors[0]); ++i) {
        if (add(id, &coreaudio_output_selectors[i], coreaudio_output_route_changed,
                (void *)self->coreaudio_listener_token) == noErr)
            self->coreaudio_listener_mask |= 1u << i;
    }
}
static void coreaudio_unwatch_output(ma_device *d) {
    fa_device *self = d->pUserData;
    if (!self->coreaudio_listener_token) return;
    ma_spinlock_lock(&coreaudio_listener_lock);
    fa_device **p = &coreaudio_listeners;
    while (*p && *p != self) p = &(*p)->coreaudio_listener_next;
    if (*p) *p = self->coreaudio_listener_next;
    ma_spinlock_unlock(&coreaudio_listener_lock);
    ma_AudioObjectRemovePropertyListener_proc remove =
        (ma_AudioObjectRemovePropertyListener_proc)d->pContext->coreaudio.AudioObjectRemovePropertyListener;
    for (unsigned i = 0; i < sizeof(coreaudio_output_selectors)/sizeof(coreaudio_output_selectors[0]); ++i) {
        if (self->coreaudio_listener_mask & (1u << i))
            (void)remove(self->coreaudio_listener_device, &coreaudio_output_selectors[i],
                         coreaudio_output_route_changed, (void *)self->coreaudio_listener_token);
    }
}
static uint8_t coreaudio_endpoint_kind(ma_device *d) {
    fa_device *self = d->pUserData;
    const AudioObjectID id = self->coreaudio_listener_device;
    if (id == kAudioObjectUnknown || id != d->coreaudio.deviceObjectIDPlayback ||
        !d->pContext->coreaudio.AudioObjectGetPropertyData) return FA_OUTPUT_KIND_UNKNOWN;
    ma_AudioObjectGetPropertyData_proc get =
        (ma_AudioObjectGetPropertyData_proc)d->pContext->coreaudio.AudioObjectGetPropertyData;
    UInt32 source = 0;
    UInt32 size = sizeof(source);
    const OSStatus result = get(id, &coreaudio_output_selectors[0], 0, NULL, &size, &source);
    if (result == noErr) {
        // A combo jack can change ports without changing its AudioDeviceID.
        // Do not infer headphones from another stream or a stale source.
        if (size != sizeof(source) || !(self->coreaudio_listener_mask & 1u)) return FA_OUTPUT_KIND_UNKNOWN;
        UInt32 kind = 0;
        AudioValueTranslation value = { &source, sizeof(source), &kind, sizeof(kind) };
        const AudioObjectPropertyAddress key = { kAudioDevicePropertyDataSourceKindForID,
            kAudioObjectPropertyScopeOutput, AUDIO_OBJECT_PROPERTY_ELEMENT };
        size = sizeof(value);
        if (get(id, &key, 0, NULL, &size, &value) != noErr ||
            value.mOutputDataSize != sizeof(kind)) return FA_OUTPUT_KIND_UNKNOWN;
        // IOAudioFamily public output port types: hdpn, ispk, espk.
        if (kind == 0x6864706eU) return FA_OUTPUT_KIND_HEADPHONES;
        if (kind == 0x6973706bU || kind == 0x6573706bU) return FA_OUTPUT_KIND_SPEAKERS;
        return FA_OUTPUT_KIND_UNKNOWN;
    }
    if (result != kAudioHardwareUnknownPropertyError || !(self->coreaudio_listener_mask & 2u))
        return FA_OUTPUT_KIND_UNKNOWN;
    AudioStreamID streams[16];
    size = sizeof(streams);
    if (get(id, &coreaudio_output_selectors[1], 0, NULL, &size, streams) != noErr ||
        size == 0 || size > sizeof(streams) || size % sizeof(streams[0])) return FA_OUTPUT_KIND_UNKNOWN;
    const AudioObjectPropertyAddress terminal = { kAudioStreamPropertyTerminalType,
        kAudioObjectPropertyScopeGlobal, AUDIO_OBJECT_PROPERTY_ELEMENT };
    for (UInt32 i = 0; i < size / sizeof(streams[0]); ++i) {
        UInt32 kind = 0, length = sizeof(kind);
        if (get(streams[i], &terminal, 0, NULL, &length, &kind) != noErr ||
            length != sizeof(kind) || kind != kAudioStreamTerminalTypeHeadphones) return FA_OUTPUT_KIND_UNKNOWN;
    }
    return FA_OUTPUT_KIND_HEADPHONES;
}
static void collect_coreaudio_map(ma_device *d, fa_output_formats *out) {
    const AudioObjectID id = d->coreaudio.deviceObjectIDPlayback;
    if (id == kAudioObjectUnknown || !d->pContext->coreaudio.AudioObjectGetPropertyData) return;
    const AudioObjectPropertyAddress property = { kAudioDevicePropertyPreferredChannelLayout,
        kAudioObjectPropertyScopeOutput, AUDIO_OBJECT_PROPERTY_ELEMENT };
    union {
        AudioChannelLayout header;
        char bytes[offsetof(AudioChannelLayout, mChannelDescriptions) +
            FA_OUTPUT_MAX_CHANNELS * sizeof(AudioChannelDescription)];
    } storage = {0};
    UInt32 size = (UInt32)sizeof(storage);
    if (((ma_AudioObjectGetPropertyData_proc)d->pContext->coreaudio.AudioObjectGetPropertyData)(
           id, &property, 0, NULL, &size, &storage) != noErr ||
        size < offsetof(AudioChannelLayout, mChannelDescriptions) || size > sizeof(storage)) return;
    AudioChannelLayout *layout = &storage.header;
    ma_channel map[FA_OUTPUT_MAX_CHANNELS] = {0};
    UInt32 count = 0;
    if (layout->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions) {
        count = layout->mNumberChannelDescriptions;
        if (count > FA_OUTPUT_MAX_CHANNELS || count >
                (size - offsetof(AudioChannelLayout, mChannelDescriptions)) / sizeof(AudioChannelDescription)) return;
        const AudioChannelDescription *descriptions = (const void *)(storage.bytes + offsetof(AudioChannelLayout, mChannelDescriptions));
        for (UInt32 i = 0; i < count; ++i) map[i] = ma_channel_from_AudioChannelLabel(descriptions[i].mChannelLabel);
    } else if (layout->mChannelLayoutTag == kAudioChannelLayoutTag_Mono) {
        count = 1;
        map[0] = MA_CHANNEL_MONO;
    } else if (layout->mChannelLayoutTag == kAudioChannelLayoutTag_Stereo ||
               layout->mChannelLayoutTag == kAudioChannelLayoutTag_StereoHeadphones) {
        count = 2;
        map[0] = MA_CHANNEL_FRONT_LEFT;
        map[1] = MA_CHANNEL_FRONT_RIGHT;
        if (layout->mChannelLayoutTag == kAudioChannelLayoutTag_StereoHeadphones) out->kind = FA_OUTPUT_KIND_HEADPHONES;
    } else {
        /* Miniaudio substitutes guessed default maps for many other tags.
         * Until explicitly expanded, neither those tags nor bitmaps qualify. */
        return;
    }
    fa_output_pcm candidate = output_pcm(ma_format_unknown, out->backend_stream.sample_rate, count, map);
    if (complete_map(&candidate)) out->verified_endpoint = candidate;
}
#endif
static void collect_formats_locked(ma_device *d, fa_output_formats *out) {
    *out = (fa_output_formats){0};
    out->callback = output_pcm(d->playback.format, d->sampleRate, d->playback.channels, d->playback.channelMap);
    out->backend_stream = output_pcm(d->playback.internalFormat, d->playback.internalSampleRate,
                                     d->playback.internalChannels, d->playback.internalChannelMap);
    if (d->pContext->backend == ma_backend_null) out->kind = FA_OUTPUT_KIND_VIRTUAL;
#ifdef MA_HAS_WASAPI
    if (d->pContext->backend == ma_backend_wasapi) {
        collect_wasapi_mix(d, out);
#if defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK)
        out->kind = wasapi_endpoint_kind(d);
#endif
    }
#endif
#ifdef MA_HAS_ALSA
    if (d->pContext->backend == ma_backend_alsa) collect_alsa_map(d, out);
#endif
#ifdef MA_HAS_PULSEAUDIO
    if (d->pContext->backend == ma_backend_pulseaudio) collect_pulse_sink(d, out);
#endif
#if defined(MA_HAS_COREAUDIO) && defined(MA_APPLE_DESKTOP)
    if (d->pContext->backend == ma_backend_coreaudio) {
        collect_coreaudio_map(d, out);
        out->kind = coreaudio_endpoint_kind(d);
    }
#endif
    snprintf(out->backend_name, sizeof(out->backend_name), "%s", ma_get_backend_name(d->pContext->backend));
    ma_device_info info;
    if (ma_device_get_info(d, ma_device_type_playback, &info) != MA_SUCCESS) return;
    snprintf(out->device_name, sizeof(out->device_name), "%s", info.name);
    /* In the pinned Miniaudio, AAudio just repeats the running stream,
     * OpenSL lists generic API formats, and Pulse repeats the server sink
     * mix. None of these is a separate endpoint capabilities query. */
    if (d->pContext->backend == ma_backend_aaudio || d->pContext->backend == ma_backend_opensl ||
        d->pContext->backend == ma_backend_pulseaudio) return;
    out->advertised_available = 1;
    for (ma_uint32 i = 0; i < info.nativeDataFormatCount && i < FA_OUTPUT_MAX_ADVERTISED_FORMATS; ++i) {
        fa_output_advertised row = {0};
        row.pcm = output_pcm(info.nativeDataFormats[i].format, info.nativeDataFormats[i].sampleRate,
                             info.nativeDataFormats[i].channels, NULL);
        row.exclusive = (info.nativeDataFormats[i].flags & MA_DATA_FORMAT_FLAG_EXCLUSIVE_MODE) != 0;
        /* This version of Miniaudio populates WASAPI's first shared row from
         * GetMixFormat(), not from the app callback or exclusive format. Other
         * backends do not routinely expose the system mixer as a separate row. */
        if (d->pContext->backend == ma_backend_wasapi && i == 0 && !row.exclusive) {
            if (out->system_mix.sample_rate == 0) out->system_mix = row.pcm;
        } else {
            out->advertised[out->advertised_count++] = row;
        }
    }
}
static void collect_formats(ma_device *d, fa_output_formats *out) {
    /* Native reconfiguration can begin as soon as the backend opens. Hold
     * the corresponding lifetime lock for the stream fields, map and the
     * capability query together (AAudio inspects its live stream there). */
    ma_mutex *lock = NULL;
#if defined(MA_HAS_WASAPI) && (defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK))
    if (d->pContext->backend == ma_backend_wasapi) lock = &d->wasapi.rerouteLock;
#endif
#ifdef MA_HAS_AAUDIO
    if (d->pContext->backend == ma_backend_aaudio) lock = &d->aaudio.rerouteLock;
#endif
    if (lock) ma_mutex_lock(lock);
#if defined(MA_HAS_WASAPI) && (defined(MA_WIN32_DESKTOP) || defined(MA_WIN32_GDK))
    if (d->pContext->backend == ma_backend_wasapi && d->playback.id.wasapi[0]) {
        fa_device *self = d->pUserData;
        memcpy(self->wasapi_endpoint, d->playback.id.wasapi, sizeof(self->wasapi_endpoint));
        self->wasapi_endpoint[sizeof(self->wasapi_endpoint) / sizeof(wchar_t) - 1] = L'\0';
        __atomic_store_n(&self->wasapi_endpoint_ready, 1, __ATOMIC_RELEASE);
    }
#endif
    collect_formats_locked(d, out);
    if (lock) ma_mutex_unlock(lock);
}
void *fa_device_open_config(fa_render_fn render, void *user, uint32_t sample_rate,
                            uint32_t channels, const uint8_t *channel_map, bool never_spatialize, fa_output_formats *formats) {
    if (!render || !formats || !channel_map || channels < 1 || channels > FA_OUTPUT_MAX_CHANNELS) return NULL;
    ma_channel map[FA_OUTPUT_MAX_CHANNELS] = {0};
    for (uint32_t i = 0; i < channels; ++i) {
        const uint8_t channel = channel_map[i];
        if (channel == FA_CHANNEL_UNKNOWN || channel >= sizeof(output_channel_map) / sizeof(output_channel_map[0])) return NULL;
        if (channel == FA_CHANNEL_MONO && channels != 1) return NULL;
        for (uint32_t prev = 0; prev < i; ++prev) if (channel_map[prev] == channel) return NULL;
        map[i] = output_channel_map[channel];
    }
    fa_device *self = calloc(1, sizeof(*self));
    if (!self) return NULL;
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    (void)mach_timebase_info(&self->ios_timebase);
#endif
    self->render = render;
    self->user = user;
    ma_device_config config = ma_device_config_init(ma_device_type_playback);
    config.playback.format = ma_format_f32;
    config.playback.channels = channels;
    config.playback.pChannelMap = map;
    config.sampleRate = sample_rate;
    config.wasapi.noAutoConvertSRC = MA_TRUE;
    /* Retained in the C signature for compatibility. AAudio playback
       opts out regardless of Bell's software-renderer preference. */
    (void)never_spatialize;
    config.dataCallback = callback;
    config.notificationCallback = notification;
    config.pUserData = self;
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    /* UIKit owns category/activation/notification policy. Do not select the
       simulated null backend if RemoteIO cannot be opened. */
    const ma_backend backends[] = {ma_backend_coreaudio};
    ma_context_config context = ma_context_config_init();
    context.coreaudio.sessionCategory = ma_ios_session_category_none;
    context.coreaudio.noAudioSessionActivate = MA_TRUE;
    context.coreaudio.noAudioSessionDeactivate = MA_TRUE;
    const ma_result initialized = ma_device_init_ex(backends, 1, &context, &config, &self->device);
#else
    const ma_result initialized = ma_device_init(NULL, &config, &self->device);
#endif
    if (initialized != MA_SUCCESS) {
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
        fa_ios_log_device_result(0, (int)initialized);
#endif
        free(self);
        return NULL;
    }
#if defined(MA_HAS_COREAUDIO) && defined(MA_APPLE_DESKTOP)
    if (self->device.pContext->backend == ma_backend_coreaudio)
        coreaudio_watch_output(&self->device);
#endif
    collect_formats(&self->device, formats);
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    refresh_ios_output_quiescence(self);
    fa_ios_log_device_result(0, 0);
#endif
    return self;
}
void *fa_device_open(fa_render_fn render, void *user, uint32_t *sample_rate) {
    const uint8_t stereo[] = { FA_CHANNEL_FL, FA_CHANNEL_FR };
    fa_output_formats formats;
    void *handle = fa_device_open_config(render, user, 0, 2, stereo, false, &formats);
    if (handle) *sample_rate = formats.callback.sample_rate;
    return handle;
}
uint32_t fa_device_route_generation(void *device) {
    return __atomic_load_n(&((fa_device *)device)->route_generation, __ATOMIC_SEQ_CST);
}
void fa_device_set_route_wakeup(void *device, fa_route_wake_fn wake) {
    fa_device *self = device;
    __atomic_store_n(&self->route_wakeup, (uintptr_t)wake, __ATOMIC_SEQ_CST);
    if (wake && fa_device_route_generation(device)) wake(self->user);
}
int fa_device_start(void *device) {
    fa_device *self = device;
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    __atomic_store_n(&self->ios_output_quiescent, 0, __ATOMIC_RELEASE);
#endif
    allow_render(self, 1);
#ifdef MA_HAS_AAUDIO
    if (self->device.pContext->backend == ma_backend_aaudio) ma_mutex_lock(&self->device.aaudio.rerouteLock);
#endif
    const ma_result result = ma_device_start(&self->device);
#ifdef MA_HAS_AAUDIO
    if (self->device.pContext->backend == ma_backend_aaudio) ma_mutex_unlock(&self->device.aaudio.rerouteLock);
#endif
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    if (result == MA_SUCCESS) {
        self->ios_reported_start_failure = 0;
        fa_ios_log_device_result(1, 0);
    } else if (self->ios_reported_start_failure == 0) {
        self->ios_reported_start_failure = 1;
        fa_ios_log_device_result(1, (int)result);
    }
#endif
    if (result != MA_SUCCESS) {
        allow_render(self, 0);
        await_render_idle(self);
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
        refresh_ios_output_quiescence(self);
#endif
    }
    return result;
}
void fa_device_stop(void *device) {
    if (!device) return;
    fa_device *self = device;
    allow_render(self, 0);
#ifdef MA_HAS_AAUDIO
    if (self->device.pContext->backend == ma_backend_aaudio) ma_mutex_lock(&self->device.aaudio.rerouteLock);
#endif
    ma_device_stop(&self->device);
#ifdef MA_HAS_AAUDIO
    if (self->device.pContext->backend == ma_backend_aaudio) ma_mutex_unlock(&self->device.aaudio.rerouteLock);
#endif
    await_render_idle(self);
#if defined(FA_MINIAUDIO_APPLE_HOST_SESSION)
    refresh_ios_output_quiescence(self);
#endif
}
void fa_device_close(void *device) {
    if (!device) return;
    fa_device *self = device;
    allow_render(self, 0);
    await_render_idle(self);
#if defined(MA_HAS_COREAUDIO) && defined(MA_APPLE_DESKTOP)
    if (self->device.pContext->backend == ma_backend_coreaudio)
        coreaudio_unwatch_output(&self->device);
#endif
    ma_device_uninit(&self->device);
    free(self);
}
int32_t fa_device_unspatialized_android_route(void *opaque) {
#if defined(MA_HAS_AAUDIO) && !defined(MA_NO_RUNTIME_LINKING)
    if (!opaque) return 0;
    ma_device *d = &((fa_device *)opaque)->device;
    if (d->pContext->backend != ma_backend_aaudio) return 0;
    typedef int32_t (*query_fn)(void *);
    query_fn spatial = (query_fn)ma_dlsym(ma_device_get_log(d), d->pContext->aaudio.hAAudio, "AAudioStream_getSpatializationBehavior");
    query_fn device_id = (query_fn)ma_dlsym(ma_device_get_log(d), d->pContext->aaudio.hAAudio, "AAudioStream_getDeviceId");
    if (!spatial || !device_id) return 0;
    ma_mutex_lock(&d->aaudio.rerouteLock);
    void *stream = d->aaudio.pStreamPlayback;
    const bool opted_out = stream && spatial(stream) == 2;
    int32_t id = opted_out ? device_id(stream) : 0;
    ma_mutex_unlock(&d->aaudio.rerouteLock);
    /* Prewarm is safe even before AAudio assigns an actual media endpoint.
       The negative sentinel never authorizes a headphone or reaches JNI. */
    return id > 0 ? id : (opted_out ? -1 : 0);
#else
    (void)opaque;
    return 0;
#endif
}
void fa_sleep_ms(uint32_t milliseconds) { ma_sleep(milliseconds); }
int64_t fa_device_output_delay_ns(void *opaque) {
    if (!opaque) return -1;
    fa_device *self = opaque;
    ma_device *d = &self->device;
#ifdef MA_HAS_ALSA
    if (d->pContext->backend == ma_backend_alsa && d->alsa.pPCMPlayback && d->playback.internalSampleRate) {
        typedef int (*delay_fn)(ma_snd_pcm_t *, ma_snd_pcm_sframes_t *);
        delay_fn delay = (delay_fn)ma_dlsym(ma_device_get_log(d), d->pContext->alsa.asoundSO, "snd_pcm_delay");
        ma_snd_pcm_sframes_t frames = -1;
        if (!delay || delay(d->alsa.pPCMPlayback, &frames) < 0 || frames < 0 || (uint64_t)frames > INT64_MAX / 1000000000ULL) return -1;
        return (int64_t)frames * 1000000000LL / d->playback.internalSampleRate;
    }
#endif
#ifdef MA_SUPPORT_AAUDIO
    if (d->pContext->backend != ma_backend_aaudio) return -1;
    typedef int32_t (*timestamp_fn)(void *, int32_t, int64_t *, int64_t *);
    typedef int64_t (*written_fn)(void *);
    timestamp_fn timestamp = (timestamp_fn)ma_dlsym(ma_device_get_log(d), d->pContext->aaudio.hAAudio, "AAudioStream_getTimestamp");
    written_fn written = (written_fn)ma_dlsym(ma_device_get_log(d), d->pContext->aaudio.hAAudio, "AAudioStream_getFramesWritten");
    if (!timestamp || !written) return -1;
    /* Protect the stream against the backend's asynchronous route replacement. */
    ma_mutex_lock(&d->aaudio.rerouteLock);
    void *stream = d->aaudio.pStreamPlayback;
    int64_t frame = 0, at = 0, result = -1;
    if (stream && timestamp(stream, 1 /* CLOCK_MONOTONIC */, &frame, &at) == 0) {
        int64_t count = written(stream);
        int64_t rate = d->playback.internalSampleRate;
        if (rate > 0 && frame >= 0 && at > 0 && count >= frame && count - frame <= INT64_MAX / 1000000000LL) {
            const int64_t ahead = (count - frame) * 1000000000LL / rate;
            if (ahead <= INT64_MAX - at) {
                result = at + ahead - (int64_t)fa_monotonic_ns();
                if (result < 0) result = 0;
            }
        }
    }
    ma_mutex_unlock(&d->aaudio.rerouteLock);
    return result;
#else
    (void)d;
    return -1;
#endif
}
/* Clang supplies ARMv7 LDREXD/STREXD; Zig's current ARM atomic type limit is
 * 32 bits even for CPUs that implement the doubleword instructions. */
uint64_t fa_atomic_load64(const uint64_t *p) { return __atomic_load_n(p, __ATOMIC_SEQ_CST); }
void fa_atomic_store64(uint64_t *p, uint64_t v) { __atomic_store_n(p, v, __ATOMIC_SEQ_CST); }
uint64_t fa_atomic_swap64(uint64_t *p, uint64_t v) { return __atomic_exchange_n(p, v, __ATOMIC_SEQ_CST); }
uint64_t fa_atomic_add64(uint64_t *p, uint64_t v) { return __atomic_fetch_add(p, v, __ATOMIC_SEQ_CST); }
bool fa_atomic_compare_exchange64(uint64_t *p, uint64_t expected, uint64_t next) {
    return __atomic_compare_exchange_n(p, &expected, next, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
}
#if defined(_WIN32)
#include <io.h>
static HANDLE positional_file_handle(int fd) {
    if (fd < 0) return INVALID_HANDLE_VALUE;
    HANDLE handle = (HANDLE)_get_osfhandle(fd);
    // The positional decoder never waits for input on pipes or consoles.
    return handle != INVALID_HANDLE_VALUE && GetFileType(handle) == FILE_TYPE_DISK
        ? handle : INVALID_HANDLE_VALUE;
}
int64_t fa_fd_size(int fd) {
    HANDLE handle = positional_file_handle(fd);
    LARGE_INTEGER size;
    return handle != INVALID_HANDLE_VALUE && GetFileSizeEx(handle, &size) ? size.QuadPart : -1;
}
int64_t fa_fd_position(int fd) { return _lseeki64(fd, 0, SEEK_CUR); }
int fa_read_at(int fd, void *p, int n, int64_t offset) {
    HANDLE handle = positional_file_handle(fd);
    if (handle == INVALID_HANDLE_VALUE || n < 0 || offset < 0) return -1;
    if (n == 0) return 0;

    // A CRT descriptor can wrap an overlapped handle, including one already
    // associated with the caller's completion port. A private manual-reset
    // event distinguishes this read from other operations on duplicate handles;
    // its low bit suppresses an IOCP packet referring to our OVERLAPPED.
    HANDLE event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (event == NULL) return -1;
    OVERLAPPED position = {0};
    position.Offset = (DWORD)offset;
    position.OffsetHigh = (DWORD)((uint64_t)offset >> 32);
    position.hEvent = (HANDLE)((uintptr_t)event | (uintptr_t)1);

    DWORD status = ReadFile(handle, p, (DWORD)n, NULL, &position) ? ERROR_SUCCESS : GetLastError();
    if (status == ERROR_IO_PENDING) {
        // FFmpeg's buffer and this stack record must outlive the request even
        // when cancellation wins. Wait on the original, untagged event.
        while (!HasOverlappedIoCompleted(&position)) {
            if (WaitForSingleObject(event, INFINITE) != WAIT_OBJECT_0) ma_sleep(1);
        }
    }
    DWORD read_count = 0;
    if (status == ERROR_SUCCESS || status == ERROR_IO_PENDING)
        status = GetOverlappedResult(handle, &position, &read_count, FALSE) ? ERROR_SUCCESS : GetLastError();
    CloseHandle(event);
    if (status == ERROR_HANDLE_EOF) return 0;
    return status == ERROR_SUCCESS ? (int)read_count : -1;
}
void *fa_fopen_utf8(const char *path) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!n) return NULL;
    wchar_t *wide = malloc((size_t)n * sizeof(wchar_t));
    if (!wide) return NULL;
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, n);
    FILE *file = _wfopen(wide, L"rb"); free(wide); return file;
}
int fa_read_fd(int fd, void *p, int n, const uint32_t *epoch, uint32_t expected) {
    HANDLE handle = (HANDLE)_get_osfhandle(fd);
    if (GetFileType(handle) == FILE_TYPE_PIPE) {
        for (;;) {
            if (epoch && __atomic_load_n(epoch, __ATOMIC_ACQUIRE) != expected) return -1;
            DWORD available = 0;
            if (!PeekNamedPipe(handle, NULL, 0, NULL, &available, NULL))
                return GetLastError() == ERROR_BROKEN_PIPE ? 0 : -1;
            if (available) { if ((DWORD)n > available) n = (int)available; break; }
            ma_sleep(1);
        }
    }
    if (epoch && __atomic_load_n(epoch, __ATOMIC_ACQUIRE) != expected) return -1;
    return _read(fd, p, n);
}
int fa_write_fd(int fd, const void *p, int n, const uint32_t *epoch, uint32_t expected) {
    if (epoch && __atomic_load_n(epoch, __ATOMIC_ACQUIRE) != expected) return -1;
    return _write(fd, p, n);
}
uint64_t fa_monotonic_ns(void) {
    LARGE_INTEGER count, frequency;
    QueryPerformanceCounter(&count); QueryPerformanceFrequency(&frequency);
    return (uint64_t)(count.QuadPart / frequency.QuadPart) * 1000000000ULL +
        (uint64_t)(count.QuadPart % frequency.QuadPart) * 1000000000ULL / frequency.QuadPart;
}
#else
#include <poll.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <pthread.h>
#include <time.h>
#include <sys/socket.h>
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif
int64_t fa_fd_size(int fd) {
#if defined(__APPLE__)
    struct stat s; return fstat(fd, &s) || !S_ISREG(s.st_mode) ? -1 : s.st_size;
#else
    struct stat64 s; return fstat64(fd, &s) || !S_ISREG(s.st_mode) ? -1 : s.st_size;
#endif
}
int64_t fa_fd_position(int fd) {
#if defined(__APPLE__)
    return lseek(fd, 0, SEEK_CUR);
#else
    return lseek64(fd, 0, SEEK_CUR);
#endif
}
int fa_read_at(int fd, void *p, int n, int64_t offset) {
    for (;;) {
#if defined(__APPLE__)
        int r = (int)pread(fd, p, (size_t)n, offset);
#else
        int r = (int)pread64(fd, p, (size_t)n, offset);
#endif
        if (r >= 0 || errno != EINTR) return r;
    }
}
void *fa_fopen_utf8(const char *path) { return fopen(path, "rb"); }
static int wait_fd(int fd, short events, const uint32_t *epoch, uint32_t expected) {
    struct pollfd p = {fd, events, 0};
    for (;;) {
        if (epoch && __atomic_load_n(epoch, __ATOMIC_ACQUIRE) != expected) return -1;
        int r = poll(&p, 1, 25);
        if (r > 0) return (p.revents & POLLNVAL) ? -1 : 0;
        if (r < 0 && errno != EINTR) return -1;
    }
}
int fa_read_fd(int fd, void *p, int n, const uint32_t *epoch, uint32_t expected) {
    for (;;) {
        if (wait_fd(fd, POLLIN, epoch, expected)) return -1;
        int r = (int)read(fd, p, n);
        if (r >= 0 || (errno != EINTR && errno != EAGAIN)) return r;
    }
}
int fa_write_fd(int fd, const void *p, int n, const uint32_t *epoch, uint32_t expected) {
    /* Casting runs on its own worker: block SIGPIPE for that thread so a
     * disconnected receiver is an I/O error instead of process termination. */
    sigset_t blocked; sigemptyset(&blocked); sigaddset(&blocked, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &blocked, NULL);
    for (;;) {
        if (wait_fd(fd, POLLOUT, epoch, expected)) return -1;
        int count = n > 4096 ? 4096 : n;
        int r = (int)send(fd, p, count, MSG_DONTWAIT | MSG_NOSIGNAL);
        if (r < 0 && errno == ENOTSOCK) r = (int)write(fd, p, count);
        if (r >= 0 || (errno != EINTR && errno != EAGAIN)) return r;
    }
}
uint64_t fa_monotonic_ns(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ULL + t.tv_nsec;
}
#endif
