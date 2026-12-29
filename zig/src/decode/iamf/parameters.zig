// SPDX-License-Identifier: LicenseRef-Mocha-1.0
//! Standalone IAMF v2.0 parameter definitions and temporal units.
//! Independent implementation of §§3.7, 3.8 and Animated Parameters.
//! The consumer uses +X front, +Y left, +Z up. Unlike that consumer's
//! normalized chord interpolation, IAMF requires SLERP for polar sources.
const std = @import("std");
const obj = @import("../../spatial/objects.zig");
const Segment = @import("gain.zig").Segment;
const Direction = obj.Direction;

pub const Cursor = struct {
    data: []const u8,

    pub fn take(self: *Cursor, n: usize) ![]const u8 {
        if (n > self.data.len) return error.TruncatedIamfObu;
        const out = self.data[0..n];
        self.data = self.data[n..];
        return out;
    }
    pub fn byte(self: *Cursor) !u8 {
        return (try self.take(1))[0];
    }
    pub fn leb(self: *Cursor) !u32 {
        var value: u64 = 0;
        for (0..8) |i| {
            const b = try self.byte();
            value |= @as(u64, b & 127) << @intCast(i * 7);
            if (b & 128 == 0) return std.math.cast(u32, value) orelse error.InvalidIamfLeb;
        }
        return error.InvalidIamfLeb;
    }
    pub fn strings(self: *Cursor, n: usize) !void {
        for (0..n) |_| {
            const size = std.mem.indexOfScalar(u8, self.data[0..@min(self.data.len, 128)], 0) orelse return error.InvalidIamfString;
            _ = try self.take(size + 1);
        }
    }
    pub fn done(self: Cursor) !void {
        if (self.data.len != 0) return error.UnconsumedIamfPayload;
    }
    fn signed(self: *Cursor, wide: bool) !f32 {
        if (wide) return @floatFromInt(std.mem.readInt(i16, (try self.take(2))[0..2], .big));
        return @floatFromInt(@as(i8, @bitCast(try self.byte())));
    }
    fn db(self: *Cursor) !f64 {
        return @as(f64, try self.signed(true)) / 256;
    }
};

const Coordinates = enum { polar, cart8, cart16 };
const Value = union(enum) {
    gain: f64,
    position: [2]Direction,
};
const Span = struct {
    end: usize,
    interpolation: union(enum) {
        gain: Segment,
        position: struct { from: [2]Direction, to: [2]Direction, step: bool },
    },
};

fn point(c: *Cursor, coordinates: Coordinates) !Direction {
    if (coordinates == .polar) {
        const b = std.mem.readInt(u24, (try c.take(3))[0..3], .big);
        const azimuth: i9 = @bitCast(@as(u9, @truncate(b >> 15)));
        const elevation: i8 = @bitCast(@as(u8, @truncate(b >> 7)));
        const az = std.math.degreesToRadians(@as(f32, @floatFromInt(std.math.clamp(azimuth, -180, 180))));
        const el = std.math.degreesToRadians(@as(f32, @floatFromInt(std.math.clamp(elevation, -90, 90))));
        const distance = @as(f32, @floatFromInt(b & 127)) / 127;
        return .{ distance * @cos(el) * @cos(az), distance * @cos(el) * @sin(az), distance * @sin(el) };
    }
    const wide = coordinates == .cart16;
    const scale: f32 = if (wide) 32767 else 127;
    const x = try c.signed(wide);
    const y = try c.signed(wide);
    const z = try c.signed(wide);
    return .{ y / scale, -x / scale, z / scale };
}

fn points(c: *Cursor, coordinates: Coordinates, count: usize) ![2]Direction {
    var result: [2]Direction = @splat(@splat(0));
    for (result[0..count]) |*p| {
        p.* = try point(c, coordinates);
        // The graph cannot represent a point at the listener's origin.
        if (obj.dot(p.*, p.*) <= 1e-12) return error.UnsupportedIamfOrigin;
    }
    return result;
}

fn interpolate(from: Direction, to: Direction, polar: bool, t: f32) !Direction {
    const a: Direction = @splat(1 - t);
    const b: Direction = @splat(t);
    if (!polar) return from * a + to * b;
    const u = obj.normalize(from);
    const v = obj.normalize(to);
    const cosine = std.math.clamp(obj.dot(u, v), -1, 1);
    if (cosine <= -1) return error.InvalidIamfPolarArc;
    const distance = (1 - t) * @sqrt(obj.dot(from, from)) + t * @sqrt(obj.dot(to, to));
    const theta = std.math.acos(cosine);
    const direction = if (theta < 0.0001)
        obj.normalize(u * a + v * b)
    else
        (u * @as(Direction, @splat(@sin((1 - t) * theta))) + v * @as(Direction, @splat(@sin(t * theta)))) / @as(Direction, @splat(@sin(theta)));
    return direction * @as(Direction, @splat(distance));
}

const Timing = struct {
    duration: u32,
    step: u32,
    count: u32,
    lengths: std.ArrayList(u32) = .empty,

    fn parse(c: *Cursor) !Timing {
        const duration = try c.leb();
        const step = try c.leb();
        if (duration == 0) return error.InvalidIamfDuration;
        const count = if (step == 0) try c.leb() else (duration - 1) / step + 1;
        if (count == 0 or count > 8192) return error.UnsupportedIamfSubblockCount;
        return .{ .duration = duration, .step = step, .count = count };
    }
};

pub const Parameter = struct {
    id: u32,
    rate: u32,
    coordinates: ?Coordinates = null,
    objects: usize,
    initial: Value,
    previous: Value,
    fixed: ?Timing = null,
    spans: std.ArrayList(Span) = .empty,
    cursor: usize = 0,
    block_offset: usize = 0,

    pub fn parse(a: std.mem.Allocator, c: *Cursor, objects: usize) !Parameter {
        const kind = if (objects == 0) 0 else try c.leb();
        const coordinates: ?Coordinates = switch (kind) {
            0 => if (objects == 0) null else return error.UnsupportedIamfPosition,
            3, 6 => .polar,
            4, 7 => .cart8,
            5, 8 => .cart16,
            else => return error.UnsupportedIamfPosition,
        };
        if (objects != 0 and objects != @as(usize, if (kind < 6) 1 else 2)) return error.InvalidIamfObjectCount;
        const id = try c.leb();
        const rate = try c.leb();
        if (rate == 0) return error.InvalidIamfParameterRate;
        var p: Parameter = .{ .id = id, .rate = rate, .objects = objects, .coordinates = coordinates, .initial = undefined, .previous = undefined };
        errdefer p.deinit(a);
        if (try c.byte() & 128 == 0) {
            p.fixed = try Timing.parse(c);
            const t = &p.fixed.?;
            if (t.step == 0) {
                var sum: u64 = 0;
                for (0..t.count) |_| {
                    const n = try c.leb();
                    if (n == 0) return error.InvalidIamfDuration;
                    sum += n;
                    try t.lengths.append(a, n);
                }
                if (sum != t.duration) return error.InvalidIamfDuration;
            }
        }
        p.initial = if (coordinates) |space| .{ .position = try points(c, space, objects) } else .{ .gain = try c.db() };
        p.previous = p.initial;
        return p;
    }

    pub fn sameDefinition(self: *const Parameter, other: *const Parameter) bool {
        if (self.id != other.id or self.rate != other.rate or self.objects != other.objects or
            self.coordinates != other.coordinates or !std.meta.eql(self.initial, other.initial)) return false;
        const fixed = self.fixed orelse return other.fixed == null;
        const rhs = other.fixed orelse return false;
        return fixed.count == rhs.count and fixed.step == rhs.step and fixed.duration == rhs.duration and
            std.mem.eql(u32, fixed.lengths.items, rhs.lengths.items);
    }

    pub fn deinit(self: *Parameter, a: std.mem.Allocator) void {
        if (self.fixed) |*t| t.lengths.deinit(a);
        self.spans.deinit(a);
    }

    pub fn reset(self: *Parameter) void {
        self.previous = self.initial;
        self.spans.clearRetainingCapacity();
        self.cursor = 0;
        self.block_offset = 0;
    }

    /// Advance by coded samples, not audible samples: front/back trimming
    /// affects the returned lease but not the parameter substream clock.
    pub fn begin(self: *Parameter, frames: usize) void {
        if (self.spans.items.len == 0) {
            self.previous = self.initial;
            return;
        }
        self.block_offset += frames;
        if (self.block_offset < self.spans.items[self.spans.items.len - 1].end) return;
        self.spans.clearRetainingCapacity();
        self.cursor = 0;
        self.block_offset = 0;
    }

    pub fn block(self: *Parameter, a: std.mem.Allocator, c: *Cursor, audio_rate: u32, frames: usize) !void {
        if (self.spans.items.len != 0) return error.DuplicateIamfParameterBlock;
        const timing = self.fixed orelse try Timing.parse(c);
        if (timing.duration > self.rate or frames == 0 or
            @as(u64, timing.duration) * audio_rate % (@as(u64, self.rate) * frames) != 0)
            return error.UnsupportedIamfParameterDuration;
        var elapsed: u32 = 0;
        var last: usize = 0;
        for (0..timing.count) |i| {
            const ticks = if (timing.step != 0) @min(timing.duration - elapsed, timing.step) else if (self.fixed != null) timing.lengths.items[i] else try c.leb();
            if (ticks == 0 or ticks > timing.duration - elapsed) return error.InvalidIamfDuration;
            elapsed += ticks;
            const end: usize = @intCast(@as(u64, elapsed) * audio_rate / self.rate);
            if (end <= last) return error.UnsupportedIamfSubsampleParameter;
            const animation = try c.leb();
            var span: Span = .{ .end = end, .interpolation = undefined };
            if (self.coordinates) |space| {
                if (animation != 0 and animation != 3) return error.UnsupportedIamfPositionAnimation;
                const to = try points(c, space, self.objects);
                span.interpolation = .{ .position = .{ .from = self.previous.position, .to = to, .step = animation == 0 } };
                self.previous = .{ .position = to };
            } else {
                if (animation > 4) return error.UnsupportedIamfGainAnimation;
                const from = if (animation < 3) try c.db() else self.previous.gain;
                const to = if (animation != 0) try c.db() else from;
                var curve: Segment = .{ .duration = ticks, .curve = if (animation == 0) .step else .linear, .from = from, .to = to };
                if (animation == 2 or animation == 4) {
                    curve.control_db = try c.db();
                    curve.control_time = @as(f64, @floatFromInt(try c.byte())) / 256;
                    if (curve.control_time != 0) curve.curve = .bezier;
                }
                span.interpolation = .{ .gain = curve };
                self.previous = .{ .gain = to };
            }
            try self.spans.append(a, span);
            last = end;
        }
        if (elapsed != timing.duration) return error.InvalidIamfDuration;
        try c.done();
    }

    /// Monotonic sample cursor. All lanes sharing a parameter are evaluated
    /// at the same sample before the caller advances to the next sample.
    pub fn at(self: *Parameter, offset: usize) !Value {
        const sample = self.block_offset + offset;
        if (self.spans.items.len == 0) return self.initial;
        while (self.cursor < self.spans.items.len and self.spans.items[self.cursor].end <= sample) self.cursor += 1;
        if (self.cursor == self.spans.items.len) return error.InvalidIamfTimestamp;
        const span = self.spans.items[self.cursor];
        const start = if (self.cursor == 0) 0 else self.spans.items[self.cursor - 1].end;
        if (sample < start) return error.InvalidIamfTimestamp;
        const t = @as(f64, @floatFromInt(sample - start)) / @as(f64, @floatFromInt(span.end - start));
        switch (span.interpolation) {
            .gain => |curve| return .{ .gain = curve.value(t) },
            .position => |p| {
                if (p.step) return .{ .position = p.to };
                var value = p.from;
                for (value[0..self.objects], 0..) |*v, ch| v.* = try interpolate(v.*, p.to[ch], self.coordinates == .polar, @floatCast(t));
                return .{ .position = value };
            },
        }
    }
};

test "v2 gain subblocks use decoded sample boundaries and reset across a gap" {
    var definition: Cursor = .{ .data = &.{ 1, 4, 128, 0, 0 } };
    const a = std.testing.allocator;
    var p = try Parameter.parse(a, &definition, 0);
    defer p.deinit(a);
    var payload: Cursor = .{ .data = &.{ 4, 0, 2, 1, 0, 246, 0, 3, 3, 0, 0 } };
    try p.block(a, &payload, 8, 8);
    try std.testing.expectEqual(@as(f64, -10), (try p.at(1)).gain);
    try std.testing.expectEqual(@as(f64, -5), (try p.at(5)).gain);
    p.begin(8);
    try std.testing.expectEqual(@as(f64, 0), (try p.at(1)).gain);
}

test "bounded IAMF leb128 rejects 32-bit overflow and unterminated values" {
    var high: Cursor = .{ .data = &.{ 128, 128, 128, 128, 16 } };
    try std.testing.expectError(error.InvalidIamfLeb, high.leb());
    var missing: Cursor = .{ .data = &.{ 128, 128 } };
    try std.testing.expectError(error.TruncatedIamfObu, missing.leb());
}

test "v2 parameter spans several coded frames and cannot be overwritten halfway" {
    const a = std.testing.allocator;
    var definition: Cursor = .{ .data = &.{ 1, 8, 128, 0, 0 } };
    var p = try Parameter.parse(a, &definition, 0);
    defer p.deinit(a);
    var block: Cursor = .{ .data = &.{ 8, 8, 1, 248, 0, 0, 0 } };
    try p.block(a, &block, 8, 4);
    try std.testing.expectEqual(@as(f64, -8), (try p.at(0)).gain);
    p.begin(4);
    try std.testing.expectError(error.DuplicateIamfParameterBlock, p.block(a, &block, 8, 4));
    try std.testing.expectEqual(@as(f64, -4), (try p.at(0)).gain);
    p.begin(4);
    try std.testing.expectEqual(@as(f64, 0), (try p.at(0)).gain);
    p.reset();
    try std.testing.expectEqual(@as(f64, 0), (try p.at(0)).gain);
}
