const std = @import("std");

/// Right-handed renderer axes: +X forward, +Y left, +Z up (SOFA).
/// An active quaternion rotates head-local vectors into renderer/world axes.
/// Native adapters must first convert their input basis and timestamp epoch.
pub const Quaternion = struct {
    w: f32,
    x: f32,
    y: f32,
    z: f32,

    pub const identity: Quaternion = .{ .w = 1, .x = 0, .y = 0, .z = 0 };

    pub fn normalized(self: Quaternion) ?Quaternion {
        const w: f64 = self.w;
        const x: f64 = self.x;
        const y: f64 = self.y;
        const z: f64 = self.z;
        const norm = @sqrt(w * w + x * x + y * y + z * z);
        if (!(norm > 0) or !std.math.isFinite(norm)) return null;
        return .{ .w = @floatCast(w / norm), .x = @floatCast(x / norm), .y = @floatCast(y / norm), .z = @floatCast(z / norm) };
    }

    pub fn conjugate(self: Quaternion) Quaternion {
        return .{ .w = self.w, .x = -self.x, .y = -self.y, .z = -self.z };
    }

    pub fn mul(a: Quaternion, b: Quaternion) Quaternion {
        return .{
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
        };
    }

    pub fn rotate(self: Quaternion, v: [3]f32) [3]f32 {
        const qv: Quaternion = .{ .w = 0, .x = v[0], .y = v[1], .z = v[2] };
        const result = self.mul(qv).mul(self.conjugate());
        return .{ result.x, result.y, result.z };
    }

    fn neg(self: Quaternion) Quaternion {
        return .{ .w = -self.w, .x = -self.x, .y = -self.y, .z = -self.z };
    }

    // Relative unit rotation from a to b, with physical angle in [0, pi].
    fn shortestDelta(a: Quaternion, b: Quaternion) Quaternion {
        const delta = a.conjugate().mul(b).normalized() orelse Quaternion.identity;
        return if (delta.w < 0) delta.neg() else delta;
    }

    fn vectorMagnitude(self: Quaternion) f32 {
        return @sqrt(self.x * self.x + self.y * self.y + self.z * self.z);
    }

    fn scaledRotation(self: Quaternion, sin_half_angle: f32, half_angle: f32) Quaternion {
        if (sin_half_angle < 1e-8) return Quaternion.identity;
        const scale = @sin(half_angle) / sin_half_angle;
        return .{ .w = @cos(half_angle), .x = self.x * scale, .y = self.y * scale, .z = self.z * scale };
    }
};

/// Queue timestamps advance through a graph. An unmeasured render samples
/// the live sensor at one monotonic instant and never extrapolates it.
pub const RenderTime = union(enum) {
    none,
    projected: u64,
    observed: u64,

    pub fn fromPrediction(ns: ?u64) RenderTime {
        return if (ns) |time| .{ .projected = time } else .none;
    }

    pub fn advance(self: RenderTime, ns: u64) RenderTime {
        return switch (self) {
            .projected => |time| .{ .projected = time +| ns },
            else => self,
        };
    }
};

/// Render-local accommodation. Tracking APIs still distinguish real data
/// and do not report an interpolated fallback as a fresh sensor sample.
pub const RenderPose = struct {
    const settle_frames_ms = 180;
    origin: Quaternion = .identity,
    current: Quaternion = .identity,
    elapsed_ms: f32 = 0,

    pub fn next(self: *RenderPose, provider: *const HeadPoseProvider, time: ?u64, frames: usize, rate: u32) Quaternion {
        return self.nextAt(provider, RenderTime.fromPrediction(time), frames, rate);
    }

    pub fn nextAt(self: *RenderPose, provider: *const HeadPoseProvider, time: RenderTime, frames: usize, rate: u32) Quaternion {
        if (time != .none) {
            const sampled = switch (time) {
                .none => unreachable,
                .projected => |ns| provider.renderSampleAt(ns),
                .observed => |ns| provider.renderSampleWithoutPrediction(ns),
            };
            if (sampled) |sample| {
                if (sample) |active| {
                    self.origin = active;
                    self.current = active;
                    self.elapsed_ms = 0;
                    return active;
                }
            } else return self.current; // writer raced, not tracking loss
        }
        const step: f32 = @as(f32, @floatFromInt(frames)) * 1000 / @as(f32, @floatFromInt(@max(rate, 1)));
        self.elapsed_ms = @min(settle_frames_ms, self.elapsed_ms + step);
        const t = self.elapsed_ms / settle_frames_ms;
        if (t >= 1) {
            self.current = .identity;
        } else {
            const delta = Quaternion.shortestDelta(self.origin, .identity);
            const sine = delta.vectorMagnitude();
            const half_angle = std.math.atan2(sine, delta.w);
            const ease = t * t * (3 - 2 * t);
            self.current = self.origin.mul(delta.scaledRotation(sine, half_angle * ease)).normalized() orelse .identity;
        }
        return self.current;
    }
};

pub const Config = struct {
    stale_after_ns: u64 = 250 * std.time.ns_per_ms,
    max_prediction_ns: u64 = 30 * std.time.ns_per_ms,
    max_prediction_angle_rad: f32 = std.math.pi / 12.0,

    fn valid(self: Config) bool {
        return std.math.isFinite(self.max_prediction_angle_rad) and
            self.max_prediction_angle_rad >= 0 and self.max_prediction_angle_rad <= @as(f32, std.math.pi);
    }
};

const Sample = struct {
    timestamp_ns: u64,
    orientation: Quaternion,
};

const Snapshot = struct {
    earlier: ?Sample = null,
    latest: ?Sample = null,
};

const AtomicWord = std.atomic.Value(u32);

const AtomicSample = struct {
    timestamp: [2]AtomicWord = @splat(.init(0)),
    orientation: [4]AtomicWord = @splat(.init(0)),

    fn store(self: *AtomicSample, value: Sample) void {
        self.timestamp[0].store(@truncate(value.timestamp_ns), .seq_cst);
        self.timestamp[1].store(@truncate(value.timestamp_ns >> 32), .seq_cst);
        const q = value.orientation;
        for (&self.orientation, [_]f32{ q.w, q.x, q.y, q.z }) |*word, v|
            word.store(@bitCast(v), .seq_cst);
    }

    fn load(self: *const AtomicSample) Sample {
        const lo: u64 = self.timestamp[0].load(.seq_cst);
        const hi: u64 = self.timestamp[1].load(.seq_cst);
        return .{
            .timestamp_ns = lo | (hi << 32),
            .orientation = .{
                .w = @bitCast(self.orientation[0].load(.seq_cst)),
                .x = @bitCast(self.orientation[1].load(.seq_cst)),
                .y = @bitCast(self.orientation[2].load(.seq_cst)),
                .z = @bitCast(self.orientation[3].load(.seq_cst)),
            },
        };
    }
};

/// A single serialized producer owns push/recenter/clear; any number of readers
/// may query concurrently. Config is immutable after initialization; neither the
/// provider nor its backing memory may be moved/freed while readers use it.
pub const HeadPoseProvider = struct {
    config: Config = .{},
    // Producer-only state. Readers never inspect these non-atomic fields.
    last_raw: ?Sample = null,
    previous_raw: ?Sample = null,
    reference_inverse: Quaternion = Quaternion.identity,

    // All shared fields use native 32-bit atomics, including timestamps on
    // Android arm. Sequence and payload use SC operations so a reader that
    // sees the same even epoch on both sides cannot accept a torn pose.
    sequence: AtomicWord = .init(0),
    count: AtomicWord = .init(0),
    earlier: AtomicSample = .{},
    latest: AtomicSample = .{},

    pub fn init(config: Config) error{InvalidPoseConfig}!HeadPoseProvider {
        if (!config.valid()) return error.InvalidPoseConfig;
        return .{ .config = config };
    }

    /// Rejects invalid/nonfinite quaternions and non-increasing timestamps.
    pub fn push(self: *HeadPoseProvider, timestamp_ns: u64, orientation: Quaternion) bool {
        if (self.last_raw) |last| {
            if (timestamp_ns <= last.timestamp_ns) return false;
        }
        const q = orientation.normalized() orelse return false;
        self.previous_raw = self.last_raw;
        self.last_raw = .{ .timestamp_ns = timestamp_ns, .orientation = q };
        self.publish();
        return true;
    }

    /// Establish a measured forward reference without exposing the raw pose
    /// for a render block before recentering it.
    pub fn pushRecentered(self: *HeadPoseProvider, timestamp_ns: u64, orientation: Quaternion) bool {
        if (self.last_raw) |last| {
            if (timestamp_ns <= last.timestamp_ns) return false;
        }
        const q = orientation.normalized() orelse return false;
        self.last_raw = .{ .timestamp_ns = timestamp_ns, .orientation = q };
        self.previous_raw = null;
        self.reference_inverse = q.conjugate();
        self.publish();
        return true;
    }

    /// Make the latest raw pose the forward reference. Discard old velocity.
    pub fn recenter(self: *HeadPoseProvider) bool {
        const last = self.last_raw orelse return false;
        self.reference_inverse = last.orientation.conjugate();
        self.previous_raw = null;
        self.publish();
        return true;
    }

    /// Clear tracking on transport loss, route change, or timestamp epoch reset.
    pub fn clear(self: *HeadPoseProvider) void {
        self.previous_raw = null;
        self.last_raw = null;
        self.reference_inverse = Quaternion.identity;
        self.publish();
    }

    fn centered(self: *const HeadPoseProvider, value: Sample) Sample {
        return .{
            .timestamp_ns = value.timestamp_ns,
            .orientation = self.reference_inverse.mul(value.orientation).normalized() orelse Quaternion.identity,
        };
    }

    fn publish(self: *HeadPoseProvider) void {
        const epoch = self.sequence.load(.monotonic);
        self.sequence.store(epoch +% 1, .seq_cst);
        if (self.previous_raw) |value| self.earlier.store(self.centered(value));
        if (self.last_raw) |value| self.latest.store(self.centered(value));
        self.count.store(if (self.previous_raw != null) 2 else if (self.last_raw != null) 1 else 0, .seq_cst);
        self.sequence.store(epoch +% 2, .seq_cst);
    }

    fn trySnapshot(self: *const HeadPoseProvider) ?Snapshot {
        for (0..2) |_| {
            const start = self.sequence.load(.seq_cst);
            if (start & 1 != 0) continue;
            const count = self.count.load(.seq_cst);
            const result: Snapshot = .{
                .earlier = if (count == 2) self.earlier.load() else null,
                .latest = if (count != 0) self.latest.load() else null,
            };
            if (start == self.sequence.load(.seq_cst)) return result;
        }
        return null;
    }

    /// Returns null only for a racing producer. A renderer may retain its last
    /// pose for this callback. Missing/stale poses explicitly return identity.
    pub fn trySampleAt(self: *const HeadPoseProvider, presentation_ns: u64) ?Quaternion {
        return (self.renderSampleAt(presentation_ns) orelse return null) orelse Quaternion.identity;
    }

    fn renderSampleWithoutPrediction(self: *const HeadPoseProvider, now_ns: u64) ??Quaternion {
        const snapshot = self.trySnapshot() orelse return null;
        const latest = snapshot.latest orelse return @as(?Quaternion, null);
        // Use the preceding sample if the publisher raced ahead of this
        // callback's stamp; never infer a future pose from an unknown queue.
        const sample = if (latest.timestamp_ns <= now_ns) latest else
            snapshot.earlier orelse return @as(?Quaternion, null);
        if (sample.timestamp_ns > now_ns or now_ns - sample.timestamp_ns > self.config.stale_after_ns)
            return @as(?Quaternion, null);
        return @as(?Quaternion, sample.orientation);
    }

    /// Outer null is contended; inner null means confirmed stale/disconnected.
    fn renderSampleAt(self: *const HeadPoseProvider, presentation_ns: u64) ??Quaternion {
        const snapshot = self.trySnapshot() orelse return null;
        const latest = snapshot.latest orelse return @as(?Quaternion, null);
        const ahead = presentation_ns -| latest.timestamp_ns;
        if (ahead > self.config.stale_after_ns) return @as(?Quaternion, null);
        const earlier = snapshot.earlier orelse return @as(?Quaternion, latest.orientation);
        if (presentation_ns <= earlier.timestamp_ns) return @as(?Quaternion, earlier.orientation);
        if (presentation_ns == latest.timestamp_ns) return @as(?Quaternion, latest.orientation);

        const delta = Quaternion.shortestDelta(earlier.orientation, latest.orientation);
        const sine = delta.vectorMagnitude();
        const half_angle = std.math.atan2(sine, delta.w);
        const interval: f64 = @floatFromInt(latest.timestamp_ns - earlier.timestamp_ns);
        if (ahead == 0) {
            const offset: f64 = @floatFromInt(presentation_ns - earlier.timestamp_ns);
            const angle = half_angle * @as(f32, @floatCast(offset / interval));
            return @as(?Quaternion, earlier.orientation.mul(delta.scaledRotation(sine, angle)).normalized() orelse Quaternion.identity);
        }

        // Constant angular velocity over the two most recent time samples.
        // Bound both time and angle so erratic input can't swing the soundstage.
        const dt: f64 = @floatFromInt(@min(ahead, self.config.max_prediction_ns));
        const predicted = @min(half_angle * @as(f32, @floatCast(dt / interval)), self.config.max_prediction_angle_rad * 0.5);
        return @as(?Quaternion, latest.orientation.mul(delta.scaledRotation(sine, predicted)).normalized() orelse Quaternion.identity);
    }

    pub fn isTrackingAt(self: *const HeadPoseProvider, now_ns: u64) bool {
        const snapshot = self.trySnapshot() orelse return false;
        const latest = snapshot.latest orelse return false;
        return now_ns -| latest.timestamp_ns <= self.config.stale_after_ns;
    }

    pub fn sampleAt(self: *const HeadPoseProvider, presentation_ns: u64) Quaternion {
        return self.trySampleAt(presentation_ns) orelse Quaternion.identity;
    }
};

fn yaw(angle: f32) Quaternion {
    return .{ .w = @cos(angle * 0.5), .x = 0, .y = 0, .z = @sin(angle * 0.5) };
}

fn expectYaw(expected: f32, q: Quaternion) !void {
    const v = q.rotate(.{ 1, 0, 0 });
    try std.testing.expectApproxEqAbs(@sin(expected), v[1], 0.0001);
    try std.testing.expectApproxEqAbs(@cos(expected), v[0], 0.0001);
}

test "pose validates input and timestamp, preserves exact samples, and clears" {
    var p: HeadPoseProvider = .{};
    try expectYaw(0, p.sampleAt(0));
    try std.testing.expect(!p.recenter());
    try std.testing.expect(!p.push(0, .{ .w = 0, .x = 0, .y = 0, .z = 0 }));
    try std.testing.expect(!p.push(0, .{ .w = std.math.nan(f32), .x = 0, .y = 0, .z = 0 }));
    try std.testing.expect(p.push(0, .{ .w = 2, .x = 0, .y = 0, .z = 2 }));
    try std.testing.expect(!p.push(0, Quaternion.identity));
    try expectYaw(std.math.pi / 2.0, p.sampleAt(0));
    const precise: u64 = (1 << 40) + 347;
    try std.testing.expect(p.push(precise, yaw(0.3)));
    try std.testing.expect(!p.push(precise - 1, Quaternion.identity));
    try expectYaw(0.3, p.sampleAt(precise));
    p.clear();
    try expectYaw(0, p.sampleAt(precise));
    try std.testing.expect(p.push(0, Quaternion.identity));
}

test "pose uses shortest-arc interpolation across quaternion sign changes" {
    var p: HeadPoseProvider = .{};
    try std.testing.expect(p.push(100, yaw(170.0 * std.math.pi / 180.0)));
    try std.testing.expect(p.push(300, yaw(-170.0 * std.math.pi / 180.0)));
    try expectYaw(std.math.pi, p.sampleAt(200));
    try expectYaw(170.0 * std.math.pi / 180.0, p.sampleAt(99));
}

test "pose bounds prediction duration and angle and returns fixed pose on timeout" {
    var p = try HeadPoseProvider.init(.{
        .max_prediction_ns = 20,
        .max_prediction_angle_rad = 0.3,
        .stale_after_ns = 100,
    });
    try std.testing.expect(p.push(100, yaw(0)));
    try std.testing.expect(p.push(120, yaw(0.4)));
    try expectYaw(0.6, p.sampleAt(130));
    try expectYaw(0.7, p.sampleAt(141));
    try expectYaw(0.7, p.sampleAt(220));
    try expectYaw(0, p.sampleAt(221));

    var time_limited = try HeadPoseProvider.init(.{ .max_prediction_ns = 5, .max_prediction_angle_rad = 1.0 });
    try std.testing.expect(time_limited.push(10, yaw(0)));
    try std.testing.expect(time_limited.push(20, yaw(0.4)));
    try expectYaw(0.6, time_limited.sampleAt(100));
}

test "recenter removes old velocity and redefines forward orientation" {
    var p: HeadPoseProvider = .{};
    try std.testing.expect(p.push(10, yaw(0.3)));
    try std.testing.expect(p.push(20, yaw(0.7)));
    try std.testing.expect(p.recenter());
    try expectYaw(0, p.sampleAt(30));
    try std.testing.expect(p.push(40, yaw(0.9)));
    try expectYaw(0.1, p.sampleAt(30));
    try expectYaw(0.2, p.sampleAt(40));
}

test "an in-flight producer cannot make a reader accept torn data or spin" {
    var p: HeadPoseProvider = .{};
    try std.testing.expect(p.push(0, yaw(0.3)));
    p.sequence.store(3, .seq_cst);
    try std.testing.expectEqual(@as(?Quaternion, null), p.trySampleAt(0));
    try expectYaw(0, p.sampleAt(0));
}
