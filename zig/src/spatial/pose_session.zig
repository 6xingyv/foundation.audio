const std = @import("std");
const pose = @import("head_pose.zig");
const io = std.Io.Threaded.global_single_threaded.io();
const max_future_ns = 20 * std.time.ns_per_ms;

pub const Route = enum(u32) { unclassified = 0, system_spatialized = 1, software_headphones = 2 };
pub const Source = enum(u32) { fixed = 0, external = 1, apple_headphones = 2 };

/// Host-calibrated active rotation mapping SOFA axes into the coordinate basis
/// of Core Motion's headphone attitude. The host must explicitly supply its
/// calibrated mapping and direction convention for the actual headset route.
pub const AppleCalibration = extern struct {
    sofa_to_native_w: f32,
    sofa_to_native_x: f32,
    sofa_to_native_y: f32,
    sofa_to_native_z: f32,
    attitude_is_world_to_head: u32,

    fn normalized(self: AppleCalibration) ?AppleCalibration {
        const basis = self.rotation().normalized() orelse return null;
        if (self.attitude_is_world_to_head > 1) return null;
        return .{
            .sofa_to_native_w = basis.w,
            .sofa_to_native_x = basis.x,
            .sofa_to_native_y = basis.y,
            .sofa_to_native_z = basis.z,
            .attitude_is_world_to_head = self.attitude_is_world_to_head,
        };
    }

    fn rotation(self: AppleCalibration) pose.Quaternion {
        return .{ .w = self.sofa_to_native_w, .x = self.sofa_to_native_x, .y = self.sofa_to_native_y, .z = self.sofa_to_native_z };
    }

    fn convert(self: AppleCalibration, raw: pose.Quaternion) ?pose.Quaternion {
        const normalized_attitude = raw.normalized() orelse return null;
        const active = if (self.attitude_is_world_to_head == 1) normalized_attitude.conjugate() else normalized_attitude;
        const basis = self.rotation();
        return basis.conjugate().mul(active).mul(basis).normalized();
    }
};

pub const NativeSample = *const fn (*anyopaque, bool, u64, f32, f32, f32, f32) callconv(.c) void;
pub const NativeBackend = struct {
    available: *const fn () callconv(.c) bool,
    start: *const fn (*anyopaque, NativeSample) callconv(.c) ?*anyopaque,
    /// After return, no more sample callbacks may reach the session.
    stop: *const fn (*anyopaque) callconv(.c) void,
};

const Configuration = packed struct(u32) {
    route: RouteBits = .unclassified,
    source: SourceBits = .fixed,
    reserved: u28 = 0,

    const RouteBits = enum(u2) { unclassified, system_spatialized, software_headphones };
    const SourceBits = enum(u2) { fixed, external, apple_headphones };

    fn encode(route: Route, source: Source) u32 {
        return @bitCast(Configuration{ .route = @fromBackingInt(@intCast(@backingInt(route))), .source = @fromBackingInt(@intCast(@backingInt(source))) });
    }
};

pub const Capability = struct {
    pub const external: u32 = 1 << 0;
    pub const apple_bridge_built: u32 = 1 << 1;
    pub const apple_headphone_available: u32 = 1 << 2;
    pub const tracking_fresh: u32 = 1 << 3;
    pub const software_headphones: u32 = 1 << 4;
};

pub const Session = struct {
    provider: pose.HeadPoseProvider = .{},
    configuration: std.atomic.Value(u32) = .init(0),
    // Writer serializes native callbacks, external input and recenter/clear.
    // Control serializes backend replacement. Render takes neither lock.
    control: std.Io.Mutex = .init,
    writer: std.Io.Mutex = .init,
    native: ?NativeHandle = null,
    calibration: ?AppleCalibration = null,
    needs_center: bool = false,

    const NativeHandle = struct { backend: *const NativeBackend, context: *anyopaque };

    fn config(self: *const Session) Configuration {
        return @bitCast(self.configuration.load(.acquire));
    }

    /// Snapshot the explicit route in one acquire load. Desktop auto-detection
    /// must distinguish "unclassified" from an already spatialized endpoint.
    pub fn currentRoute(self: *const Session) Route {
        return switch (self.config().route) {
            .unclassified => .unclassified,
            .system_spatialized => .system_spatialized,
            .software_headphones => .software_headphones,
        };
    }

    pub fn softwareHeadphones(self: *const Session) bool {
        return self.currentRoute() == .software_headphones;
    }

    /// Stable provider address for the active engine lifetime. A software
    /// binaural plan must also use the route gate, not infer it from pose data.
    pub fn providerIfSoftwareHeadphones(self: *const Session) ?*const pose.HeadPoseProvider {
        return if (self.softwareHeadphones()) &self.provider else null;
    }

    /// Call outside render. A software-headphones route asserts that the host
    /// has confirmed the output is headphones and disabled OS spatialization
    /// on that route. Unknown/unverified routes are not software-spatialized.
    /// On an unusable requested source, the selected route runs fixed pose
    /// and false is returned. A route change or source change discards samples.
    pub fn configure(self: *Session, route: Route, mode: Source, calibration: ?AppleCalibration, native_backend: ?*const NativeBackend) bool {
        self.control.lockUncancelable(io);
        defer self.control.unlock(io);
        _ = self.transition(route, .fixed, null);
        if (self.native) |old| old.backend.stop(old.context);
        self.native = null;
        if (mode == .fixed) return true;
        if (route != .software_headphones) return false;
        if (mode == .external) return self.transition(route, .external, null);

        const backend = native_backend orelse return false;
        const checked = (calibration orelse return false).normalized() orelse return false;
        if (!backend.available()) return false;
        _ = self.transition(route, .apple_headphones, checked);
        const context = backend.start(self, nativeSample) orelse {
            _ = self.transition(route, .fixed, null);
            return false;
        };
        self.native = .{ .backend = backend, .context = context };
        return true;
    }

    fn transition(self: *Session, route: Route, source: Source, calibration: ?AppleCalibration) bool {
        self.writer.lockUncancelable(io);
        defer self.writer.unlock(io);
        self.provider.clear();
        self.calibration = calibration;
        self.needs_center = source == .apple_headphones;
        self.configuration.store(Configuration.encode(route, source), .release);
        return true;
    }

    pub fn deinit(self: *Session) void {
        _ = self.configure(.unclassified, .fixed, null, null);
    }

    pub fn capabilities(self: *const Session, now_ns: u64, backend: ?*const NativeBackend) u32 {
        var bits = Capability.external;
        if (backend) |candidate| {
            bits |= Capability.apple_bridge_built;
            if (candidate.available()) bits |= Capability.apple_headphone_available;
        }
        if (self.softwareHeadphones()) bits |= Capability.software_headphones;
        if (self.provider.isTrackingAt(now_ns)) bits |= Capability.tracking_fresh;
        return bits;
    }

    /// Publish a normalized SOFA head-to-world timestamped pose from an
    /// external provider. Reject timestamps outside the engine's current
    /// monotonic window instead of holding a foreign-epoch pose indefinitely.
    pub fn pushExternal(self: *Session, now_ns: u64, timestamp_ns: u64, orientation: pose.Quaternion) bool {
        if (timestamp_ns > now_ns +| max_future_ns or now_ns -| timestamp_ns > self.provider.config.stale_after_ns)
            return false;
        self.writer.lockUncancelable(io);
        defer self.writer.unlock(io);
        if (self.config().source != .external) return false;
        return self.provider.push(timestamp_ns, orientation);
    }

    pub fn recenter(self: *Session, now_ns: u64) bool {
        self.writer.lockUncancelable(io);
        defer self.writer.unlock(io);
        return self.provider.isTrackingAt(now_ns) and self.provider.recenter();
    }

    /// Use on tracking or transport loss. Does not change the selected route.
    pub fn clear(self: *Session) void {
        self.writer.lockUncancelable(io);
        defer self.writer.unlock(io);
        self.provider.clear();
        self.needs_center = self.config().source == .apple_headphones;
    }

    fn nativeSample(context: *anyopaque, valid: bool, timestamp_ns: u64, w: f32, x: f32, y: f32, z: f32) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(context));
        self.writer.lockUncancelable(io);
        defer self.writer.unlock(io);
        if (self.config().source != .apple_headphones) return;
        if (!valid) {
            self.provider.clear();
            self.needs_center = true;
            return;
        }
        const calibration = self.calibration orelse return;
        const q = calibration.convert(.{ .w = w, .x = x, .y = y, .z = z }) orelse return;
        if (self.needs_center) {
            if (self.provider.pushRecentered(timestamp_ns, q)) self.needs_center = false;
        } else {
            _ = self.provider.push(timestamp_ns, q);
        }
    }
};

test "native unavailable and ambiguous or system-routed output never activate software tracking" {
    var session: Session = .{};
    defer session.deinit();
    try std.testing.expectEqual(Capability.external, session.capabilities(0, null));
    try std.testing.expect(!session.configure(.system_spatialized, .external, null, null));
    try std.testing.expect(!session.softwareHeadphones());
    try std.testing.expect(session.providerIfSoftwareHeadphones() == null);
    try std.testing.expect(!session.pushExternal(0, 0, pose.Quaternion.identity));
    try std.testing.expect(!session.configure(.software_headphones, .apple_headphones, null, null));
    try std.testing.expect(session.softwareHeadphones());
    try std.testing.expect(!session.pushExternal(0, 0, pose.Quaternion.identity));
}

test "external pose uses bounded monotonic timestamps and recenter/clear" {
    var session: Session = .{};
    defer session.deinit();
    try std.testing.expect(session.configure(.software_headphones, .external, null, null));
    const now = std.time.ns_per_s;
    const t: f32 = @sqrt(0.5);
    try std.testing.expect(!session.pushExternal(now, 0, pose.Quaternion.identity));
    try std.testing.expect(!session.pushExternal(now, now + 50 * std.time.ns_per_ms, pose.Quaternion.identity));
    try std.testing.expect(session.pushExternal(now, now, .{ .w = t, .x = 0, .y = 0, .z = t }));
    try std.testing.expectEqual(Capability.external | Capability.software_headphones | Capability.tracking_fresh, session.capabilities(now, null));
    try std.testing.expect(session.recenter(now));
    try std.testing.expectApproxEqAbs(@as(f32, 1), session.provider.sampleAt(now).w, 1e-6);
    try std.testing.expect(!session.recenter(now + std.time.ns_per_s));
    session.clear();
    try std.testing.expect(!session.recenter(now));
}

test "native dispatch accepts only selected source; calibrates first orientation and clears on loss" {
    const mock: NativeBackend = .{
        .available = struct {
            fn available() callconv(.c) bool {
                return true;
            }
        }.available,
        .start = struct {
            fn start(context: *anyopaque, sink: NativeSample) callconv(.c) ?*anyopaque {
                sink(context, true, 10, 1, 0, 0, 0);
                return context;
            }
        }.start,
        .stop = struct {
            fn stop(context: *anyopaque) callconv(.c) void {
                // A final racing delivery must be ignored after mode change.
                Session.nativeSample(context, true, 100, 1, 0, 0, 0);
            }
        }.stop,
    };
    const half: f32 = @sqrt(0.5);
    var session: Session = .{};
    defer session.deinit();
    try std.testing.expect(session.configure(.software_headphones, .apple_headphones, .{
        .sofa_to_native_w = half,
        .sofa_to_native_x = half,
        .sofa_to_native_y = 0,
        .sofa_to_native_z = 0,
        .attitude_is_world_to_head = 0,
    }, &mock));
    try std.testing.expect(!session.pushExternal(10, 10, pose.Quaternion.identity));
    Session.nativeSample(&session, true, 20, half, 0, -half, 0);
    const q = session.provider.sampleAt(20);
    const turned = q.rotate(.{ 1, 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), turned[1], 1e-5);
    Session.nativeSample(&session, false, 0, 0, 0, 0, 0);
    try std.testing.expect(!session.provider.isTrackingAt(20));
    try std.testing.expect(session.configure(.system_spatialized, .fixed, null, &mock));
    try std.testing.expect(!session.provider.isTrackingAt(100));
}
