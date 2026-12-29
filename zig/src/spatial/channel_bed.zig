const std = @import("std");
const formats = @import("../graph/format.zig");
const Mapper = @import("../output/sink.zig").Mapper;
const vbap = @import("vbap.zig");

fn find(layout: *const formats.Layout, role: formats.Speaker) ?usize {
    return std.mem.indexOfScalar(formats.Speaker, layout.speakers(), role);
}

fn bass(role: formats.Speaker) bool {
    return role == .lfe or role == .lfe2;
}

/// Compile once in the producer: exact roles are copies, missing directional
/// feeds use constant matrix columns. The source is never promoted to objects.
pub fn matrix(a: std.mem.Allocator, src: formats.Layout, dst: formats.Layout, calibration: []const vbap.Calibration) !Mapper {
    if (!src.valid() or !dst.valid()) return error.InvalidOutputLayout;
    if (Mapper.init(src, dst, .direct)) |exact| return exact else |err| {
        if (err != error.UnsupportedOutputRoute) return err;
    }
    var map: Mapper = .{
        .source = src,
        .destination = dst,
        .source_channels = src.channels(),
        .destination_channels = dst.channels(),
        .identity = false,
    };
    if (src.channels() == 1 and src.speakers()[0] == .mono) {
        if (find(&dst, .front_center)) |center| {
            map.rows[center][0] = 1;
            return map;
        }
        if (find(&dst, .front_left)) |l| if (find(&dst, .front_right)) |r| {
            map.rows[l][0] = 1;
            map.rows[r][0] = 1;
            return map;
        };
    }
    const stereo: formats.Layout = .stereo;
    const mono: formats.Layout = .mono;
    if (dst.eql(&stereo) or dst.eql(&mono))
        return Mapper.init(src, dst, .fold_to_stereo);

    var pan: ?vbap.Renderer = null;
    defer if (pan) |*renderer| renderer.deinit(a);
    const dst_lfe = find(&dst, .lfe) orelse find(&dst, .lfe2);
    const collapse = find(&src, .lfe) != null and find(&src, .lfe2) != null and
        (find(&dst, .lfe) == null or find(&dst, .lfe2) == null);
    for (src.speakers(), 0..) |role, input| {
        if (bass(role)) {
            if (find(&dst, role) orelse dst_lfe) |out| map.rows[out][input] = if (collapse) 0.5 else 1;
            continue;
        }
        if (find(&dst, role)) |out| {
            map.rows[out][input] = 1;
            continue;
        }
        const dir = vbap.nominalIn(&src, role) orelse return error.MissingSpeakerGeometry;
        if (pan == null) pan = try vbap.Renderer.init(a, dst, calibration);
        var gains: [formats.max_channels]f32 = undefined;
        pan.?.gains(dir, 0, gains[0..dst.channels()]);
        for (gains[0..dst.channels()], 0..) |g, out| map.rows[out][input] = g;
    }
    return map;
}

pub fn sums(map: *const Mapper) bool {
    if (map.identity) return false;
    for (map.rows[0..map.destination_channels]) |*row| {
        var amplitude: f32 = 0;
        for (row[0..map.source_channels]) |g| amplitude += @abs(g);
        if (amplitude > 1) return true;
    }
    return false;
}

/// Only for endpoints without a discrete LFE. One state per track and route,
/// entirely separate from directional rendering, head pose and room returns.
/// The two LFE feeds have identical filters and may be mixed before filtering.
pub const LfeFold = struct {
    indices: [2]usize,
    count: usize,
    dst: [2]usize,
    destinations: usize,
    trim: f32,
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z1: f32 = 0,
    z2: f32 = 0,

    pub fn init(src: formats.Layout, dst: formats.Layout, rate: u32) !?LfeFold {
        if (find(&dst, .lfe) != null or find(&dst, .lfe2) != null) return null;
        var ids: [2]usize = .{ 0, 0 };
        var count: usize = 0;
        for (src.speakers(), 0..) |role, idx| if (bass(role)) {
            ids[count] = idx;
            count += 1;
        };
        if (count == 0) return null;
        var to: [2]usize = .{ 0, 0 };
        var n: usize = 0;
        for ([_]formats.Speaker{ .front_left, .front_right }) |role| if (find(&dst, role)) |idx| {
            to[n] = idx;
            n += 1;
        };
        if (n == 0) {
            to[0] = find(&dst, .mono) orelse find(&dst, .front_center) orelse
                return error.UnsupportedBassRoute;
            n = 1;
        }
        // 120 Hz Butterworth; -6.02 dB bus headroom; no theatrical +10 dB added.
        const k = @tan(@as(f32, std.math.pi) * 120 / @as(f32, @floatFromInt(rate)));
        const q = @sqrt(@as(f32, 2));
        const inv = 1 / (1 + q * k + k * k);
        return .{
            .indices = ids,
            .count = count,
            .dst = to,
            .destinations = n,
            .trim = 0.5 / (@as(f32, @floatFromInt(count)) * @sqrt(@as(f32, @floatFromInt(n)))),
            .b0 = k * k * inv,
            .b1 = 2 * k * k * inv,
            .b2 = k * k * inv,
            .a1 = 2 * (k * k - 1) * inv,
            .a2 = (1 - q * k + k * k) * inv,
        };
    }

    pub fn reset(self: *LfeFold) void {
        self.z1 = 0;
        self.z2 = 0;
    }

    pub fn add(self: *LfeFold, input: ?[]const f32, stride: usize, out: []f32, channels: usize) void {
        for (0..out.len / channels) |i| {
            var x: f32 = 0;
            if (input) |pcm| for (self.indices[0..self.count]) |source| {
                const value = pcm[i * stride + source];
                if (std.math.isFinite(value)) x += value * self.trim;
            };
            const y = self.b0 * x + self.z1;
            self.z1 = self.b1 * x - self.a1 * y + self.z2;
            self.z2 = self.b2 * x - self.a2 * y;
            for (self.dst[0..self.destinations]) |index| out[i * channels + index] += y;
        }
    }
};
