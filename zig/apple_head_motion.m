/* Native Apple-headphone pose input for foundation.audio.
 * Built only with the explicit Apple SDK build option. */
#import <CoreMotion/CoreMotion.h>
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#include <stdbool.h>
#include <stdint.h>
#include <math.h>

extern uint64_t fa_monotonic_ns(void);
typedef void (*FAPoseSink)(void *, bool, uint64_t, float, float, float, float);

__attribute__((availability(macos,introduced=14.0)))
__attribute__((availability(ios,introduced=14.0)))
@interface FAAppleHeadMotion : NSObject <CMHeadphoneMotionManagerDelegate>
@property(nonatomic, strong) CMHeadphoneMotionManager *manager;
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, strong) NSLock *guard;
@property(nonatomic, assign) void *context;
@property(nonatomic, assign) FAPoseSink sink;
@property(nonatomic, assign) BOOL disconnected;
@property(nonatomic, assign) uint64_t acceptAfterNs;
#if TARGET_OS_IOS
@property(nonatomic, assign) int poseConvention; // 0 unknown, +1 active, -1 inverse
@property(nonatomic, assign) CMQuaternion previousPose;
@property(nonatomic, assign) uint64_t previousPoseNs;
@property(nonatomic, assign) NSInteger previousSensorLocation;
#endif
@end

@implementation FAAppleHeadMotion
- (void)headphoneMotionManagerDidDisconnect:(CMHeadphoneMotionManager *)manager {
    (void)manager;
    [self.guard lock];
    self.disconnected = YES;
#if TARGET_OS_IOS
    self.poseConvention = 0;
    self.previousPoseNs = 0;
#endif
    if (self.sink) self.sink(self.context, false, 0, 0, 0, 0, 0);
    [self.guard unlock];
}

- (void)headphoneMotionManagerDidConnect:(CMHeadphoneMotionManager *)manager {
    (void)manager;
    [self.guard lock];
    // A motion block queued before disconnect must not establish a new center.
    if (self.disconnected) self.acceptAfterNs = fa_monotonic_ns();
    self.disconnected = NO;
    [self.guard unlock];
}
@end

/* Never start Core Motion without a purpose string, since Apple documents a
 * host app crash on iOS/macOS when NSMotionUsageDescription is missing. */
static bool hostDeclaresMotionUse(void) {
    id value = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSMotionUsageDescription"];
    return [value isKindOfClass:[NSString class]] && [(NSString *)value length] != 0;
}

__attribute__((availability(macos,introduced=14.0)))
__attribute__((availability(ios,introduced=14.0)))
static bool canUseHeadMotion(void) {
    if (!hostDeclaresMotionUse()) return false;
    CMAuthorizationStatus status = [CMHeadphoneMotionManager authorizationStatus];
    return status != CMAuthorizationStatusDenied && status != CMAuthorizationStatusRestricted;
}

__attribute__((visibility("hidden"))) bool fa_apple_pose_available(void) {
    @autoreleasepool {
        if (@available(macOS 14.0, iOS 14.0, *)) {
            if (!canUseHeadMotion()) return false;
            CMHeadphoneMotionManager *manager = [[CMHeadphoneMotionManager alloc] init];
            return manager.deviceMotionAvailable;
        }
        return false;
    }
}

/* Map from CMLogItem's boot timestamp to foundation's monotonic clock via
 * current sample age. Reject mismatched epoch / suspended / badly stale
 * samples instead of substituting a guessed or arrival-only timestamp. */
static bool poseTime(CMDeviceMotion *motion, uint64_t *measurement_ns) {
    const double age_seconds = [NSProcessInfo processInfo].systemUptime - motion.timestamp;
    if (!isfinite(age_seconds) || age_seconds < 0.0 || age_seconds > 0.250) return false;
    const uint64_t age = (uint64_t)llround(age_seconds * 1e9);
    const uint64_t now = fa_monotonic_ns();
    if (age > now) return false;
    *measurement_ns = now - age;
    return true;
}

#if TARGET_OS_IOS
// Do not infer quaternion direction from Euler labels. Core Motion gives the
// processed gravity vector in the headphone frame and local angular velocity.
// Use independent measurements to resolve active vs passive convention.
static CMQuaternion conjugatePose(CMQuaternion q) {
    return (CMQuaternion){.x=-q.x,.y=-q.y,.z=-q.z,.w=q.w};
}
static CMQuaternion multiplyPose(CMQuaternion a, CMQuaternion b) {
    return (CMQuaternion){
        .w=a.w*b.w-a.x*b.x-a.y*b.y-a.z*b.z,
        .x=a.w*b.x+a.x*b.w+a.y*b.z-a.z*b.y,
        .y=a.w*b.y-a.x*b.z+a.y*b.w+a.z*b.x,
        .z=a.w*b.z+a.x*b.y-a.y*b.x+a.z*b.w
    };
}
static double gyroAgreement(CMQuaternion q, CMRotationRate rate) {
    const double magnitude=sqrt(q.x*q.x+q.y*q.y+q.z*q.z);
    const double speed=sqrt(rate.x*rate.x+rate.y*rate.y+rate.z*rate.z);
    if (!isfinite(speed) || speed<0.20 || magnitude<0.001) return -2;
    const double dot=q.x*rate.x+q.y*rate.y+q.z*rate.z;
    return (q.w<0 ? -dot:dot)/(magnitude*speed);
}
static double gravityError(CMQuaternion active, CMAcceleration gravity) {
    CMQuaternion down={.x=0,.y=0,.z=-1,.w=0};
    CMQuaternion expected=multiplyPose(multiplyPose(conjugatePose(active),down),active);
    return hypot(hypot(expected.x-gravity.x,expected.y-gravity.y),expected.z-gravity.z);
}
static BOOL checkedActivePose(FAAppleHeadMotion *bridge, CMDeviceMotion *motion, uint64_t timestamp, CMQuaternion *output) {
    CMQuaternion q=motion.attitude.quaternion;
    const double norm=sqrt(q.w*q.w+q.x*q.x+q.y*q.y+q.z*q.z);
    if (!isfinite(norm) || norm<0.5 || norm>1.5) return NO;
    q=(CMQuaternion){.w=q.w/norm,.x=q.x/norm,.y=q.y/norm,.z=q.z/norm};
    NSInteger location=motion.sensorLocation;
    if (bridge.previousPoseNs && bridge.previousSensorLocation != location) {
        bridge.poseConvention=0;bridge.previousPoseNs=0;
        if (bridge.sink) bridge.sink(bridge.context,false,0,0,0,0,0);
    }
    CMQuaternion previous=bridge.previousPose;
    const uint64_t previousNs=bridge.previousPoseNs;
    if (previousNs && timestamp<=previousNs) return NO;
    bridge.previousPose=q;bridge.previousPoseNs=timestamp;bridge.previousSensorLocation=location;
    if (!bridge.poseConvention) {
        const double activeError=gravityError(q,motion.gravity);
        const double inverseError=gravityError(conjugatePose(q),motion.gravity);
        if (isfinite(activeError) && isfinite(inverseError)) {
            if (activeError<0.15 && inverseError-activeError>0.06) bridge.poseConvention=1;
            else if (inverseError<0.15 && activeError-inverseError>0.06) bridge.poseConvention=-1;
        }
        if (!bridge.poseConvention && previousNs && timestamp-previousNs<=UINT64_C(150000000)) {
            const double a=gyroAgreement(multiplyPose(conjugatePose(previous),q),motion.rotationRate);
            const double b=gyroAgreement(multiplyPose(previous,conjugatePose(q)),motion.rotationRate);
            if (a>=0.8 && b>=-1 && a-b>0.4) bridge.poseConvention=1;
            else if (b>=0.8 && a>=-1 && b-a>0.4) bridge.poseConvention=-1;
        }
        if (!bridge.poseConvention) return NO; // motion not yet discriminating; fixed binaural still audible
        if (previousNs && timestamp-previousNs<=UINT64_C(150000000) && bridge.sink) {
            CMQuaternion center=bridge.poseConvention==1 ? previous:conjugatePose(previous);
            bridge.sink(bridge.context,true,previousNs,center.w,center.x,center.y,center.z);
        }
    }
    *output=bridge.poseConvention==1 ? q:conjugatePose(q);
    return YES;
}
#endif

__attribute__((visibility("hidden"))) void *fa_apple_pose_start(void *context, FAPoseSink sink) {
    @autoreleasepool {
        if (@available(macOS 14.0, iOS 14.0, *)) {
            if (!context || !sink || !canUseHeadMotion()) return NULL;
            FAAppleHeadMotion *bridge = [[FAAppleHeadMotion alloc] init];
            bridge.manager = [[CMHeadphoneMotionManager alloc] init];
            if (!bridge.manager.deviceMotionAvailable) return NULL;
            bridge.queue = [[NSOperationQueue alloc] init];
            bridge.queue.name = @"foundation.audio.headphone-motion";
            bridge.queue.maxConcurrentOperationCount = 1;
            bridge.guard = [[NSLock alloc] init];
            if (!bridge.queue || !bridge.guard) return NULL;
            bridge.context = context;
            bridge.sink = sink;
            bridge.manager.delegate = bridge;
            [bridge.manager startConnectionStatusUpdates];
            __weak FAAppleHeadMotion *weakBridge = bridge;
            [bridge.manager startDeviceMotionUpdatesToQueue:bridge.queue
                                                withHandler:^(CMDeviceMotion *motion, NSError *error) {
                FAAppleHeadMotion *active = weakBridge;
                if (!active) return;
                [active.guard lock];
                if (active.sink && !active.disconnected) {
                    if (error || !motion) {
#if TARGET_OS_IOS
                        active.poseConvention=0;active.previousPoseNs=0;
#endif
                        active.sink(active.context, false, 0, 0, 0, 0, 0);
                    } else {
                        uint64_t timestamp;
                        if (poseTime(motion, &timestamp) && timestamp > active.acceptAfterNs) {
#if TARGET_OS_IOS
                            CMQuaternion q;
                            if (checkedActivePose(active,motion,timestamp,&q))
                                active.sink(active.context,true,timestamp,q.w,q.x,q.y,q.z);
#else
                            const CMQuaternion q = motion.attitude.quaternion;
                            active.sink(active.context, true, timestamp, q.w, q.x, q.y, q.z);
#endif
                        }
                    }
                }
                [active.guard unlock];
            }];
            return (__bridge_retained void *)bridge;
        }
        return NULL;
    }
}

__attribute__((visibility("hidden"))) void fa_apple_pose_stop(void *handle) {
    @autoreleasepool {
        if (@available(macOS 14.0, iOS 14.0, *)) {
            FAAppleHeadMotion *bridge = (__bridge_transfer FAAppleHeadMotion *)handle;
            // Wait for a callback holding the guard and revoke the sink before
            // stopping. Queued callbacks can see the object but not Zig memory.
            [bridge.guard lock];
            bridge.sink = NULL;
            bridge.context = NULL;
            [bridge.guard unlock];
            bridge.manager.delegate = nil;
            [bridge.manager stopDeviceMotionUpdates];
            [bridge.manager stopConnectionStatusUpdates];
            [bridge.queue cancelAllOperations];
        }
    }
}
