/* Device-only, read-only AVAudioSession route data. The Swift host still
 * owns category, activation, policy, interruptions and the running output. */
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include "foundation_audio_ios.h"
#include <math.h>
#include <stdatomic.h>

__attribute__((visibility("hidden"))) extern bool fa_ios_set_verified_headphone_route(
    fa_engine *, uint32_t route, uint64_t epoch);
__attribute__((visibility("hidden"))) extern uint32_t fa_ios_headphone_graph_state(fa_engine *);
static _Atomic(uint64_t) route_epoch = 1;

__attribute__((visibility("hidden"))) uint64_t fa_ios_audio_route_epoch(void) {
    // Render only loads the epoch. This performs no Objective-C calls,
    // message delivery, allocation or OS query.
    return atomic_load_explicit(&route_epoch, memory_order_acquire);
}

static void installRouteInvalidation(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // These are process-lifetime observers containing no engine, device,
        // heap payload or Swift closure. Synchronous posting revokes an old
        // HRTF lease even before the host's UI/control observer is scheduled.
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        NSArray<NSNotificationName> *names = @[
            AVAudioSessionRouteChangeNotification,
            AVAudioSessionSpatialPlaybackCapabilitiesChangedNotification,
            AVAudioSessionInterruptionNotification,
            AVAudioSessionMediaServicesWereLostNotification,
            AVAudioSessionMediaServicesWereResetNotification
        ];
        for (NSNotificationName name in names) {
            [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *notification) {
                (void)notification;
                atomic_fetch_add_explicit(&route_epoch, 1, memory_order_acq_rel);
            }];
        }
    });
}

static uint8_t channelLabel(AudioChannelLabel label, BOOL wired) {
    switch (label) {
    case kAudioChannelLabel_Mono: return FA_OUTPUT_CHANNEL_MONO;
    case kAudioChannelLabel_Left: return FA_OUTPUT_CHANNEL_FRONT_LEFT;
    case kAudioChannelLabel_Right: return FA_OUTPUT_CHANNEL_FRONT_RIGHT;
    case kAudioChannelLabel_HeadphonesLeft: return wired ? FA_OUTPUT_CHANNEL_FRONT_LEFT : 0;
    case kAudioChannelLabel_HeadphonesRight: return wired ? FA_OUTPUT_CHANNEL_FRONT_RIGHT : 0;
    case kAudioChannelLabel_Center: return FA_OUTPUT_CHANNEL_FRONT_CENTER;
    case kAudioChannelLabel_LFEScreen: return FA_OUTPUT_CHANNEL_LFE;
    // Apple's 7.1 layout can report both Ls/Rs and Lrs/Rrs.
    case kAudioChannelLabel_LeftSurround: return FA_OUTPUT_CHANNEL_SIDE_LEFT;
    case kAudioChannelLabel_RightSurround: return FA_OUTPUT_CHANNEL_SIDE_RIGHT;
    case kAudioChannelLabel_RearSurroundLeft: return FA_OUTPUT_CHANNEL_BACK_LEFT;
    case kAudioChannelLabel_RearSurroundRight: return FA_OUTPUT_CHANNEL_BACK_RIGHT;
    case kAudioChannelLabel_LeftCenter: return FA_OUTPUT_CHANNEL_FRONT_LEFT_OF_CENTER;
    case kAudioChannelLabel_RightCenter: return FA_OUTPUT_CHANNEL_FRONT_RIGHT_OF_CENTER;
    case kAudioChannelLabel_CenterSurround:
    case kAudioChannelLabel_CenterSurroundDirect: return FA_OUTPUT_CHANNEL_BACK_CENTER;
    case kAudioChannelLabel_LeftSurroundDirect: return FA_OUTPUT_CHANNEL_SIDE_LEFT;
    case kAudioChannelLabel_RightSurroundDirect: return FA_OUTPUT_CHANNEL_SIDE_RIGHT;
    case kAudioChannelLabel_TopCenterSurround: return FA_OUTPUT_CHANNEL_TOP_CENTER;
    case kAudioChannelLabel_VerticalHeightLeft: return FA_OUTPUT_CHANNEL_TOP_FRONT_LEFT;
    case kAudioChannelLabel_VerticalHeightCenter: return FA_OUTPUT_CHANNEL_TOP_FRONT_CENTER;
    case kAudioChannelLabel_VerticalHeightRight: return FA_OUTPUT_CHANNEL_TOP_FRONT_RIGHT;
    case kAudioChannelLabel_TopBackLeft: return FA_OUTPUT_CHANNEL_TOP_BACK_LEFT;
    case kAudioChannelLabel_TopBackCenter: return FA_OUTPUT_CHANNEL_TOP_BACK_CENTER;
    case kAudioChannelLabel_TopBackRight: return FA_OUTPUT_CHANNEL_TOP_BACK_RIGHT;
    default: return 0; // Do not infer labels for a missing/ambiguous map.
    }
}

static BOOL routeMap(AVAudioSessionPortDescription *port, fa_ios_output_route_status_v1 *out) {
    const uint32_t count = out->output_channels;
    NSArray<AVAudioSessionChannelDescription *> *channels = port.channels;
    if (count < 1 || count > FA_OUTPUT_MAP_CAPACITY || channels.count != count) return NO;
    // Apple identifies a channel by port UID and array index, not a
    // promised base. Only accept one complete zero- or one-based map;
    // mixed endpoints, duplicates and gaps cannot become stereo proof.
    BOOL hasZero = NO, hasCount = NO;
    for (AVAudioSessionChannelDescription *channel in channels) {
        hasZero = hasZero || channel.channelNumber == 0;
        hasCount = hasCount || channel.channelNumber == count;
    }
    if (hasZero == hasCount) return NO;
    const NSUInteger first = hasZero ? 0 : 1;
    uint8_t map[FA_OUTPUT_MAP_CAPACITY] = {0};
    uint32_t used = 0;
    const BOOL headphone_labels_allowed = (out->flags & (FA_IOS_ROUTE_WIRED_HEADPHONES | FA_IOS_ROUTE_BLUETOOTH_A2DP)) != 0;
    BOOL leftHeadphone = NO, rightHeadphone = NO;
    for (AVAudioSessionChannelDescription *channel in channels) {
        const NSUInteger number = channel.channelNumber;
        leftHeadphone = leftHeadphone || channel.channelLabel == kAudioChannelLabel_HeadphonesLeft;
        rightHeadphone = rightHeadphone || channel.channelLabel == kAudioChannelLabel_HeadphonesRight;
        const uint8_t position = channelLabel(channel.channelLabel, headphone_labels_allowed);
        if (number < first || number - first >= count || map[number - first] || !position ||
            (position == FA_OUTPUT_CHANNEL_MONO && count != 1) || (used & (UINT32_C(1) << position)) ||
            ![channel.owningPortUID isEqualToString:port.UID]) return NO;
        used |= UINT32_C(1) << position;
        map[number - first] = position;
    }
    for (uint32_t i = 0; i < count; ++i) out->channel_map[i] = map[i];
    if (count == 2 && leftHeadphone && rightHeadphone) out->flags |= FA_IOS_ROUTE_HEADPHONE_LABELS;
    return YES;
}
static int64_t nanosecondsOrUnknown(double seconds) {
    return isfinite(seconds) && seconds >= 0 && seconds <= 60 ? (int64_t)llround(seconds * 1.0e9) : -1;
}

static BOOL readRoute(bool active, fa_ios_output_route_status_v1 *out) {
    installRouteInvalidation();
    const uint64_t epoch = fa_ios_audio_route_epoch();
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSArray<AVAudioSessionPortDescription *> *outputs = session.currentRoute.outputs;
    out->route_epoch = epoch;
    out->ports = (uint32_t)MIN(outputs.count, UINT32_MAX);
    out->io_buffer_duration_ns = -1;
    out->output_latency_ns = -1;
    AVAudioSessionPortDescription *single = outputs.count == 1 ? outputs.firstObject : nil;
    if (single) {
        NSString *kind = single.portType;
        out->flags |= FA_IOS_ROUTE_SINGLE_PORT;
        if ([kind isEqualToString:AVAudioSessionPortHeadphones]) out->flags |= FA_IOS_ROUTE_WIRED_HEADPHONES;
        if ([kind isEqualToString:AVAudioSessionPortBuiltInSpeaker] ||
            [kind isEqualToString:AVAudioSessionPortBuiltInReceiver]) out->flags |= FA_IOS_ROUTE_BUILTIN;
        if ([kind isEqualToString:AVAudioSessionPortBluetoothA2DP]) out->flags |= FA_IOS_ROUTE_BLUETOOTH_A2DP;
        if ([kind isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
            [kind isEqualToString:AVAudioSessionPortBluetoothHFP] ||
            [kind isEqualToString:AVAudioSessionPortBluetoothLE]) out->flags |= FA_IOS_ROUTE_BLUETOOTH;
        if ([kind isEqualToString:AVAudioSessionPortAirPlay]) out->flags |= FA_IOS_ROUTE_AIRPLAY;
        if ([kind isEqualToString:AVAudioSessionPortUSBAudio] ||
            [kind isEqualToString:AVAudioSessionPortHDMI]) out->flags |= FA_IOS_ROUTE_DIGITAL;
    }
    for (AVAudioSessionPortDescription *port in outputs) {
        // This is a system capability/preference report, not proof that
        // RemoteIO's current PCM is undergoing spatialization.
        if (port.isSpatialAudioEnabled) out->flags |= FA_IOS_ROUTE_SYSTEM_SPATIAL_CAPABILITY;
    }
    if (active && outputs.count != 0) {
        out->flags |= FA_IOS_ROUTE_SESSION_ACTIVE;
        const double rate = session.sampleRate;
        if (isfinite(rate) && rate > 0) out->hardware_sample_rate = rate;
        out->io_buffer_duration_ns = nanosecondsOrUnknown(session.IOBufferDuration);
        out->output_latency_ns = nanosecondsOrUnknown(session.outputLatency);
        const NSInteger count = session.outputNumberOfChannels;
        const NSInteger maximum = session.maximumOutputNumberOfChannels;
        if (count > 0 && count <= UINT32_MAX) out->output_channels = (uint32_t)count;
        if (maximum > 0 && maximum <= UINT32_MAX) out->maximum_output_channels = (uint32_t)maximum;
        if (single && routeMap(single, out)) out->flags |= FA_IOS_ROUTE_LABELS_KNOWN;
    }
    return fa_ios_audio_route_epoch() == epoch;
}

static bool dryStereo(const fa_ios_output_route_status_v1 *s) {
    const uint32_t wanted = FA_IOS_ROUTE_SESSION_ACTIVE | FA_IOS_ROUTE_SINGLE_PORT | FA_IOS_ROUTE_LABELS_KNOWN;
    return (s->flags & wanted) == wanted && !(s->flags & FA_IOS_ROUTE_SYSTEM_SPATIAL_CAPABILITY) &&
        s->output_channels == 2 && s->channel_map[0] == FA_OUTPUT_CHANNEL_FRONT_LEFT &&
        s->channel_map[1] == FA_OUTPUT_CHANNEL_FRONT_RIGHT;
}
static bool wiredDryStereo(const fa_ios_output_route_status_v1 *s) {
    return dryStereo(s) && (s->flags & FA_IOS_ROUTE_WIRED_HEADPHONES);
}
static bool verifiedBluetooth(const fa_ios_output_route_status_v1 *s, const char *confirmed_uid) {
    if (!dryStereo(s) || !(s->flags & FA_IOS_ROUTE_BLUETOOTH_A2DP)) return false;
    if (s->flags & FA_IOS_ROUTE_HEADPHONE_LABELS) return true;
    if (!confirmed_uid || !*confirmed_uid) return false;
    NSString *uid = [NSString stringWithUTF8String:confirmed_uid];
    NSArray<AVAudioSessionPortDescription *> *ports = [AVAudioSession sharedInstance].currentRoute.outputs;
    return uid != nil && ports.count == 1 &&
        [ports.firstObject.portType isEqualToString:AVAudioSessionPortBluetoothA2DP] &&
        [ports.firstObject.UID isEqualToString:uid] && fa_ios_audio_route_epoch() == s->route_epoch;
}

bool fa_ios_engine_output_route_status_v1(fa_engine *engine, bool session_active,
                                           fa_ios_output_route_status_v1 *output) {
    if (!output) return false;
    @autoreleasepool {
        fa_ios_output_route_status_v1 snapshot = {0};
        if (!readRoute(session_active, &snapshot)) return false;
        const uint32_t graph = engine && dryStereo(&snapshot) ? fa_ios_headphone_graph_state(engine) : 0;
        if (wiredDryStereo(&snapshot) || verifiedBluetooth(&snapshot, NULL) ||
            ((snapshot.flags & FA_IOS_ROUTE_BLUETOOTH_A2DP) && (graph & 1u))) {
            snapshot.flags |= FA_IOS_ROUTE_HRTF_CANDIDATE;
            if (graph & 1u) snapshot.flags |= FA_IOS_ROUTE_HRTF_ARMED;
            if (graph & 2u) snapshot.flags |= FA_IOS_ROUTE_HRTF_RENDERING;
        }
        if (snapshot.route_epoch != fa_ios_audio_route_epoch()) return false;
        *output = snapshot;
        return true;
    }
}
bool fa_ios_engine_set_wired_headphones_v1(fa_engine *engine, bool enabled, bool session_active) {
    if (!engine) return false;
    @autoreleasepool {
        fa_ios_output_route_status_v1 route = {0};
        const BOOL stable = readRoute(session_active, &route);
        if (stable && enabled && wiredDryStereo(&route))
            return fa_ios_set_verified_headphone_route(engine, 2, route.route_epoch);
        const uint32_t dry = stable && (route.flags & FA_IOS_ROUTE_SYSTEM_SPATIAL_CAPABILITY) ? 1 : 0;
        const bool disabled = fa_ios_set_verified_headphone_route(engine, dry, 0);
        return !enabled && disabled;
    }
}


bool fa_ios_engine_set_headphones_v2(fa_engine *engine, bool enabled, bool session_active,
                                      const char *confirmed_bluetooth_uid, bool head_tracking) {
    if (!engine) return false;
    @autoreleasepool {
        fa_ios_output_route_status_v1 route = {0};
        const BOOL stable = readRoute(session_active, &route);
        const bool wired = stable && wiredDryStereo(&route);
        const bool wireless = stable && verifiedBluetooth(&route, confirmed_bluetooth_uid);
        if (enabled && (wired || wireless) && fa_ios_audio_route_epoch() == route.route_epoch) {
            return fa_ios_set_verified_headphone_route(engine, wireless && head_tracking ? 3 : 2, route.route_epoch);
        }
        const uint32_t dry = stable && (route.flags & FA_IOS_ROUTE_SYSTEM_SPATIAL_CAPABILITY) ? 1 : 0;
        const bool disabled = fa_ios_set_verified_headphone_route(engine, dry, 0);
        return !enabled && disabled;
    }
}
