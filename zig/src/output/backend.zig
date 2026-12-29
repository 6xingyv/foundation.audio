pub const Render = *const fn (?*anyopaque, [*c]f32, u32) callconv(.c) void;
pub const RouteWake = *const fn (?*anyopaque) callconv(.c) void;

pub const max_output_channels = 32;
pub const max_advertised_formats = 64;

pub const Channel = enum(u8) {
    unknown,
    mono,
    front_left,
    front_right,
    front_center,
    lfe,
    back_left,
    back_right,
    front_left_of_center,
    front_right_of_center,
    back_center,
    side_left,
    side_right,
    top_center,
    top_front_left,
    top_front_center,
    top_front_right,
    top_back_left,
    top_back_center,
    top_back_right,
};

pub const Encoding = enum(u8) { unknown, u8, s16, s24, s32, f32 };
pub const Kind = enum(u8) { unknown, virtual, speakers, headphones, digital, line };
pub const LayoutChoice = enum { explicit, verified_endpoint, stereo_fallback };

pub const Pcm = struct {
    sample_rate: u32 = 0,
    channels: u32 = 0,
    encoding: Encoding = .unknown,
    /// Order reported by the backend or selected by the caller. For a backend
    /// stream, Miniaudio may substitute a conventional map; it does not prove
    /// that physical speakers, headphones, or the system mixer use this map.
    channel_map: [max_output_channels]Channel = @splat(.unknown),

    pub fn orderedMap(self: *const Pcm) ?[]const Channel {
        if (self.channels == 0 or self.channels > self.channel_map.len) return null;
        const positions = self.channel_map[0..self.channels];
        return if (validMap(positions)) positions else null;
    }
};

pub fn validMap(positions: []const Channel) bool {
    if (positions.len == 0 or positions.len > max_output_channels) return false;
    for (positions, 0..) |p, i| {
        if (p == .unknown or (p == .mono and positions.len != 1)) return false;
        for (positions[0..i]) |previous| if (p == previous) return false;
    }
    return true;
}

pub const Requested = struct {
    never_spatialize: bool = false,
    /// Zero lets the backend choose the callback sample rate.
    sample_rate: u32 = 0,
    channel_map: []const Channel = &.{ .front_left, .front_right },
};

pub const Advertised = struct {
    /// Zero rate/channels and unknown encoding are Miniaudio wildcards for
    /// this list only. Endpoint advertisements may be incomplete.
    pcm: Pcm,
    exclusive: bool,
};

pub const Formats = struct {
    callback: Pcm = .{},
    backend_stream: Pcm = .{},
    /// Backend-confirmed system mix only; e.g. WASAPI's shared GetMixFormat.
    system_mix: ?Pcm = null,
    verified_endpoint: ?Pcm = null,
    kind: Kind = .unknown,
    layout_choice: LayoutChoice = .explicit,
    /// An empty known list differs from no available capability query.
    advertised_available: bool = false,
    advertised_count: usize = 0,
    advertised: [max_advertised_formats]Advertised = undefined,
    backend_name: [32]u8 = @splat(0),
    device_name: [256]u8 = @splat(0),

    pub fn nativeFormats(self: *const Formats) ?[]const Advertised {
        return if (self.advertised_available) self.advertised[0..self.advertised_count] else null;
    }
};

pub const Device = struct {
    context: *anyopaque,
    sample_rate: u32,
    ops: *const Ops,
    /// Immutable snapshot captured at open, including the exact callback
    /// format. Control code must re-open before reusing endpoint facts after
    /// an observed reroute; callback shape stays as originally configured.
    open_formats: Formats = .{},

    pub const Ops = struct {
        start: *const fn (*anyopaque) bool,
        /// Control-thread only and idempotent. Returns only after every
        /// in-flight audio Render call has returned; Render cannot run again
        /// before start. RouteWake has a separate lifetime (see below).
        stop: *const fn (*anyopaque) void,
        close: *const fn (*anyopaque) void,
        /// Query from a control/worker thread. -1 means no reliable timestamp.
        presentation_delay_ns: *const fn (*anyopaque) i64,
        // >0 actual verified dry AAudio device ID, -1 dry with no ID, 0 unverified.
        unspatialized_android_route: ?*const fn (*anyopaque) i32 = null,
        route_generation: ?*const fn (*anyopaque) u32 = null,
        desktop_route_stable: ?*const fn (*anyopaque) bool = null,
        set_route_wakeup: ?*const fn (*anyopaque, ?RouteWake) void = null,
        // iOS only; reads the backend's cached physical stop evidence.
        ios_output_quiescent: ?*const fn (*anyopaque) bool = null,
    };

    /// RouteWake quiescence is guaranteed by close, not by disarming this listener.
    /// The wake callback uses the original caller context and may run on a
    /// backend thread at any time. It must only signal a control worker.
    pub fn setRouteWakeup(self: *const Device, wake: ?RouteWake) void {
        if (self.ops.set_route_wakeup) |set| set(self.context, wake);
    }

    pub fn routeGeneration(self: *const Device) u32 {
        return if (self.ops.route_generation) |generation| generation(self.context) else 0;
    }

    pub fn desktopRouteStable(self: *const Device) bool {
        return if (self.ops.desktop_route_stable) |query| query(self.context) else false;
    }

    pub fn routeChanged(self: *const Device) bool {
        return self.routeGeneration() != 0;
    }
};

pub const Open = *const fn (Render, *anyopaque) anyerror!Device;

test "ordered maps never imply positions for unknown or ambiguous layouts" {
    const std = @import("std");
    var pcm: Pcm = .{ .sample_rate = 48_000, .channels = 6 };
    try std.testing.expect(pcm.orderedMap() == null);
    pcm.channel_map[0..6].* = .{ .front_left, .front_right, .front_center, .lfe, .back_left, .back_right };
    try std.testing.expectEqualSlices(Channel, &pcm.channel_map[0..6].*, pcm.orderedMap().?);
    pcm.channel_map[5] = .back_left;
    try std.testing.expect(pcm.orderedMap() == null);
    try std.testing.expect(!validMap(&.{ .mono, .front_right }));
    pcm.channels = max_output_channels + 1;
    try std.testing.expect(pcm.orderedMap() == null);
}
