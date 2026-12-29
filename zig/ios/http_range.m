// iPhoneOS-only HTTP byte source. Nothing here runs on the render thread.
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <os/log.h>
#include "foundation_audio_ios.h"
#include <limits.h>
#include <math.h>
#include <string.h>
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

static BOOL bellPlaybackDiagnosticsEnabled(void) {
    static BOOL enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            id flag = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"BellPlaybackDiagnostics"];
            enabled = flag == nil || CFGetTypeID((__bridge CFTypeRef)flag) != CFBooleanGetTypeID() ||
                      [(NSNumber *)flag boolValue];
        }
    });
    return enabled;
}

static void bellPlaybackLog(const char *stage, NSInteger http, const char *domain, NSInteger code) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.mocharealm.bell.playback", "native"); });
    os_log_with_type(log, OS_LOG_TYPE_DEFAULT,
                     "stage=%{public}s http=%{public}ld domain=%{public}s code=%{public}ld",
                     stage, (long)http, domain, (long)code);
}

// Called only by native device/control and decoder workers, never render.
void fa_ios_log_device_result(int stage, int code) {
    if (bellPlaybackDiagnosticsEnabled())
        bellPlaybackLog(stage == 0 ? (code == 0 ? "device_opened" : "device_open_failed") :
                        (code == 0 ? "device_started" : "device_start_failed"), 0, "miniaudio", code);
}

void fa_ios_log_worker_stage(int stage, const char *reason) {
    if (!bellPlaybackDiagnosticsEnabled()) return;
    static const char *const stages[] = {
        "decoder_scheduled", "decoder_failed", "engine_command_failed", "scene_pump_failed",
        "wide_pump_failed", "stream_pump_failed", "pcm_pump_failed"
    };
    if (stage < 0 || (size_t)stage >= sizeof(stages)/sizeof(stages[0])) return;
    // The Zig caller supplies a compile-time error identifier, not external
    // metadata. Reject unexpected characters defensively.
    if (!reason) reason = "none";
    size_t length = strnlen(reason, 65);
    if (length == 0 || length > 64) reason = "unknown";
    else for (size_t i = 0; i < length; ++i) {
        unsigned char c = (unsigned char)reason[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
              (c >= '0' && c <= '9') || c == '_')) { reason = "unknown"; break; }
    }
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.mocharealm.bell.playback", "native"); });
    os_log_with_type(log, OS_LOG_TYPE_DEFAULT, "stage=%{public}s domain=zig reason=%{public}s", stages[stage], reason);
}

// One numeric sample per decoder source or explicit seek; never render.
void fa_ios_log_first_pcm(int64_t target_ms, int64_t pts, int64_t frame_pts, int64_t origin,
                          int32_t tb_num, int32_t tb_den, uint32_t rate, int32_t sample_rate,
                          uint64_t converted, uint64_t dropped, int64_t delay, int64_t verified_us) {
    if (!bellPlaybackDiagnosticsEnabled()) return;
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.mocharealm.bell.playback", "native"); });
    os_log_with_type(log, OS_LOG_TYPE_DEFAULT,
        "stage=first_pcm_clock target_ms=%{public}lld pts=%{public}lld frame_pts=%{public}lld origin=%{public}lld tb_num=%{public}d tb_den=%{public}d rate=%{public}u sample_rate=%{public}d converted=%{public}llu dropped=%{public}llu swr_delay=%{public}lld verified_us=%{public}lld",
        (long long)target_ms, (long long)pts, (long long)frame_pts, (long long)origin,
        tb_num, tb_den, rate, sample_rate, (unsigned long long)converted,
        (unsigned long long)dropped, (long long)delay, (long long)verified_us);
}

// The FFmpeg worker can make several small reads per buffered response.
static const int64_t kRangeBytes = 512 * 1024;
static const int64_t kReadTimeoutNs = 30LL * NSEC_PER_SEC;
static const uint64_t kTimelineLimitMs = UINT64_C(1000000000000);
enum { kStreamBytes = 256 * 1024, kStreamHigh = 192 * 1024, kStreamLow = 64 * 1024 };

// For HTTP 200 only. Backpressure keeps our copied body bounded; the serial
// URLSession delegate may hold its current system-owned delivery while a full
// ring drains. No source/control/render lock is held while it waits.
@interface FAFoundationSequentialBody : NSObject
- (instancetype)initWithLength:(int64_t)length;
- (void)append:(NSData *)data task:(NSURLSessionDataTask *)task;
- (int)read:(int64_t)offset bytes:(uint8_t *)buffer count:(int)count task:(NSURLSessionDataTask *)task;
- (void)finish:(BOOL)passed;
@end

@implementation FAFoundationSequentialBody {
    NSCondition *_gate;
    NSMutableData *_ring;
    NSUInteger _read;
    NSUInteger _used;
    int64_t _length;
    int64_t _received;
    int64_t _consumed;
    BOOL _finished;
    BOOL _failed;
    BOOL _suspended;
}

- (instancetype)initWithLength:(int64_t)length {
    self = [super init];
    if (!self) return nil;
    _gate = [NSCondition new];
    _ring = [NSMutableData dataWithLength:kStreamBytes];
    _length = length; // -1 for a clean, unknown-length chunked response.
    return self;
}

- (void)append:(NSData *)data task:(NSURLSessionDataTask *)task {
    // enumerateBytesUsingBlock avoids coalescing an NSURLSession delivery.
    [data enumerateByteRangesUsingBlock:^(const void *bytes, NSRange range, BOOL *stop) {
        const uint8_t *input = bytes;
        NSUInteger remaining = range.length;
        [_gate lock];
        while (remaining > 0) {
            while (!_finished && _used == kStreamBytes) [_gate wait];
            if (_finished) { *stop = YES; break; }
            const NSUInteger write = (_read + _used) % kStreamBytes;
            const NSUInteger amount = MIN(remaining, MIN(kStreamBytes - _used, kStreamBytes - write));
            if ((uint64_t)amount > (uint64_t)(INT64_MAX - _received) ||
                (_length >= 0 && (uint64_t)amount > (uint64_t)(_length - _received))) {
                _failed = _finished = YES;
                [_gate broadcast];
                [task cancel];
                *stop = YES;
                break;
            }
            memcpy((uint8_t *)_ring.mutableBytes + write, input, amount);
            input += amount;
            remaining -= amount;
            _received += (int64_t)amount;
            _used += amount;
            if (!_suspended && _used >= kStreamHigh) {
                _suspended = YES;
                [task suspend];
            }
            [_gate broadcast];
        }
        [_gate unlock];
    }];
}

- (int)read:(int64_t)offset bytes:(uint8_t *)buffer count:(int)count task:(NSURLSessionDataTask *)task {
    [_gate lock];
    if (offset != _consumed) {
        [_gate unlock];
        return -1;
    }
    const NSUInteger minimum = (NSUInteger)MIN(count, 8192);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
    while (!_finished && _used < minimum) {
        if (![_gate waitUntilDate:deadline] && !_finished && _used < minimum) {
            _failed = _finished = YES;
            [_gate broadcast];
            [task cancel];
        }
    }
    if (_failed) {
        [_gate unlock];
        return -1;
    }
    const NSUInteger amount = MIN((NSUInteger)count, _used);
    const NSUInteger front = MIN(amount, kStreamBytes - _read);
    const uint8_t *data = _ring.bytes;
    memcpy(buffer, data + _read, front);
    if (front < amount) memcpy(buffer + front, data, amount - front);
    _read = (_read + amount) % kStreamBytes;
    _used -= amount;
    _consumed += (int64_t)amount;
    if (_suspended && _used <= kStreamLow && !_finished) {
        _suspended = NO;
        [task resume];
    }
    [_gate broadcast];
    [_gate unlock];
    return (int)amount;
}

- (void)finish:(BOOL)passed {
    [_gate lock];
    if (!_finished) {
        _failed = !passed || (_length >= 0 && _received != _length);
        _finished = YES;
        [_gate broadcast];
    }
    [_gate unlock];
}
@end

@class FACompleteSpool;
@interface FAFoundationRangeFlight : NSObject
@property(nonatomic, strong) NSURLSessionDataTask *task;
@property(nonatomic, strong) dispatch_semaphore_t ready;
@property(nonatomic, strong) NSMutableData *data;
@property(nonatomic, strong) FAFoundationSequentialBody *sequential;
@property(nonatomic, copy) NSString *validator;
@property(nonatomic) BOOL persistable;
@property(nonatomic) int64_t offlineExpiry;
@property(nonatomic, strong) FACompleteSpool *complete;
@property(nonatomic) int64_t first;
@property(nonatomic) int64_t lastRequested;
@property(nonatomic) int64_t total;
@property(nonatomic) NSUInteger expected;
@property(nonatomic) BOOL done;
@property(nonatomic) BOOL passed;
@end
@implementation FAFoundationRangeFlight
@end

// Signed arithmetic is intentional: fa_source's negative values are errors.
static BOOL readNonnegative(NSString *str, int64_t *out) {
    if (str.length == 0) return NO;
    int64_t value = 0;
    for (NSUInteger i = 0; i < str.length; ++i) {
        const unichar c = [str characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
        const int64_t digit = c - '0';
        if (value > (INT64_MAX - digit) / 10) return NO;
        value = value * 10 + digit;
    }
    *out = value;
    return YES;
}

static BOOL parseContentRange(NSString *header, int64_t *first, int64_t *last, int64_t *total) {
    if (header.length > 100 || ![header hasPrefix:@"bytes "]) return NO;
    NSArray<NSString *> *parts = [[header substringFromIndex:6] componentsSeparatedByString:@"/"];
    if (parts.count != 2 || !readNonnegative(parts[1], total)) return NO;
    NSArray<NSString *> *range = [parts[0] componentsSeparatedByString:@"-"];
    return range.count == 2 && readNonnegative(range[0], first) && readNonnegative(range[1], last) &&
           *first <= *last && *last < *total;
}

// Per-account, bounded direct-mapped cache of completed 206 flights. No URL,
// ETag, note, token, media id or filename is persisted. The first flight of
// EVERY new source goes to the server to prove access and representation.
static BOOL lowerHex(NSString *text, NSUInteger size) {
    if (text.length != size) return NO;
    for (NSUInteger i = 0; i < size; i++) {
        unichar c = [text characterAtIndex:i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return NO;
    }
    return YES;
}
static int openCacheDirectory(NSString *owner) {
    if (!lowerHex(owner,64)) return -1;
    NSString *root = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!root) return -1;
    const int flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW;
    int fd = open(root.fileSystemRepresentation, flags);
    for (NSString *part in @[@"Bell", @"v1", owner, @"stream-v1"]) {
        if (fd < 0) return -1;
        int next = openat(fd, part.fileSystemRepresentation, flags);
        close(fd);
        fd = next;
    }
    return fd;
}
static NSData *boundedAt(int directory, NSString *leaf, NSUInteger max) {
    if (directory < 0 || !leaf) return nil;
    int fd = openat(directory, leaf.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return nil;
    struct stat st;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_size < 0 || (uint64_t)st.st_size > max) {
        close(fd); return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)st.st_size];
    uint8_t *p = data.mutableBytes;
    size_t off = 0;
    while (off < data.length) {
        ssize_t n = read(fd, p + off, data.length - off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { close(fd); return nil; }
        off += (size_t)n;
    }
    close(fd);
    return data;
}
static NSData *cacheDigest(NSData *input) {
    if (!input || input.length > UINT32_MAX) return nil;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(input.bytes, (CC_LONG)input.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}
static BOOL strongRangeETag(NSString *tag) {
    if (tag.length < 2 || tag.length > 2048 || [tag characterAtIndex:0] != '"' ||
        [tag characterAtIndex:tag.length-1] != '"') return NO;
    for (NSUInteger i=1; i+1<tag.length; i++) {
        unichar c = [tag characterAtIndex:i];
        if (c != 0x21 && !(c >= 0x23 && c <= 0x7e) && !(c >= 0x80 && c <= 0xff)) return NO;
    }
    return YES;
}
static BOOL responseMayPersist(NSHTTPURLResponse *response) {
    NSString *cc = [response valueForHTTPHeaderField:@"Cache-Control"].lowercaseString;
    NSString *pragma = [response valueForHTTPHeaderField:@"Pragma"].lowercaseString;
    if ([cc containsString:@"no-store"]) return NO;
    (void)pragma; // partial range reuse in a new source always revalidates strongly
    NSString *vary = [[response valueForHTTPHeaderField:@"Vary"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    // Accept-Encoding is pinned to identity; don't cache unknown negotiated variants.
    return !vary.length || [vary caseInsensitiveCompare:@"Accept-Encoding"] == NSOrderedSame;
}

@interface FADiskWriteGate : NSObject {
@public atomic_bool valid;
}
@end
@implementation FADiskWriteGate
- (instancetype)init { self = [super init]; if (self) atomic_init(&valid, true); return self; }
@end

static NSString *cachePolicyAt(int dir) {
    NSData *bytes = boundedAt(dir, @"policy", 64);
    return bytes ? [[NSString alloc] initWithData:bytes encoding:NSASCIIStringEncoding] : nil;
}
static NSData *blockTag(NSArray *identity, NSString *epoch, uint64_t slots, NSString **name) {
    if (!slots || !identity || !epoch) return nil;
    NSData *tag = cacheDigest([NSPropertyListSerialization dataWithPropertyList:identity
                           format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil]);
    if (!tag) return nil;
    const uint8_t *b = tag.bytes;
    uint64_t h = 0;
    for (NSUInteger i = 0; i < 8; i++) h = (h << 8) | b[i];
    *name = [NSString stringWithFormat:@"%@.%llu.block", epoch, (unsigned long long)(h % slots)];
    return tag;
}
static BOOL writeAllAtFD(int fd, NSData *data) {
    const uint8_t *bytes = data.bytes;
    size_t off = 0;
    while (off < data.length) {
        ssize_t n = write(fd, bytes + off, data.length-off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        off += (size_t)n;
    }
    return YES;
}
static void commitCacheBlockLocked(int dir, FADiskWriteGate *gate, NSString *policy, NSString *epoch, uint64_t slots,
                             NSArray *identity, NSData *body) {
    if (!atomic_load_explicit(&gate->valid, memory_order_acquire) || ![policy isEqualToString:cachePolicyAt(dir)]) return;
    NSString *name = nil;
    NSData *tag = blockTag(identity, epoch, slots, &name), *digest = cacheDigest(body);
    if (!tag || !digest) return;
    // The writer is serial within the app-private container. One scratch
    // slot (also bounded after a crash) is sufficient for all flights.
    const char *tmp = ".pending-block";
    struct stat st;
    if (fstatat(dir,tmp,&st,AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISREG(st.st_mode) || st.st_nlink != 1 || unlinkat(dir,tmp,0) != 0) return;
    } else if (errno != ENOENT) return;
    int fd = openat(dir,tmp,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0600);
    if (fd < 0) return;
    BOOL ok = YES;
#if defined(F_SETPROTECTIONCLASS) && defined(PROTECTION_CLASS_C)
    ok = fcntl(fd,F_SETPROTECTIONCLASS,PROTECTION_CLASS_C) == 0;
#endif
    ok = ok && writeAllAtFD(fd,tag) && writeAllAtFD(fd,digest) && writeAllAtFD(fd,body);
    if (close(fd) != 0) ok = NO;
    if (!ok || !atomic_load_explicit(&gate->valid,memory_order_acquire) || ![policy isEqualToString:cachePolicyAt(dir)] ||
        renameat(dir,tmp,dir,name.fileSystemRepresentation) != 0) {
        unlinkat(dir,tmp,0);
        return;
    }
    if (![policy isEqualToString:cachePolicyAt(dir)]) unlinkat(dir,name.fileSystemRepresentation,0);
}

// Serialize only background disk commits with the cleanup transaction. This
// closes the old-writer rename window across process death; decoder reads
// never lock and writes are dropped, not queued, while housekeeping runs.
static void commitCacheBlock(int dir, FADiskWriteGate *gate, NSString *policy, NSString *epoch, uint64_t slots,
                             NSArray *identity, NSData *body) {
    int lock = openat(dir, ".cleanup-lock", O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK);
    if (lock < 0) return;
    @try {
        struct stat st;
        if (fstat(lock, &st) == 0 && S_ISREG(st.st_mode) && st.st_nlink == 1)
            commitCacheBlockLocked(dir,gate,policy,epoch,slots,identity,body);
    } @finally { close(lock); }
}

// Complete representations share the account cache with range blocks. The v2
// policy reserves 1/4 for direct mapped blocks and the rest for whole objects.
// A successful full-file publication is an atomic rename of one validated
// representation; partially downloaded/sparse data can never be a local hit.
static uint64_t completeBudget(int64_t bytes) { return (uint64_t)bytes - (uint64_t)bytes / 4; }
static BOOL safeMediaType(NSHTTPURLResponse *response) {
    NSString *type = response.MIMEType.lowercaseString;
    return ![type hasPrefix:@"text/"] && ![type containsString:@"json"] && ![type containsString:@"xml"];
}
static NSDate *httpDate(NSString *value) {
    if (!value.length) return nil;
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss 'GMT'";
    return [formatter dateFromString:value];
}
// -1 = cannot bypass revalidation; 0 = app-managed immutable snapshot (same
// policy as JVM completed cache), positive = explicit freshness deadline.
static int64_t offlineExpiry(NSHTTPURLResponse *response) {
    if (!responseMayPersist(response) || [[response valueForHTTPHeaderField:@"Pragma"].lowercaseString containsString:@"no-cache"]) return -1;
    NSString *cc = [response valueForHTTPHeaderField:@"Cache-Control"].lowercaseString;
    int64_t maxAge = -1;
    for (NSString *part in [cc componentsSeparatedByString:@","]) {
        NSString *directive = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSArray<NSString *> *pair = [directive componentsSeparatedByString:@"="];
        NSString *name = [pair.firstObject stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([name isEqualToString:@"no-cache"] || [name isEqualToString:@"no-store"] ||
            [name isEqualToString:@"must-revalidate"] || [name isEqualToString:@"proxy-revalidate"]) return -1;
        if ([name isEqualToString:@"max-age"]) {
            if (pair.count != 2 || maxAge >= 0) return -1;
            NSString *value = [pair[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if ([value hasPrefix:@"\""] && [value hasSuffix:@"\""] && value.length >= 2)
                value = [value substringWithRange:NSMakeRange(1,value.length-2)];
            if (!readNonnegative(value,&maxAge) || maxAge == 0) return -1;
        }
    }
    int64_t now = (int64_t)NSDate.date.timeIntervalSince1970;
    if (now <= 0) return -1;
    if (maxAge >= 0) {
        int64_t age = 0;
        NSString *ageHeader = [response valueForHTTPHeaderField:@"Age"];
        if (ageHeader.length && !readNonnegative(ageHeader, &age)) return -1;
        NSString *dateHeader = [response valueForHTTPHeaderField:@"Date"];
        NSDate *date = httpDate(dateHeader);
        if (dateHeader.length && !date) return -1;
        if (date) age = MAX(age, now - (int64_t)date.timeIntervalSince1970);
        if (age >= maxAge) return -1;
        return now + MIN(maxAge - age, 253402300799LL - now);
    }
    NSString *expires = [response valueForHTTPHeaderField:@"Expires"];
    if (expires.length) {
        NSDate *date = httpDate(expires);
        int64_t end = date ? (int64_t)date.timeIntervalSince1970 : -1;
        return end > now && end <= 253402300799LL ? end : -1;
    }
    return 0;
}

static int completeLock(int dir) {
    int lock = openat(dir,".cleanup-lock",O_RDWR|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK|O_EXLOCK);
    if (lock < 0) return -1;
    struct stat st;
    if (fstat(lock,&st) || !S_ISREG(st.st_mode) || st.st_nlink != 1) { close(lock); return -1; }
    return lock;
}
static BOOL completeFields(NSString *name, NSString *epoch, int64_t *size, int64_t *expiry) {
    NSArray<NSString *> *parts = [name componentsSeparatedByString:@"."];
    return parts.count == 5 && [parts[0] isEqualToString:epoch] && lowerHex(parts[1],64) &&
        readNonnegative(parts[2],size) && *size > 0 && *size <= 5LL*1024*1024*1024 &&
        readNonnegative(parts[3],expiry) && *expiry <= 253402300799LL && [parts[4] isEqualToString:@"audio"];
}
static BOOL partialFields(NSString *name, NSString *epoch) {
    NSArray<NSString *> *parts = [name componentsSeparatedByString:@"."];
    return parts.count == 4 && [parts[0] isEqualToString:epoch] && lowerHex(parts[1],64) &&
        lowerHex(parts[2],32) && [parts[3] isEqualToString:@"part"];
}
// Caller holds cleanup lock. Sparse reservation length, not resident bytes,
// is charged so concurrent writers cannot overbook the configured capacity.
static BOOL reserveComplete(int dir, NSString *epoch, uint64_t limit, uint64_t extra) {
    if (extra > limit) return NO;
    int scan = openat(dir,".",O_RDONLY|O_CLOEXEC|O_DIRECTORY|O_NOFOLLOW);
    if (scan < 0) return NO;
    DIR *entries = fdopendir(scan);
    if (!entries) { close(scan); return NO; }
    NSMutableArray<NSArray *> *evict = [NSMutableArray array];
    uint64_t occupied = 0;
    BOOL valid = YES;
    int64_t now = (int64_t)NSDate.date.timeIntervalSince1970;
    for (;;) {
        errno=0;
        struct dirent *entry = readdir(entries);
        if (!entry) { if (errno) valid=NO; break; }
        NSString *name = [[NSString alloc] initWithUTF8String:entry->d_name];
        int64_t size=0,expiry=0;
        BOOL complete = completeFields(name,epoch,&size,&expiry);
        BOOL partial = partialFields(name,epoch);
        if (!complete && !partial) continue;
        struct stat st;
        if (fstatat(dir,entry->d_name,&st,AT_SYMLINK_NOFOLLOW)) { if (errno==ENOENT) continue; valid=NO; break; }
        if (!S_ISREG(st.st_mode) || st.st_nlink!=1 || st.st_size<0) {
            valid=NO; break; // reject aliased nodes, never follow them.
        }
        if (complete && st.st_size!=size) {
            // A truncated publication is never eligible for playback. Remove
            // the exact regular slot so a cache write can recover from it.
            if (unlinkat(dir,entry->d_name,0)==0) continue;
            valid=NO; break;
        }
        if (partial) {
            // A process that died while writing no longer holds this lock.
            int stale = openat(dir,entry->d_name,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK|O_EXLOCK);
            if (stale>=0) {
                BOOL removed=unlinkat(dir,entry->d_name,0)==0;
                close(stale);
                if (removed) continue;
            }
        } else if ((expiry && expiry<=now) || (now>120 && st.st_mtimespec.tv_sec<now-120)) {
            // Recent complete entries are protected against eviction between
            // KMP path lookup and native open; already-open readers pin their inode.
            [evict addObject:@[name,@(st.st_size),@(st.st_mtimespec.tv_sec)]];
        }
        if ((uint64_t)st.st_size > UINT64_MAX-occupied) { valid=NO; break; }
        occupied+=(uint64_t)st.st_size;
    }
    closedir(entries);
    if (!valid) return NO;
    [evict sortUsingComparator:^NSComparisonResult(NSArray *a,NSArray *b){return [a[2] compare:b[2]];}];
    for (NSArray *item in evict) {
        if (occupied<=limit-extra) break;
        if (unlinkat(dir,[(NSString *)item[0] fileSystemRepresentation],0)==0) occupied-=[item[1] unsignedLongLongValue];
    }
    return occupied<=limit-extra;
}
static BOOL syncFile(int fd) {
    while (fsync(fd)) { if (errno!=EINTR) return NO; }
    return YES;
}
static BOOL writeBytesAt(int fd, NSData *body, int64_t offset) {
    __block BOOL ok=YES;
    [body enumerateByteRangesUsingBlock:^(const void *bytes,NSRange range,BOOL *stop){
        size_t done=0;
        while (done<range.length) {
            ssize_t n=pwrite(fd,(const uint8_t *)bytes+done,range.length-done,(off_t)(offset+range.location+done));
            if (n<0 && errno==EINTR) continue;
            if (n<=0) {ok=NO;*stop=YES;break;}
            done+=(size_t)n;
        }
    }];
    return ok;
}
@interface FACompleteSpool : NSObject
- (instancetype)initWithDirectory:(int)dir gate:(FADiskWriteGate *)gate policy:(NSString *)policy
    epoch:(NSString *)epoch entry:(NSString *)entry budget:(uint64_t)budget total:(int64_t)total expiry:(int64_t)expiry;
- (void)put:(NSData *)data offset:(int64_t)offset expiry:(int64_t)expiry;
- (void)append:(NSData *)data;
- (void)finishSequential:(BOOL)passed;
- (void)abandon;
@end
@implementation FACompleteSpool {
    int _dir, _fd;
    NSString *_policy,*_epoch,*_entry,*_part;
    FADiskWriteGate *_gate;
    uint64_t _budget,_reserved;
    int64_t _total,_extent,_expiry;
    NSMutableIndexSet *_covered;
}
- (instancetype)initWithDirectory:(int)dir gate:(FADiskWriteGate *)gate policy:(NSString *)policy
    epoch:(NSString *)epoch entry:(NSString *)entry budget:(uint64_t)budget total:(int64_t)total expiry:(int64_t)expiry {
    self=[super init]; if(!self)return nil;
    _dir=_fd=-1;
    if (!budget || total==0 || total < -1 || (total>0 && (uint64_t)total>budget) || expiry<0) return nil;
    _gate=gate; _policy=[policy copy]; _epoch=[epoch copy]; _entry=[entry copy];
    _budget=budget; _total=total; _expiry=expiry;
    _covered=[NSMutableIndexSet indexSet];
    _dir=fcntl(dir,F_DUPFD_CLOEXEC,0); if(_dir<0)return nil;
    NSString *nonce=[[NSUUID UUID].UUIDString.lowercaseString stringByReplacingOccurrencesOfString:@"-" withString:@""];
    _part=[NSString stringWithFormat:@"%@.%@.%@.part",_epoch,_entry,nonce];
    int lock=completeLock(_dir); if(lock<0)return nil;
    uint64_t reserve=total>0?(uint64_t)total:MIN(budget,UINT64_C(1024)*1024);
    BOOL ok=atomic_load_explicit(&_gate->valid,memory_order_acquire) && [_policy isEqualToString:cachePolicyAt(_dir)] &&
        reserveComplete(_dir,_epoch,_budget,reserve);
    if(ok) {
        _fd=openat(_dir,_part.fileSystemRepresentation,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC|O_EXLOCK,0600);
        ok=_fd>=0;
#if defined(F_SETPROTECTIONCLASS) && defined(PROTECTION_CLASS_C)
        if(ok)ok=fcntl(_fd,F_SETPROTECTIONCLASS,PROTECTION_CLASS_C)==0;
#endif
        if(ok)ok=ftruncate(_fd,(off_t)reserve)==0;
    }
    close(lock);
    if(!ok)return nil;
    _reserved=reserve;
    return self;
}
- (void)abandon {
    if(_fd>=0) { close(_fd); _fd=-1; if(_part && _dir>=0) unlinkat(_dir,_part.fileSystemRepresentation,0); }
    _part=nil;
}
- (void)dealloc { [self abandon]; if(_dir>=0)close(_dir); }
- (BOOL)live {
    return _fd>=0 && atomic_load_explicit(&_gate->valid,memory_order_acquire) && [_policy isEqualToString:cachePolicyAt(_dir)];
}
- (BOOL)grow:(uint64_t)needed {
    if(needed<=_reserved)return YES;
    if(needed>_budget)return NO;
    uint64_t desired=MIN(_budget,MAX(needed,_reserved*2));
    int lock=completeLock(_dir); if(lock<0)return NO;
    BOOL ok=[self live] && reserveComplete(_dir,_epoch,_budget,desired-_reserved) && ftruncate(_fd,(off_t)desired)==0;
    close(lock);
    if(ok)_reserved=desired;
    return ok;
}
- (void)publish:(int64_t)length {
    if(length<=0 || ![self live] || (_expiry && _expiry<=(int64_t)NSDate.date.timeIntervalSince1970) ||
        ftruncate(_fd,(off_t)length) || !syncFile(_fd)) { [self abandon]; return; }
    int lock=completeLock(_dir); if(lock<0){[self abandon];return;}
    NSString *leaf=[NSString stringWithFormat:@"%@.%@.%lld.%lld.audio",_epoch,_entry,(long long)length,(long long)_expiry];
    BOOL ok=[self live] && renameat(_dir,_part.fileSystemRepresentation,_dir,leaf.fileSystemRepresentation)==0;
    if(ok) { _part=nil; (void)syncFile(_dir); }
    close(lock);
    [self abandon];
}
- (void)put:(NSData *)data offset:(int64_t)offset expiry:(int64_t)expiry {
    if(_fd<0)return;
    if(![self live] || offset<0 || _total<=0 || offset>_total || data.length>(uint64_t)(_total-offset) || expiry<0) {
        [self abandon]; return;
    }
    if(expiry && (!_expiry || expiry<_expiry))_expiry=expiry;
    if(!writeBytesAt(_fd,data,offset)){[self abandon];return;}
    [_covered addIndexesInRange:NSMakeRange((NSUInteger)offset,data.length)];
    if(_covered.count==(NSUInteger)_total)[self publish:_total];
}
- (void)append:(NSData *)data {
    if(_fd<0)return;
    if(![self live] || data.length>(uint64_t)(INT64_MAX-_extent) ||
       (_total>=0 && data.length>(uint64_t)(_total-_extent)) ||
       ![self grow:(uint64_t)_extent+data.length] || !writeBytesAt(_fd,data,_extent)) {[self abandon];return;}
    _extent+=(int64_t)data.length;
}
- (void)finishSequential:(BOOL)passed {
    if(passed && _extent>0 && (_total<0 || _total==_extent))[self publish:_extent];
    else [self abandon];
}
@end

@interface FAFoundationAppleRangeSource : NSObject <NSURLSessionDataDelegate>
- (instancetype)initWithURL:(NSURL *)url header:(NSString *)header value:(NSString *)value
             allowSequential:(BOOL)allowSequential;
- (void)attachCacheKey:(NSString *)key;
- (void)requireByteRanges;
- (int)readAt:(int64_t)offset bytes:(uint8_t *)bytes count:(int)count;
- (int64_t)size;
- (void)cancel;
@end

@implementation FAFoundationAppleRangeSource {
    NSURL *_url;
    NSString *_header;
    NSString *_value;
    NSURLSession *_session;
    // The delegate, decoder and retirement worker synchronize this lease.
    FAFoundationRangeFlight *_pending;
    BOOL _cancelled;
    BOOL _allowSequential;
    BOOL _observedRange; // Never replace a ranged representation with a 200.
    BOOL _diagnosticSuccess;
    BOOL _diagnosticFailure;
    // Only the single FFmpeg source worker accesses this cache.
    NSData *_cached;
    NSString *_lastValidator;
    NSString *_diskOwner;
    int _diskFD;
    FADiskWriteGate *_writeGate;
    NSString *_diskEntry;
    NSString *_diskPolicy; // immutable after the first accepted response on this lease
    NSString *_diskEpoch;
    uint64_t _diskSlots;
    uint64_t _completeBudget;
    FACompleteSpool *_rangeComplete;
    BOOL _completeAttempted;
    BOOL _diskEligible;
    int64_t _cacheStart;
    int64_t _knownSize;
}

- (instancetype)initWithURL:(NSURL *)url header:(NSString *)header value:(NSString *)value
             allowSequential:(BOOL)allowSequential {
    self = [super init];
    if (!self) return nil;
    _diskFD = -1;
    _writeGate = [FADiskWriteGate new];
    _url = url;
    _header = [header copy];
    _value = [value copy];
    _allowSequential = allowSequential;
    _knownSize = -1;
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.URLCache = nil;
    config.HTTPCookieStorage = nil;
    config.HTTPShouldSetCookies = NO;
    config.URLCredentialStorage = nil;
    config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    config.timeoutIntervalForRequest = 20;
    // A valid 200 is a long-lived media stream, not a 30-second download.
    // Header/range and active decoder reads retain their own short limits.
    config.timeoutIntervalForResource = allowSequential ? 24 * 60 * 60 : 30;
    NSOperationQueue *callbacks = [NSOperationQueue new];
    callbacks.maxConcurrentOperationCount = 1;
    _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:callbacks];
    return self;
}

- (void)requireByteRanges { _allowSequential = NO; }

- (void)attachCacheKey:(NSString *)key {
    NSArray<NSString *> *parts = [key componentsSeparatedByString:@"/"];
    if (parts.count != 2 || !lowerHex(parts[0],64) || !lowerHex(parts[1],64)) return;
    _diskOwner = [parts[0] copy];
    _diskEntry = [parts[1] copy];
}

- (void)dealloc { if (_diskFD >= 0) close(_diskFD); }
- (void)pinDiskPolicy {
    if (!_diskOwner || _diskFD >= 0) return;
    _diskFD = openCacheDirectory(_diskOwner);
    _diskPolicy = cachePolicyAt(_diskFD);
    NSArray<NSString *> *fields = [_diskPolicy componentsSeparatedByString:@":"];
    int64_t budget;
    // A pending or legacy policy cannot authorize disk reuse/write. The
    // authenticated network source continues while maintenance completes.
    if (fields.count != 3 || ![fields[0] isEqualToString:@"ready2"] || !lowerHex(fields[1],32) ||
        !readNonnegative(fields[2],&budget) || budget <= 0 || budget > 5LL * 1024 * 1024 * 1024) return;
    _diskEpoch = [fields[1] copy];
    _diskSlots = ((uint64_t)budget / 4) / ((uint64_t)kRangeBytes + 2 * CC_SHA256_DIGEST_LENGTH);
    _completeBudget = completeBudget(budget);
}
- (NSArray *)diskIdentityAt:(int64_t)offset {
    if (!_diskEligible || !_diskSlots || !_lastValidator || offset < 0 || offset >= _knownSize) return nil;
    return @[_diskEntry, _url.scheme ?: @"", _url.host ?: @"", _url.port ?: @0,
             _url.path ?: @"", _lastValidator, @(_knownSize), @(offset)];
}
- (NSData *)reuseDiskAt:(int64_t)offset {
    NSArray *identity = [self diskIdentityAt:offset];
    if (!identity || ![_diskPolicy isEqualToString:cachePolicyAt(_diskFD)]) return nil;
    NSString *leaf = nil;
    NSData *tag = blockTag(identity, _diskEpoch, _diskSlots, &leaf);
    if (!tag) return nil;
    NSUInteger expected = (NSUInteger)MIN(kRangeBytes, _knownSize - offset);
    NSData *block = boundedAt(_diskFD, leaf, expected + 2 * CC_SHA256_DIGEST_LENGTH);
    if (block.length != expected + 2 * CC_SHA256_DIGEST_LENGTH) return nil;
    const uint8_t *b = block.bytes;
    if (memcmp(b, tag.bytes, CC_SHA256_DIGEST_LENGTH)) return nil;
    NSData *body = [block subdataWithRange:NSMakeRange(2 * CC_SHA256_DIGEST_LENGTH, expected)];
    NSData *payloadHash = cacheDigest(body);
    if (!payloadHash || memcmp(b + CC_SHA256_DIGEST_LENGTH, payloadHash.bytes, CC_SHA256_DIGEST_LENGTH)) return nil;
    if (![_diskPolicy isEqualToString:cachePolicyAt(_diskFD)]) return nil;
    return body;
}
- (void)persistDiskAt:(int64_t)offset bytes:(NSData *)body {
    if (!_diskEligible || !_diskSlots || body.length != (NSUInteger)MIN(kRangeBytes, _knownSize-offset)) return;
    static dispatch_once_t once;
    static dispatch_queue_t writer;
    static dispatch_semaphore_t permits;
    dispatch_once(&once, ^{
        writer = dispatch_queue_create("bell.audio.range-cache", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(writer, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        permits = dispatch_semaphore_create(2); // running + waiting <= 1 MiB of borrowed bodies
    });
    if (dispatch_semaphore_wait(permits, DISPATCH_TIME_NOW) != 0) return;
    // Nothing in this block retains the authenticated HTTP source, URL, header
    // or a query value. The one bounded body is borrowed immutable, not copied.
    int dir = fcntl(_diskFD, F_DUPFD_CLOEXEC, 0);
    NSArray *identity = [self diskIdentityAt:offset];
    if (dir < 0 || !identity || !atomic_load_explicit(&_writeGate->valid,memory_order_acquire)) {
        if (dir >= 0) close(dir);
        dispatch_semaphore_signal(permits);
        return;
    }
    NSString *policy = _diskPolicy, *epoch = _diskEpoch;
    uint64_t slots = _diskSlots;
    FADiskWriteGate *gate = _writeGate;
    dispatch_async(writer, ^{
        @autoreleasepool {
            @try { commitCacheBlock(dir,gate,policy,epoch,slots,identity,body); }
            @finally { close(dir); dispatch_semaphore_signal(permits); }
        }
    });
}

- (void)diagnose:(const char *)stage status:(NSInteger)http error:(NSError *)error failure:(BOOL)failure {
    if (!bellPlaybackDiagnosticsEnabled()) return;
    @synchronized (self) {
        if (_cancelled || (failure ? _diagnosticFailure : _diagnosticSuccess)) return;
        if (failure) _diagnosticFailure = YES; else _diagnosticSuccess = YES;
    }
    const char *domain = "none";
    NSInteger code = 0;
    if (error) {
        if ([error.domain isEqualToString:NSURLErrorDomain]) domain = "URL";
        else if ([error.domain isEqualToString:NSPOSIXErrorDomain]) domain = "POSIX";
        else if ([error.domain isEqualToString:NSOSStatusErrorDomain]) domain = "OSStatus";
        else domain = "other";
        if (strcmp(domain, "other") != 0) code = error.code;
    }
    bellPlaybackLog(stage, http, domain, code);
}

// No redirect, even to the same host: URLSession must never forward a
// credential or replace the resource/validator without a new host request.
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
    newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)task; (void)request;
    [self diagnose:"redirect_rejected" status:response.statusCode error:nil failure:YES];
    completionHandler(nil);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
    completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    NSURLSessionResponseDisposition disposition = NSURLSessionResponseCancel;
    FAFoundationRangeFlight *prepare = nil;
    int64_t sequentialLength = -1;
    @synchronized (self) {
        FAFoundationRangeFlight *flight = _pending;
        if (!_cancelled && flight && flight.task == task &&
            [response isKindOfClass:[NSHTTPURLResponse class]]) {
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            NSString *encoding = [http valueForHTTPHeaderField:@"Content-Encoding"];
            const BOOL identity = encoding.length == 0 ||
                [encoding caseInsensitiveCompare:@"identity"] == NSOrderedSame;
            NSString *contentRange = [http valueForHTTPHeaderField:@"Content-Range"];
            int64_t first, last, total;
            if (http.statusCode == 206 && identity && safeMediaType(http) &&
                parseContentRange(contentRange, &first, &last, &total) &&
                first == flight.first && last <= flight.lastRequested && last - first < kRangeBytes) {
                _observedRange = YES;
                flight.total = total;
                flight.expected = (NSUInteger)(last - first + 1);
                flight.data = [NSMutableData dataWithCapacity:flight.expected];
                NSString *etag = [http valueForHTTPHeaderField:@"ETag"];
                if (strongRangeETag(etag))
                    flight.validator = etag;
                flight.persistable = flight.validator != nil && responseMayPersist(http);
                flight.offlineExpiry = offlineExpiry(http);
                disposition = NSURLSessionResponseAllow;
            } else if (http.statusCode == 200 && identity && !contentRange &&
                       _allowSequential && !_observedRange && flight.first == 0) {
                // Stock servers can return auth/API failures with HTTP 200.
                if (safeMediaType(http) && http.expectedContentLength != 0) {
                    flight.sequential =
                        [[FAFoundationSequentialBody alloc] initWithLength:http.expectedContentLength];
                    if (flight.sequential) {
                        flight.offlineExpiry = offlineExpiry(http);
                        prepare = flight;
                        sequentialLength = http.expectedContentLength;
                        disposition = NSURLSessionResponseAllow;
                    }
                }
            }
            if (disposition == NSURLSessionResponseAllow) {
                [self diagnose:http.statusCode == 206 ? "range_headers_accepted" : "sequential_headers_accepted"
                         status:http.statusCode error:nil failure:NO];
            } else {
                const char *reason = !identity ? "encoded_body_rejected" :
                    http.statusCode == 206 ? "invalid_range_response" :
                    http.statusCode != 200 ? "http_status_rejected" :
                    contentRange ? "unexpected_partial_header" :
                    (!_allowSequential || _observedRange || flight.first != 0) ? "sequential_not_allowed" :
                    "sequential_body_rejected";
                [self diagnose:reason status:http.statusCode error:nil failure:YES];
            }
        }
    }
    if (prepare) {
        FACompleteSpool *spool = nil;
        if (_completeBudget && prepare.offlineExpiry >= 0)
            spool = [[FACompleteSpool alloc] initWithDirectory:_diskFD gate:_writeGate policy:_diskPolicy epoch:_diskEpoch
                entry:_diskEntry budget:_completeBudget total:sequentialLength expiry:prepare.offlineExpiry];
        @synchronized(self) {
            if (!_cancelled && _pending == prepare && !prepare.done) {
                prepare.complete=spool;
                dispatch_semaphore_signal(prepare.ready);
            } else disposition=NSURLSessionResponseCancel;
        }
    }
    completionHandler(disposition);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    (void)session;
    BOOL overflow = NO;
    FAFoundationSequentialBody *sequential = nil;
    FACompleteSpool *complete = nil;
    @synchronized (self) {
        FAFoundationRangeFlight *flight = _pending;
        if (!_cancelled && flight && flight.task == task && !flight.done) {
            if (flight.sequential) {
                sequential = flight.sequential;
                complete = flight.complete;
            } else if (flight.data && data.length <= flight.expected - flight.data.length) {
                [flight.data appendData:data];
            } else {
                flight.done = YES;
                dispatch_semaphore_signal(flight.ready);
                overflow = YES;
            }
        }
    }
    if (overflow) [task cancel];
    [complete append:data];
    [sequential append:data task:task];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    FACompleteSpool *complete = nil;
    FAFoundationSequentialBody *sequential = nil;
    BOOL completePassed = NO;
    @synchronized (self) {
        FAFoundationRangeFlight *flight = _pending;
        if (flight && flight.task == task && !flight.done) {
            if (error && !([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled)) {
                const BOOL tls = [error.domain isEqualToString:NSURLErrorDomain] &&
                                 error.code <= NSURLErrorSecureConnectionFailed && error.code >= NSURLErrorClientCertificateRequired;
                [self diagnose:tls ? "tls_failed" : "url_session_failed" status:0 error:error failure:YES];
            }
            else if (!error && !flight.sequential && flight.expected != 0 && flight.data.length != flight.expected)
                [self diagnose:"range_body_incomplete" status:206 error:nil failure:YES];
            flight.done = YES;
            if (flight.sequential) {
                complete = flight.complete;
                completePassed = !_cancelled && !error;
                sequential = flight.sequential;
            } else {
                flight.passed = !_cancelled && !error && flight.expected != 0 &&
                                flight.data.length == flight.expected;
                dispatch_semaphore_signal(flight.ready);
            }
        }
    }
    // Publish before waking the decoder's EOF. A normal source retirement
    // after EOF must not invalidate an otherwise completely received object.
    [complete finishSequential:completePassed];
    [sequential finish:completePassed];
}

- (BOOL)fetchAt:(int64_t)offset {
    @synchronized (self) { if (_cancelled || _pending || !_session) return NO; }
    [self pinDiskPolicy];
    NSData *disk = [self reuseDiskAt:offset];
    if (disk) {
        [_rangeComplete put:disk offset:offset expiry:0];
        _cacheStart = offset; _cached = disk; return YES;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:_url];
    request.HTTPMethod = @"GET";
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [request setValue:(_diskEntry ? @"no-cache" : @"no-store") forHTTPHeaderField:@"Cache-Control"];
    if (_header) [request setValue:_value forHTTPHeaderField:_header];
    if (_lastValidator) [request setValue:_lastValidator forHTTPHeaderField:@"If-Range"];
    const int64_t last = offset <= INT64_MAX - (kRangeBytes - 1) ?
                         offset + kRangeBytes - 1 : INT64_MAX;
    [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", (long long)offset, (long long)last]
        forHTTPHeaderField:@"Range"];

    FAFoundationRangeFlight *flight = [FAFoundationRangeFlight new];
    flight.ready = dispatch_semaphore_create(0);
    flight.first = offset;
    flight.lastRequested = last;
    @synchronized (self) {
        if (_cancelled || _pending || !_session) return NO;
        flight.task = [_session dataTaskWithRequest:request];
        if (!flight.task) return NO;
        _pending = flight;
        [flight.task resume];
    }
    const BOOL timedOut = dispatch_semaphore_wait(flight.ready, dispatch_time(DISPATCH_TIME_NOW, kReadTimeoutNs)) != 0;
    BOOL passed;
    @synchronized (self) {
        if (flight.sequential && !timedOut && !_cancelled) return YES;
        if (_pending == flight) _pending = nil;
        passed = !timedOut && !_cancelled && flight.passed;
        // A header callback can win just as the timeout expires. Unblock
        // a racing body callback before discarding the flight.
        [flight.sequential finish:NO];
    }
    if (timedOut) {
        [self diagnose:"range_wait_timeout" status:0 error:nil failure:YES];
        [flight.task cancel];
    }
    if (!passed || (_knownSize >= 0 && _knownSize != flight.total) ||
        (_lastValidator && ![_lastValidator isEqualToString:flight.validator])) return NO;
    if (_knownSize < 0) {
        _diskEligible = flight.persistable;
        // Keep the network playback/seek mode dictated by the response. A
        // weak or absent ETag permits a single complete response, never a
        // splice across multiple 206 responses. Do not force a full-body GET
        // merely to cache: doing so would downgrade seekable media.
        if (!_completeAttempted && _completeBudget && flight.offlineExpiry >= 0 &&
            (flight.validator || (offset == 0 && flight.expected == (uint64_t)flight.total))) {
            _completeAttempted=YES;
            _rangeComplete=[[FACompleteSpool alloc] initWithDirectory:_diskFD gate:_writeGate policy:_diskPolicy
                epoch:_diskEpoch entry:_diskEntry budget:_completeBudget total:flight.total expiry:flight.offlineExpiry];
        }
    } else {
        _diskEligible = _diskEligible && flight.persistable;
        if (!flight.persistable || flight.offlineExpiry < 0) [_rangeComplete abandon];
    }
    _knownSize = flight.total;
    _cacheStart = offset;
    _cached = flight.data; // No more delegate writes after completion/lease removal.
    if (!_lastValidator) _lastValidator = flight.validator;
    [_rangeComplete put:flight.data offset:offset expiry:flight.offlineExpiry];
    [self persistDiskAt:offset bytes:flight.data];
    return YES;
}

- (int)readAt:(int64_t)offset bytes:(uint8_t *)bytes count:(int)count {
    if (offset < 0 || !bytes || count <= 0) return -1;
    FAFoundationRangeFlight *streaming = nil;
    @synchronized (self) {
        if (_cancelled) return -1;
        if (_pending.sequential) streaming = _pending;
    }
    if (streaming) return [streaming.sequential read:offset bytes:bytes count:count task:streaming.task];
    if (_knownSize >= 0 && offset >= _knownSize) return 0;
    if (offset < _cacheStart || (uint64_t)(offset - _cacheStart) >= _cached.length) {
        if (![self fetchAt:offset]) return -1;
        @synchronized (self) {
            if (_cancelled) return -1;
            if (_pending.sequential) streaming = _pending;
        }
        if (streaming) return [streaming.sequential read:offset bytes:bytes count:count task:streaming.task];
    }
    const NSUInteger from = (NSUInteger)(offset - _cacheStart);
    const NSUInteger amount = MIN((NSUInteger)count, _cached.length - from);
    memcpy(bytes, (const uint8_t *)_cached.bytes + from, amount);
    return (int)amount;
}

- (int64_t)size {
    @synchronized (self) {
        if (_cancelled || _pending.sequential) return -1;
    }
    if (_knownSize < 0 && ![self fetchAt:0]) return -1;
    // A 200 is non-seekable even when it has a Content-Length: leave the
    // AVIO seek callback absent and use the exact same response for bytes.
    return _knownSize;
}

- (void)cancel {
    NSURLSession *session;
    NSURLSessionDataTask *task;
    @synchronized (self) {
        if (_cancelled) return;
        _cancelled = YES;
        atomic_store_explicit(&_writeGate->valid,false,memory_order_release);
        FAFoundationRangeFlight *flight = _pending;
        task = flight.task;
        [flight.sequential finish:NO];
        if (flight && !flight.done) {
            flight.done = YES;
            dispatch_semaphore_signal(flight.ready);
        }
        session = _session;
        _session = nil;
    }
    [task cancel];
    [session invalidateAndCancel];
}
@end

static int readRange(void *context, int64_t offset, uint8_t *bytes, int count) {
    @autoreleasepool {
        FAFoundationAppleRangeSource *source = (__bridge FAFoundationAppleRangeSource *)context;
        return [source readAt:offset bytes:bytes count:count];
    }
}
static int64_t rangeSize(void *context) {
    @autoreleasepool {
        return [(__bridge FAFoundationAppleRangeSource *)context size];
    }
}
static void cancelRange(void *context) {
    @autoreleasepool {
        [(__bridge FAFoundationAppleRangeSource *)context cancel];
    }
}
static void closeRange(void *context) {
    @autoreleasepool {
        FAFoundationAppleRangeSource *source = (__bridge_transfer FAFoundationAppleRangeSource *)context;
        [source cancel];
    }
}

static NSString *boundedUTF8(const char *text, size_t limit) {
    if (!text) return nil;
    const size_t count = strnlen(text, limit + 1);
    if (count == 0 || count > limit) return nil;
    NSString *value = [[NSString alloc] initWithBytes:text length:count encoding:NSUTF8StringEncoding];
    if (!value || [value rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound)
        return nil;
    return value;
}

static NSURLComponents *sanitizedComponents(const char *url) {
    NSString *text = boundedUTF8(url, 8192);
    if (!text) return nil;
    NSURLComponents *parts = [NSURLComponents componentsWithString:text];
    NSString *scheme = parts.scheme.lowercaseString;
    if (parts.host.length == 0 || parts.user || parts.password || parts.fragment ||
        (![scheme isEqualToString:@"https"] && ![scheme isEqualToString:@"http"])) return nil;
    for (NSURLQueryItem *item in parts.queryItems) {
        NSString *name = item.name.lowercaseString;
        if ([name isEqualToString:@"api_key"] || [name isEqualToString:@"apikey"] ||
            [name isEqualToString:@"token"] || [name isEqualToString:@"x-emby-token"] ||
            [name isEqualToString:@"x-plex-token"] || [name isEqualToString:@"access_token"] ||
            [name isEqualToString:@"authorization"] || [name isEqualToString:@"password"] ||
            [name isEqualToString:@"u"] || [name isEqualToString:@"t"] ||
            [name isEqualToString:@"s"] || [name isEqualToString:@"p"]) return nil;
    }
    return parts;
}

static BOOL hexadecimal(NSString *value, NSUInteger minimum, NSUInteger maximum) {
    if (value.length < minimum || value.length > maximum) return NO;
    for (NSUInteger i = 0; i < value.length; ++i) {
        const unichar c = [value characterAtIndex:i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) return NO;
    }
    return YES;
}

static FAFoundationAppleRangeSource *headerRangeSource(
    const char *url, const char *header_name, const char *header_value, BOOL allowSequential
) {
    if ((header_name == NULL) != (header_value == NULL)) return nil;
    NSURLComponents *parts = sanitizedComponents(url);
    NSURL *resource = parts.URL;
    if (!resource) return nil;
    NSString *header = boundedUTF8(header_name, 32);
    NSString *value = boundedUTF8(header_value, 8192);
    if (header_name && (!header || !value ||
        ([header caseInsensitiveCompare:@"X-Emby-Token"] != NSOrderedSame &&
         [header caseInsensitiveCompare:@"X-Plex-Token"] != NSOrderedSame))) return nil;
    return [[FAFoundationAppleRangeSource alloc] initWithURL:resource header:header value:value allowSequential:allowSequential];
}

static FAFoundationAppleRangeSource *subsonicRangeSourceV2(
    const char *url, const char *username, const char *salt, const char *token, BOOL allowSequential, uint64_t time_origin_ms
) {
    NSURLComponents *parts = sanitizedComponents(url);
    if (![parts.path hasSuffix:@"/rest/stream.view"]) return nil;
    NSString *user = boundedUTF8(username, 1024);
    NSString *saltValue = boundedUTF8(salt, 128);
    NSString *tokenValue = boundedUTF8(token, 32);
    if (!user || !hexadecimal(saltValue, 8, 128) || !hexadecimal(tokenValue, 32, 32)) return nil;

    NSSet<NSString *> *base = [NSSet setWithArray:@[@"v", @"c", @"f", @"id"]];
    NSSet<NSString *> *raw = [base setByAddingObject:@"format"];
    NSSet<NSString *> *limited = [base setByAddingObject:@"maxBitRate"];
    if (time_origin_ms > 0) limited = [limited setByAddingObject:@"timeOffset"];
    NSSet<NSString *> *allowed = [raw setByAddingObjectsFromSet:limited];
    NSSet<NSString *> *rates = [NSSet setWithArray:@[@"96", @"160", @"256"]];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<NSURLQueryItem *> *query = [NSMutableArray arrayWithCapacity:8];
    for (NSURLQueryItem *item in parts.queryItems) {
        if (![allowed containsObject:item.name] || [seen containsObject:item.name] ||
            item.value.length == 0 || item.value.length > 1024 ||
            [item.value rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound)
            return nil;
        if (([item.name isEqualToString:@"format"] && ![item.value isEqualToString:@"raw"]) ||
            ([item.name isEqualToString:@"timeOffset"] && (time_origin_ms == 0 || time_origin_ms % 1000 != 0 ||
              ![item.value isEqualToString:[NSString stringWithFormat:@"%llu", (unsigned long long)(time_origin_ms / 1000)]])) ||
            ([item.name isEqualToString:@"maxBitRate"] && ![rates containsObject:item.value]) ||
            ([item.name isEqualToString:@"v"] && ![item.value isEqualToString:@"1.16.1"]) ||
            ([item.name isEqualToString:@"c"] && ![item.value isEqualToString:@"Bell"]) ||
            ([item.name isEqualToString:@"f"] && ![item.value isEqualToString:@"json"])) return nil;
        [seen addObject:item.name];
        [query addObject:item];
    }
    if (!((!time_origin_ms && [seen isEqualToSet:raw]) || [seen isEqualToSet:limited])) return nil;
    // Stock Subsonic expects its existing authentication parameters in the
    // request. Construct them only in this native transport, never in the
    // Swift UI, a public playback payload, or a redirect target.
    [query addObject:[NSURLQueryItem queryItemWithName:@"u" value:user]];
    [query addObject:[NSURLQueryItem queryItemWithName:@"s" value:saltValue]];
    [query addObject:[NSURLQueryItem queryItemWithName:@"t" value:tokenValue]];
    parts.queryItems = query;
    // NSURLComponents allows '+' as a literal query character. Stock form
    // decoders can read it as space unless it is explicitly percent escaped.
    parts.percentEncodedQuery = [parts.percentEncodedQuery stringByReplacingOccurrencesOfString:@"+" withString:@"%2B"];
    NSURL *resource = parts.URL;
    return resource ? [[FAFoundationAppleRangeSource alloc] initWithURL:resource header:nil value:nil allowSequential:allowSequential] : nil;
}

static FAFoundationAppleRangeSource *subsonicRangeSource(
    const char *url, const char *username, const char *salt, const char *token, BOOL allowSequential
) {
    return subsonicRangeSourceV2(url, username, salt, token, allowSequential, 0);
}

// A nonzero server timeline is admitted only when the authenticated KMP
// adapter's explicit offset is present in the actual selected endpoint.
static BOOL matchesHeaderTimeOrigin(const char *url, const char *header, uint64_t origin) {
    if (!origin) return YES;
    NSURLComponents *parts = sanitizedComponents(url);
    NSString *kind = boundedUTF8(header, 32);
    BOOL ticks = [kind isEqualToString:@"X-Emby-Token"] && [parts.path hasSuffix:@"/stream.aac"];
    BOOL seconds = [kind isEqualToString:@"X-Plex-Token"] &&
                   [parts.path hasSuffix:@"/music/:/transcode/universal/start.mp3"];
    if (!ticks && !seconds) return NO;
    NSString *field = ticks ? @"startTimeTicks" : @"offset";
    NSString *found = nil;
    for (NSURLQueryItem *item in parts.queryItems) {
        if (![item.name isEqualToString:field]) continue;
        if (found || !item.value || item.value.length > 32) return NO;
        found = item.value;
    }
    if (ticks) return [found isEqualToString:[NSString stringWithFormat:@"%llu", (unsigned long long)(origin * 10000)]];
    if (!found.length) return NO;
    NSScanner *scanner = [NSScanner scannerWithString:found];
    scanner.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    scanner.charactersToBeSkipped = nil;
    double value = 0;
    return [scanner scanDouble:&value] && scanner.isAtEnd && isfinite(value) &&
           fabs(value * 1000.0 - (double)origin) < 0.001;
}

// Local successors use the same asynchronously primed source lane as HTTP.
// No separate local queue position is presented until the graph's real
// transition event. It also avoids opening/reading a disk file at EOF.
__attribute__((visibility("hidden"))) extern bool fa_ios_prepare_local_successor(
    fa_engine *, const fa_source *, uint64_t transition_id, const int32_t hints[10]);
typedef struct {
    int fd;
    int64_t size;
    atomic_bool cancelled;
} FAFoundationLocalFile;
static int readLocalSuccessor(void *context, int64_t offset, uint8_t *bytes, int count) {
    FAFoundationLocalFile *file = context;
    if (offset < 0 || !bytes || count <= 0) return -1;
    while (!atomic_load_explicit(&file->cancelled, memory_order_acquire)) {
        if (offset >= file->size) return 0;
        const size_t amount = (size_t)MIN((int64_t)count, file->size - offset);
        const ssize_t result = pread(file->fd, bytes, amount, (off_t)offset);
        if (result > 0) return (int)result;
        if (result == 0 || errno != EINTR) return -1; // File was truncated / read error.
    }
    return -1;
}
static int64_t sizeLocalSuccessor(void *context) {
    FAFoundationLocalFile *file = context;
    return atomic_load_explicit(&file->cancelled, memory_order_acquire) ? -1 : file->size;
}
static void cancelLocalSuccessor(void *context) {
    FAFoundationLocalFile *file = context;
    atomic_store_explicit(&file->cancelled, true, memory_order_release);
}
static void closeLocalSuccessor(void *context) {
    FAFoundationLocalFile *file = context;
    close(file->fd);
    free(file);
}

bool fa_ios_engine_prepare_path_transition_v1(
    fa_engine *engine, const char *path, uint64_t transition_id, const int32_t hints[10]
) {
    if (!engine || !path || path[0] != '/' || !transition_id) return false;
    const int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return false;
    struct stat status;
    if (fstat(fd, &status) != 0 || !S_ISREG(status.st_mode) || status.st_size <= 0) {
        close(fd);
        return false;
    }
    FAFoundationLocalFile *file = calloc(1, sizeof(*file));
    if (!file) {
        close(fd);
        return false;
    }
    file->fd = fd;
    file->size = (int64_t)status.st_size;
    atomic_init(&file->cancelled, false);
    const fa_source source = {
        .context = file, .read_at = readLocalSuccessor, .get_size = sizeLocalSuccessor,
        .cancel = cancelLocalSuccessor, .close = closeLocalSuccessor,
    };
    const bool accepted = fa_ios_prepare_local_successor(engine, &source, transition_id, hints);
    if (!accepted) closeLocalSuccessor(file);
    return accepted;
}

static bool submitTimedRange(
    fa_engine *engine, FAFoundationAppleRangeSource *source,
    uint64_t position_ms, uint64_t decoder_seek_ms, uint64_t duration_ms, bool paused,
    uint64_t transition_id, const int32_t hints[10]
) {
    if (!source) return false;
    if (position_ms > kTimelineLimitMs || duration_ms > kTimelineLimitMs) {
        [source cancel];
        return false;
    }
    fa_source callbacks = {
        .context = (__bridge_retained void *)source, .read_at = readRange,
        .get_size = rangeSize, .cancel = cancelRange, .close = closeRange,
    };
    const bool accepted = transition_id != 0 ?
        fa_engine_prepare_transition_source_v2(engine, &callbacks, true, duration_ms, transition_id, hints) :
        fa_engine_play_source_v2(engine, &callbacks, true, position_ms, decoder_seek_ms, duration_ms, paused);
    if (!accepted) closeRange(callbacks.context);
    return accepted;
}

static bool submitRange(fa_engine *engine, FAFoundationAppleRangeSource *source,
    uint64_t position_ms, uint64_t duration_ms, bool paused, uint64_t transition_id, const int32_t hints[10]) {
    return submitTimedRange(engine, source, position_ms, position_ms, duration_ms, paused, transition_id, hints);
}

// Host may build an offer inside the KMP one-use credential callback and
// hand only the opaque lease to the serialized audio lane. This allocates
// transport state but starts no request until Foundation admits a source.
struct fa_ios_direct_offer {
    void *source;
    uint64_t decoder_seek_ms;
    uint64_t position_ms;
    uint64_t duration_ms;
};
static atomic_uint outstanding_offers;

static fa_ios_direct_offer *newOffer(FAFoundationAppleRangeSource *source, uint64_t position_ms, uint64_t duration_ms) {
    if (!source) return NULL;
    if (atomic_fetch_add_explicit(&outstanding_offers, 1, memory_order_acq_rel) >= 4) {
        atomic_fetch_sub_explicit(&outstanding_offers, 1, memory_order_acq_rel);
        [source cancel];
        return NULL;
    }
    fa_ios_direct_offer *offer = malloc(sizeof(*offer));
    if (!offer) {
        atomic_fetch_sub_explicit(&outstanding_offers, 1, memory_order_acq_rel);
        [source cancel];
        return NULL;
    }
    *offer = (fa_ios_direct_offer){
        .source = (__bridge_retained void *)source,
        .decoder_seek_ms = position_ms,
        .position_ms = position_ms,
        .duration_ms = duration_ms,
    };
    return offer;
}

fa_ios_direct_offer *fa_ios_direct_offer_http_v1(
    const char *url, const char *header_name, const char *header_value,
    uint64_t position_ms, uint64_t duration_ms
) {
    if (position_ms > kTimelineLimitMs || duration_ms > kTimelineLimitMs) return NULL;
    @autoreleasepool {
        return newOffer(headerRangeSource(url, header_name, header_value, position_ms == 0),
                        position_ms, duration_ms);
    }
}
fa_ios_direct_offer *fa_ios_direct_offer_subsonic_v1(
    const char *url, const char *username, const char *salt, const char *token,
    uint64_t position_ms, uint64_t duration_ms
) {
    if (position_ms > kTimelineLimitMs || duration_ms > kTimelineLimitMs) return NULL;
    @autoreleasepool {
        return newOffer(subsonicRangeSource(url, username, salt, token, position_ms == 0),
                        position_ms, duration_ms);
    }
}

fa_ios_direct_offer *fa_ios_direct_offer_http_v2(
    const char *url, const char *header_name, const char *header_value,
    uint64_t position_ms, uint64_t duration_ms, uint64_t time_origin_ms
) {
    if (!time_origin_ms) return fa_ios_direct_offer_http_v1(url, header_name, header_value, position_ms, duration_ms);
    if (time_origin_ms != position_ms || position_ms > kTimelineLimitMs || duration_ms > kTimelineLimitMs ||
        (duration_ms && position_ms > duration_ms)) return NULL;
    @autoreleasepool {
        if (!matchesHeaderTimeOrigin(url, header_name, time_origin_ms)) return NULL;
        fa_ios_direct_offer *offer = newOffer(headerRangeSource(url, header_name, header_value, YES), position_ms, duration_ms);
        if (offer) offer->decoder_seek_ms = 0;
        return offer;
    }
}
fa_ios_direct_offer *fa_ios_direct_offer_subsonic_v2(
    const char *url, const char *username, const char *salt, const char *token,
    uint64_t position_ms, uint64_t duration_ms, uint64_t time_origin_ms
) {
    if (!time_origin_ms) return fa_ios_direct_offer_subsonic_v1(url, username, salt, token, position_ms, duration_ms);
    if (time_origin_ms != position_ms || position_ms > kTimelineLimitMs || duration_ms > kTimelineLimitMs ||
        (duration_ms && position_ms > duration_ms)) return NULL;
    @autoreleasepool {
        fa_ios_direct_offer *offer = newOffer(subsonicRangeSourceV2(url, username, salt, token, YES, time_origin_ms),
                                             position_ms, duration_ms);
        if (offer) offer->decoder_seek_ms = 0;
        return offer;
    }
}

void fa_ios_direct_offer_set_cache_key_v1(fa_ios_direct_offer *offer, const char *key) {
    if (!offer || !key) return;
    @autoreleasepool {
        NSString *value = boundedUTF8(key, 129);
        if (value) [(__bridge FAFoundationAppleRangeSource *)offer->source attachCacheKey:value];
    }
}

static FAFoundationAppleRangeSource *takeOffer(fa_ios_direct_offer *offer) {
    FAFoundationAppleRangeSource *source = (__bridge_transfer FAFoundationAppleRangeSource *)offer->source;
    free(offer);
    atomic_fetch_sub_explicit(&outstanding_offers, 1, memory_order_acq_rel);
    return source;
}
void fa_ios_direct_offer_discard_v1(fa_ios_direct_offer *offer) {
    if (!offer) return;
    @autoreleasepool { [takeOffer(offer) cancel]; }
}

bool fa_ios_engine_play_direct_offer_v1(fa_engine *engine, fa_ios_direct_offer *offer, bool paused) {
    if (!offer) return false;
    @autoreleasepool {
        const uint64_t position = offer->position_ms, duration = offer->duration_ms, decoderSeek = offer->decoder_seek_ms;
        FAFoundationAppleRangeSource *source = takeOffer(offer);
        if (!engine) {
            [source cancel];
            return false;
        }
        return submitTimedRange(engine, source, position, decoderSeek, duration, paused, 0, NULL);
    }
}

bool fa_ios_engine_prepare_direct_offer_v1(
    fa_engine *engine, fa_ios_direct_offer *offer, uint64_t transition_id, const int32_t hints[10]
) {
    return fa_ios_engine_prepare_direct_offer_v2(engine, offer, transition_id, hints, false);
}
bool fa_ios_engine_prepare_direct_offer_v2(
    fa_engine *engine, fa_ios_direct_offer *offer, uint64_t transition_id, const int32_t hints[10], bool require_range
) {
    if (!offer) return false;
    @autoreleasepool {
        const uint64_t position = offer->position_ms, duration = offer->duration_ms;
        FAFoundationAppleRangeSource *source = takeOffer(offer);
        if (!engine || !transition_id || position != 0) {
            [source cancel];
            return false;
        }
        if (require_range) [source requireByteRanges];
        return submitRange(engine, source, 0, duration, false, transition_id, hints);
    }
}

bool fa_ios_engine_play_http_range_v1(
    fa_engine *engine, const char *url, const char *header_name, const char *header_value,
    uint64_t position_ms, uint64_t duration_ms, bool paused
) {
    if (!engine) return false;
    @autoreleasepool {
        return submitRange(engine, headerRangeSource(url, header_name, header_value, NO),
            position_ms, duration_ms, paused, 0, NULL);
    }
}

bool fa_ios_engine_play_subsonic_http_range_v1(
    fa_engine *engine, const char *url, const char *username, const char *salt, const char *token,
    uint64_t position_ms, uint64_t duration_ms, bool paused
) {
    if (!engine) return false;
    @autoreleasepool {
        return submitRange(engine, subsonicRangeSource(url, username, salt, token, NO),
            position_ms, duration_ms, paused, 0, NULL);
    }
}

bool fa_ios_engine_prepare_http_transition_v1(
    fa_engine *engine, const char *url, const char *header_name, const char *header_value,
    uint64_t duration_ms, uint64_t transition_id, const int32_t hints[10]
) {
    if (!engine || !transition_id) return false;
    @autoreleasepool {
        return submitRange(engine, headerRangeSource(url, header_name, header_value, NO),
            0, duration_ms, false, transition_id, hints);
    }
}

bool fa_ios_engine_prepare_subsonic_http_transition_v1(
    fa_engine *engine, const char *url, const char *username, const char *salt, const char *token,
    uint64_t duration_ms, uint64_t transition_id, const int32_t hints[10]
) {
    if (!engine || !transition_id) return false;
    @autoreleasepool {
        return submitRange(engine, subsonicRangeSource(url, username, salt, token, NO),
            0, duration_ms, false, transition_id, hints);
    }
}

bool fa_ios_engine_play_http_direct_v1(
    fa_engine *engine, const char *url, const char *header_name, const char *header_value,
    uint64_t position_ms, uint64_t duration_ms, bool paused
) {
    if (!engine) return false;
    @autoreleasepool {
        return submitRange(engine, headerRangeSource(url, header_name, header_value, position_ms == 0),
            position_ms, duration_ms, paused, 0, NULL);
    }
}

bool fa_ios_engine_play_subsonic_http_direct_v1(
    fa_engine *engine, const char *url, const char *username, const char *salt, const char *token,
    uint64_t position_ms, uint64_t duration_ms, bool paused
) {
    if (!engine) return false;
    @autoreleasepool {
        return submitRange(engine, subsonicRangeSource(url, username, salt, token, position_ms == 0),
            position_ms, duration_ms, paused, 0, NULL);
    }
}

bool fa_ios_engine_prepare_http_direct_transition_v1(
    fa_engine *engine, const char *url, const char *header_name, const char *header_value,
    uint64_t duration_ms, uint64_t transition_id, const int32_t hints[10]
) {
    if (!engine || !transition_id) return false;
    @autoreleasepool {
        return submitRange(engine, headerRangeSource(url, header_name, header_value, YES),
            0, duration_ms, false, transition_id, hints);
    }
}

bool fa_ios_engine_prepare_subsonic_http_direct_transition_v1(
    fa_engine *engine, const char *url, const char *username, const char *salt, const char *token,
    uint64_t duration_ms, uint64_t transition_id, const int32_t hints[10]
) {
    if (!engine || !transition_id) return false;
    @autoreleasepool {
        return submitRange(engine, subsonicRangeSource(url, username, salt, token, YES),
            0, duration_ms, false, transition_id, hints);
    }
}
