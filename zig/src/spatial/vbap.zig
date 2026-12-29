const std = @import("std");
const objects = @import("objects.zig");
const formats = @import("../graph/format.zig");
const Direction = objects.Direction;
const max_channels = formats.max_channels;
const epsilon: f32 = 1e-5;

pub const Calibration = struct {
    /// Measured speaker positions, in the public object coordinate system.
    /// Use null for the standard nominal directions; LFE has no direction.
    direction: ?Direction = null,
    trim: f32 = 1,
};

const Point = struct {
    channel: usize,
    direction: Direction,
    azimuth: f32,
};

const Basis = struct {
    count: u8,
    channels: [3]usize,
    inverse: [3]Direction,

    fn pair(a: Point, b: Point) ?Basis {
        const x = a.direction;
        const y = b.direction;
        const det = x[0] * y[1] - x[1] * y[0];
        // A gap of 180 degrees (or a larger gap around the back of a stereo
        // pair) cannot have a positive solve in the intended sector.
        if (det >= -epsilon) return null;
        return .{
            .count = 2,
            .channels = .{ a.channel, b.channel, 0 },
            .inverse = .{
                .{ y[1] / det, -y[0] / det, 0 },
                .{ -x[1] / det, x[0] / det, 0 },
                @splat(0),
            },
        };
    }

    fn triplet(a: Point, b: Point, c: Point) ?Basis {
        const x = a.direction;
        const y = b.direction;
        const z = c.direction;
        const det = objects.dot(x, objects.cross(y, z));
        if (@abs(det) <= epsilon) return null;
        const inv: Direction = @splat(1 / det);
        return .{
            .count = 3,
            .channels = .{ a.channel, b.channel, c.channel },
            .inverse = .{ objects.cross(y, z) * inv, objects.cross(z, x) * inv, objects.cross(x, y) * inv },
        };
    }
};

pub const Renderer = struct {
    layout: formats.Layout,
    points: []Point,
    bases: []Basis,
    trim: [max_channels]f32 = @splat(1),

    /// Build the speaker bases on the control thread. Render uses no allocator.
    pub fn init(a: std.mem.Allocator, layout: formats.Layout, calibration: []const Calibration) !Renderer {
        if (!layout.valid() or (calibration.len != 0 and calibration.len != layout.channels()))
            return error.InvalidSpeakerLayout;
        var result: Renderer = .{ .layout = layout, .points = &.{}, .bases = &.{} };
        var points: std.ArrayList(Point) = .empty;
        defer points.deinit(a);
        for (layout.speakers(), 0..) |speaker, i| {
            const cal: Calibration = if (calibration.len == 0) .{} else calibration[i];
            if (!std.math.isFinite(cal.trim) or cal.trim < 0) return error.InvalidCalibration;
            result.trim[i] = cal.trim;
            if (speaker == .lfe or speaker == .lfe2) continue;
            const declared = cal.direction orelse nominalIn(&layout, speaker) orelse return error.MissingSpeakerGeometry;
            const norm2 = objects.dot(declared, declared);
            if (!std.math.isFinite(norm2) or norm2 <= epsilon) return error.InvalidCalibration;
            const direction = objects.normalize(declared);
            for (points.items) |point| {
                if (objects.dot(direction, point.direction) > 1 - epsilon) return error.DuplicateSpeakerPosition;
            }
            try points.append(a, .{
                .channel = i,
                .direction = direction,
                .azimuth = std.math.atan2(-direction[1], direction[0]),
            });
        }
        if (points.items.len == 0) return error.MissingDirectionalSpeaker;
        std.mem.sort(Point, points.items, {}, struct {
            fn lessThan(_: void, a_point: Point, b_point: Point) bool {
                return a_point.azimuth < b_point.azimuth;
            }
        }.lessThan);
        var bases: std.ArrayList(Basis) = .empty;
        defer bases.deinit(a);

        // Positive faces of the convex hull enclose only sectors covered by
        // this layout. Lower/bottom-only directions fall back to nearest.
        // A coplanar face is triangulated once (fan in its plane).
        try spatialFaces(a, points.items, &bases);
        const start_2d = bases.items.len;
        var first_horizontal: ?Point = null;
        var last_horizontal: ?Point = null;
        for (points.items) |point| {
            if (@abs(point.direction[2]) > epsilon) continue;
            if (first_horizontal == null) first_horizontal = point;
            if (last_horizontal) |previous| {
                if (Basis.pair(previous, point)) |basis| try bases.append(a, basis);
            }
            last_horizontal = point;
        }
        if (first_horizontal) |first| {
            if (Basis.pair(last_horizontal.?, first)) |basis| try bases.append(a, basis);
        }
        if (start_2d == bases.items.len and bases.items.len == 0 and points.items.len > 1) {
            return error.UnsupportedSpeakerGeometry;
        }

        result.bases = try bases.toOwnedSlice(a);
        errdefer a.free(result.bases);
        result.points = try points.toOwnedSlice(a);
        return result;
    }

    pub fn deinit(self: *Renderer, a: std.mem.Allocator) void {
        a.free(self.points);
        a.free(self.bases);
    }

    /// Bed routes by exact speaker identity; a bad route must be explicitly
    /// converted upstream, never silently discarded or sent to LFE.
    pub fn bedRoutes(self: *const Renderer, bed: formats.Layout) ![max_channels]usize {
        if (!bed.valid()) return error.InvalidBed;
        var routes: [max_channels]usize = @splat(0);
        for (bed.speakers(), 0..) |speaker, i| {
            routes[i] = std.mem.indexOfScalar(formats.Speaker, self.layout.speakers(), speaker) orelse return error.UnsupportedBedLayout;
        }
        return routes;
    }

    pub fn render(self: *const Renderer, scene: objects.Block, bed_routes: *const [max_channels]usize, out: []f32) void {
        const channels = self.layout.channels();
        std.debug.assert(out.len == scene.frames * channels);
        @memset(out, 0);
        if (scene.bed) |*bed| {
            const bed_channels = bed.layout.channels();
            for (0..scene.frames) |i| {
                const dst = out[i * channels ..][0..channels];
                const src = bed.interleaved[i * bed_channels ..][0..bed_channels];
                for (src, bed_routes[0..bed_channels]) |sample, output| dst[output] += sample;
            }
        }
        // Each plane has independent authored identity and sample-clock
        // metadata. No per-block assignment, global scene state or crosstalk.
        for (scene.planes) |plane| {
            var cursor: objects.Cursor = .{};
            for (plane.samples, 0..) |sample, i| {
                const key = cursor.at(plane.keys, scene.first_frame + i);
                const dst = out[i * channels ..][0..channels];
                var drive: [max_channels]f32 = undefined;
                self.gains(key.position, key.size, drive[0..channels]);
                for (dst, drive[0..channels]) |*output, gain| output.* += sample * key.gain * gain;
            }
        }
        for (0..scene.frames) |i| {
            for (out[i * channels ..][0..channels], self.trim[0..channels]) |*sample, trim| sample.* *= trim;
        }
    }

    pub fn gains(self: *const Renderer, position: Direction, size: f32, out: []f32) void {
        @memset(out, 0);
        const direction = objects.normalize(position);
        const try_horizontal = @abs(direction[2]) <= epsilon;
        const horizontal = objects.normalize(.{ direction[0], direction[1], 0 });
        var matched = false;
        // Exactly horizontal signals on hybrid arrays should stay on the bed;
        // otherwise prefer the full positive 3-D hull, then horizontal projection.
        for ([_]u8{ if (try_horizontal) 2 else 3, if (try_horizontal) 3 else 2 }) |count| {
            for (self.bases) |basis| {
                if (basis.count != count) continue;
                const target = if (count == 2) horizontal else direction;
                const values = [3]f32{ objects.dot(basis.inverse[0], target), objects.dot(basis.inverse[1], target), objects.dot(basis.inverse[2], target) };
                if (@min(values[0], values[1], values[2]) < -epsilon) continue;
                for (basis.channels[0..count], values[0..count]) |channel, value| out[channel] = @max(0, value);
                matched = true;
                break;
            }
            if (matched) break;
        }
        if (!matched and self.layout == .stereo) {
            // Stereo has no rear arc. Use a symmetric, continuous fallback
            // that meets the front bases at their +/-30 degree boundaries.
            const l = std.math.clamp(horizontal[1] * 2, -1, 1);
            out[0] = @sqrt((1 + l) * 0.5);
            out[1] = @sqrt((1 - l) * 0.5);
            matched = true;
        }
        if (!matched) {
            var nearest = self.points[0];
            var score = objects.dot(direction, nearest.direction);
            for (self.points[1..]) |point| {
                const similarity = objects.dot(direction, point.direction);
                if (similarity > score) {
                    score = similarity;
                    nearest = point;
                }
            }
            out[nearest.channel] = 1;
        }
        var power: f32 = 0;
        for (out) |gain| power += gain * gain;
        const normal = 1 / @sqrt(power);
        const diffuse = size / @sqrt(@as(f32, @floatFromInt(self.points.len)));
        power = 0;
        for (self.points) |point| {
            const gain = &out[point.channel];
            gain.* = (1 - size) * gain.* * normal + diffuse;
            power += gain.* * gain.*;
        }
        const normalized = 1 / @sqrt(power);
        for (out) |*gain| gain.* *= normalized;
    }
};

fn spatialFaces(a: std.mem.Allocator, speakers: []const Point, bases: *std.ArrayList(Basis)) !void {
    var prior: std.ArrayList(u32) = .empty;
    defer prior.deinit(a);
    for (speakers, 0..) |x, i| {
        for (speakers[i + 1 ..], i + 1..) |y, j| {
            for (speakers[j + 1 ..]) |z| {
                var normal = objects.cross(y.direction - x.direction, z.direction - x.direction);
                if (objects.dot(normal, normal) <= epsilon) continue;
                normal = objects.normalize(normal);
                if (objects.dot(normal, x.direction) < 0) normal = -normal;
                const offset = objects.dot(normal, x.direction);
                if (offset <= epsilon) continue;
                var face: u32 = 0;
                var members: [max_channels]Point = undefined;
                var average: Direction = @splat(0);
                var count: usize = 0;
                for (speakers, 0..) |point, index| {
                    const elevation = objects.dot(normal, point.direction) - offset;
                    if (elevation > epsilon) break;
                    if (@abs(elevation) > epsilon) continue;
                    face |= @as(u32, 1) << @as(u5, @intCast(index));
                    members[count] = point;
                    average += point.direction;
                    count += 1;
                } else {
                    if (std.mem.indexOfScalar(u32, prior.items, face) != null) continue;
                    try prior.append(a, face);
                    const center = average / @as(Direction, @splat(@as(f32, @floatFromInt(count))));
                    const axis_x = objects.normalize(members[0].direction - center);
                    const axis_y = objects.cross(normal, axis_x);
                    for (members[0..count]) |*point| {
                        const planar = point.direction - center;
                        point.azimuth = std.math.atan2(objects.dot(planar, axis_y), objects.dot(planar, axis_x));
                    }
                    std.mem.sort(Point, members[0..count], {}, struct {
                        fn lessThan(_: void, first: Point, second: Point) bool {
                            return first.azimuth < second.azimuth;
                        }
                    }.lessThan);
                    for (1..count - 1) |k| {
                        if (Basis.triplet(members[0], members[k], members[k + 1])) |basis| try bases.append(a, basis);
                    }
                }
            }
        }
    }
}

pub fn nominalIn(layout: *const formats.Layout, speaker: formats.Speaker) ?Direction {
    // 5.1 nominal side surrounds are at +/-110 degrees; the 7.1 side
    // positions are at +/-90 degrees alongside separate rear speakers.
    const channels = layout.speakers();
    const has = struct {
        fn role(set: []const formats.Speaker, wanted: formats.Speaker) bool {
            return std.mem.indexOfScalar(formats.Speaker, set, wanted) != null;
        }
    }.role;
    // Height, LFE presence and channel order do not change the horizontal ring.
    // A single symmetric surround pair occupies the 5.x surround positions.
    const single_surround = has(channels, .side_left) and has(channels, .side_right) and
        !has(channels, .back_left) and !has(channels, .back_right) and !has(channels, .back_center);
    const surround: f32 = if (single_surround) 110 else 90;
    return fromAngles(speaker, surround);
}

pub fn nominal(speaker: formats.Speaker) ?Direction {
    return fromAngles(speaker, 90);
}

fn fromAngles(speaker: formats.Speaker, surround: f32) ?Direction {
    const angles: [2]f32 = switch (speaker) {
        .mono, .front_center => .{ 0, 0 },
        .front_left => .{ -30, 0 },
        .front_right => .{ 30, 0 },
        .side_left => .{ -surround, 0 },
        .side_right => .{ surround, 0 },
        .back_left => .{ -145, 0 },
        .back_right => .{ 145, 0 },
        .back_center => .{ 180, 0 },
        .top_front_left => .{ -45, 45 },
        .top_front_right => .{ 45, 45 },
        .top_front_center => .{ 0, 45 },
        .top_back_left => .{ -135, 45 },
        .top_back_right => .{ 135, 45 },
        .top_back_center => .{ 180, 45 },
        .top_center => .{ 0, 90 },
        .top_side_left => .{ -90, 45 },
        .top_side_right => .{ 90, 45 },
        .front_left_of_center => .{ -15, 0 },
        .front_right_of_center => .{ 15, 0 },
        .bottom_front_left => .{ -45, -30 },
        .bottom_front_right => .{ 45, -30 },
        .bottom_front_center => .{ 0, -30 },
        .wide_left => .{ -60, 0 },
        .wide_right => .{ 60, 0 },
        else => return null,
    };
    const azimuth = angles[0] * std.math.pi / 180;
    const elevation = angles[1] * std.math.pi / 180;
    return .{ @cos(azimuth) * @cos(elevation), -@sin(azimuth) * @cos(elevation), @sin(elevation) };
}

test "stereo speaker VBAP renders a centered object at equal power" {
    const a = std.testing.allocator;
    var renderer = try Renderer.init(a, .stereo, &.{});
    defer renderer.deinit(a);
    var output: [2]f32 = undefined;
    renderer.gains(.{ 1, 0, 0 }, 0, &output);
    for (output) |sample| try std.testing.expectApproxEqAbs(1 / @sqrt(@as(f32, 2)), sample, 0.00001);
}

test "immersive speaker VBAP hits elevation and never routes objects to LFE" {
    const a = std.testing.allocator;
    var renderer = try Renderer.init(a, .seven_one_four, &.{});
    defer renderer.deinit(a);
    var out: [12]f32 = undefined;
    renderer.gains(nominal(.top_front_left).?, 0, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 1), out[8], 0.00001);
    try std.testing.expectEqual(@as(f32, 0), out[3]);
    renderer.gains(.{ 0, 0, 1 }, 0.5, &out);
    var power: f32 = 0;
    for (out) |gain| power += gain * gain;
    try std.testing.expectApproxEqAbs(@as(f32, 1), power, 0.00001);
    try std.testing.expectEqual(@as(f32, 0), out[3]);
}

test "object timeline spans blocks exactly while an LFE bed follows its explicit layout" {
    const a = std.testing.allocator;
    var renderer = try Renderer.init(a, .five_one, &.{});
    defer renderer.deinit(a);
    const keyframes: []const objects.Keyframe = &.{
        .{ .frame = 10, .position = nominal(.front_left).?, .gain = 0.5 },
        .{ .frame = 13, .position = nominal(.front_right).?, .gain = 1 },
    };
    const bass: formats.Layout = .{ .custom = try formats.SpeakerLayout.init(&.{.lfe}) };
    const routes = try renderer.bedRoutes(bass);
    const whole: objects.Block = .{
        .first_frame = 10,
        .frames = 4,
        .bed = .{ .layout = bass, .interleaved = &.{ 0.1, 0.2, 0.3, 0.4 } },
        .planes = &.{.{ .id = 12, .samples = &.{ 1, 1, 1, 1 }, .keys = keyframes }},
    };
    try whole.validate();
    var output: [24]f32 = undefined;
    renderer.render(whole, &routes, &output);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), output[0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), output[3 * 6 + 1], 0.00001);
    for (0..4) |i| try std.testing.expectEqual(whole.bed.?.interleaved[i], output[i * 6 + 3]);

    var tail: [12]f32 = undefined;
    renderer.render(.{
        .first_frame = 12,
        .frames = 2,
        .bed = .{ .layout = bass, .interleaved = &.{ 0.3, 0.4 } },
        .planes = &.{.{ .id = 12, .samples = &.{ 1, 1 }, .keys = keyframes }},
    }, &routes, &tail);
    try std.testing.expectEqualSlices(f32, output[12..], &tail);
}

test "custom speaker positions must be declared, not guessed from channel index" {
    const a = std.testing.allocator;
    const layout: formats.Layout = .{ .custom = try formats.SpeakerLayout.init(&.{ .custom(0), .custom(1) }) };
    try std.testing.expectError(error.MissingSpeakerGeometry, Renderer.init(a, layout, &.{}));
    var renderer = try Renderer.init(a, layout, &.{
        .{ .direction = .{ 1, 0.8, 0 } },
        .{ .direction = .{ 1, -0.8, 0 } },
    });
    defer renderer.deinit(a);
    var out: [2]f32 = undefined;
    renderer.gains(.{ 1, 0, 0 }, 0, &out);
    try std.testing.expectApproxEqAbs(out[0], out[1], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), out[0] * out[0] + out[1] * out[1], 0.00001);
}

test "stereo fallback is continuous and symmetric at the rear median plane" {
    const a = std.testing.allocator;
    var pan = try Renderer.init(a, .stereo, &.{});
    defer pan.deinit(a);
    var rear: [2]f32 = undefined;
    var left: [2]f32 = undefined;
    var right: [2]f32 = undefined;
    pan.gains(.{ -1, 0, 0 }, 0, &rear);
    pan.gains(.{ -1, 0.001, 0 }, 0, &left);
    pan.gains(.{ -1, -0.001, 0 }, 0, &right);
    try std.testing.expectApproxEqAbs(rear[0], rear[1], 0.000001);
    try std.testing.expectApproxEqAbs(left[0], right[1], 0.000001);
    try std.testing.expectApproxEqAbs(left[0], rear[0], 0.002);
}
