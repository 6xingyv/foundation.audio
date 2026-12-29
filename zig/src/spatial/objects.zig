const std = @import("std");
const formats = @import("../graph/format.zig");

/// Right-handed listener-relative coordinates: +X front, +Y left, +Z up (SOFA).
pub const Direction = @Vector(3, f32);

pub const Keyframe = struct {
    /// Absolute frame on the block's media clock, not a device timestamp.
    frame: u64,
    position: Direction,
    /// Normalized scene radius. Directions without positional metadata retain unity.
    room_radius: f32 = 1,
    gain: f32 = 1,
    /// 0 = point, 1 = fully diffuse, normalized over directional speakers.
    size: f32 = 0,
};

pub const Plane = struct {
    /// Identity is supplied by the authored scene, not assigned by the renderer.
    id: u32,
    samples: []const f32,
    /// Consecutive active blocks can repeat the previous/next keyframes; their
    /// timestamps preserve the same interpolation at a boundary.
    keys: []const Keyframe,
};

pub const Bed = struct {
    layout: formats.Layout,
    interleaved: []const f32,
};

pub const Block = struct {
    first_frame: u64,
    frames: usize,
    bed: ?Bed = null,
    planes: []const Plane,

    /// Validate on the producer/control path before publishing storage to RT.
    pub fn validate(self: Block) !void {
        _ = try std.math.add(u64, self.first_frame, self.frames);
        if (self.bed) |*bed| {
            if (!bed.layout.valid() or bed.interleaved.len != try std.math.mul(usize, self.frames, bed.layout.channels()))
                return error.InvalidBed;
        }
        for (self.planes, 0..) |plane, i| {
            if (plane.samples.len != self.frames or plane.keys.len == 0) return error.InvalidPlane;
            for (self.planes[0..i]) |previous| if (previous.id == plane.id) return error.DuplicateObjectId;
            for (plane.keys, 0..) |key, k| {
                if (k > 0 and key.frame <= plane.keys[k - 1].frame) return error.UnorderedMetadata;
                const norm2 = dot(key.position, key.position);
                if (!std.math.isFinite(norm2) or norm2 <= 1e-12 or
                    !std.math.isFinite(key.room_radius) or key.room_radius < 0 or
                    !std.math.isFinite(key.gain) or key.gain < 0 or
                    !std.math.isFinite(key.size) or key.size < 0 or key.size > 1)
                    return error.InvalidObjectMetadata;
            }
        }
    }
};

pub fn dot(a: Direction, b: Direction) f32 {
    return @reduce(.Add, a * b);
}

pub fn normalize(vector: Direction) Direction {
    const magnitude = @sqrt(dot(vector, vector));
    if (magnitude <= 1e-6) return .{ 1, 0, 0 };
    return vector / @as(Direction, @splat(magnitude));
}

pub fn cross(a: Direction, b: Direction) Direction {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

pub const Cursor = struct {
    index: usize = 0,

    /// Linear gain/size and normalized Cartesian motion (no azimuth wrap).
    /// Opposite positions go through a deterministic perpendicular direction.
    pub fn at(self: *Cursor, keys: []const Keyframe, frame: u64) Keyframe {
        while (self.index + 1 < keys.len and keys[self.index + 1].frame <= frame) self.index += 1;
        const a = keys[self.index];
        if (frame <= a.frame or self.index + 1 == keys.len) return a;
        const b = keys[self.index + 1];
        const t = @as(f32, @floatFromInt(frame - a.frame)) / @as(f32, @floatFromInt(b.frame - a.frame));
        const from = normalize(a.position);
        const to = normalize(b.position);
        const direction = if (dot(from, to) < -0.9999) direction: {
            const axis: Direction = if (@abs(from[2]) < 0.9) .{ 0, 0, 1 } else .{ 0, 1, 0 };
            const perpendicular = normalize(cross(axis, from));
            const angle = t * std.math.pi;
            break :direction from * @as(Direction, @splat(@cos(angle))) + perpendicular * @as(Direction, @splat(@sin(angle)));
        } else from + (to - from) * @as(Direction, @splat(t));
        return .{
            .frame = frame,
            .position = direction,
            .room_radius = a.room_radius + t * (b.room_radius - a.room_radius),
            .gain = a.gain + (b.gain - a.gain) * t,
            .size = a.size + (b.size - a.size) * t,
        };
    }
};
