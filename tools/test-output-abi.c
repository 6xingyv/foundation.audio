/* Public C ABI consumer. The test library uses only Miniaudio's null backend.
 * Include the internal header too: its smaller private records must never be
 * confused with fa_output_info records crossing the C/JNI boundary. */
#include "foundation_audio.h"
#include "device.h"
#include <assert.h>
#include <string.h>
#include <stdio.h>
_Static_assert(sizeof(fa_output_pcm_info) == 48, "PCM wire size");
_Static_assert(sizeof(fa_output_advertised_info) == 52, "advertisement wire size");
_Static_assert(offsetof(fa_output_info, device_name) == 3584, "string offset");

int main(void) {
    fa_output_info o;
    fa_engine *e = fa_engine_create(false);
    assert(e && fa_engine_output_info(e, &o));
    assert(o.kind == FA_OUTPUT_DEVICE_VIRTUAL && !strcmp(o.backend_name, "Null"));
    assert(o.callback.channels == 2 && o.callback.encoding == FA_OUTPUT_ENCODING_F32);
    assert(o.callback.channel_map[0] == FA_OUTPUT_CHANNEL_FRONT_LEFT);
    uint32_t old = o.route_generation;

    assert(fa_engine_set_output_layout(e, FA_OUTPUT_LAYOUT_7_1_4, 0));
    assert(fa_engine_output_info(e, &o) && o.callback.channels == 12 && o.route_generation != old);
    assert(o.callback.channel_map[11] == FA_OUTPUT_CHANNEL_TOP_BACK_RIGHT);
    const uint8_t stereo[] = { FA_OUTPUT_CHANNEL_FRONT_LEFT, FA_OUTPUT_CHANNEL_FRONT_RIGHT };
    assert(fa_engine_set_output_channels(e, stereo, sizeof(stereo), 0));

    assert(!fa_engine_use_builtin_headphone_hrir(e));
    assert(fa_engine_head_pose_configure(e, FA_POSE_ROUTE_SOFTWARE_HEADPHONES, FA_POSE_SOURCE_EXTERNAL, NULL));
    assert(fa_engine_use_builtin_headphone_hrir(e));
    assert(fa_engine_head_pose_push(e, fa_engine_head_pose_monotonic_ns(), 1.f, 0.f, 0.f, 0.f));
    assert(fa_engine_head_pose_capabilities(e) & FA_POSE_CAP_TRACKING_FRESH);
    assert(fa_engine_head_pose_recenter(e));
    fa_engine_head_pose_clear(e);

    assert(fa_engine_set_headphone_hrir(e, NULL, 0));
    assert(fa_engine_prepare_joc_asset(e, NULL, 0));
    fa_engine_destroy(e);
    puts("C11 consumer ABI and null-device negotiation pass.");
}
