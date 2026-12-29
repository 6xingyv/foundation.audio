//! Third-order ACN/SN3D (front, left, up). Only the reflection field is
//! order-limited. Direct object HRIRs remain independently interpolated.
const std = @import("std");
const hrtf = @import("hrtf.zig");
const Quaternion = @import("head_pose.zig").Quaternion;
pub const Field = @Vector(16, f32);
const Point = [3]f32;
const degree_weight: Field = .{ 1, 3, 3, 3, 5, 5, 5, 5, 5, 7, 7, 7, 7, 7, 7, 7 };

pub fn basis(p: Point) Field {
    const x, const y, const z = p;
    const x2 = x * x;
    const y2 = y * y;
    const z2 = z * z;
    return .{
        1,                          y,                                z,                               x,
        @sqrt(3.0) * x * y,         @sqrt(3.0) * y * z,               (3 * z2 - 1) / 2,                @sqrt(3.0) * z * x,
        @sqrt(3.0) * (x2 - y2) / 2, @sqrt(0.625) * y * (3 * x2 - y2), @sqrt(15.0) * x * y * z,         @sqrt(0.375) * y * (5 * z2 - 1),
        z * (5 * z2 - 3) / 2,       @sqrt(0.375) * x * (5 * z2 - 1),  @sqrt(15.0) * z * (x2 - y2) / 2, @sqrt(0.625) * x * (x2 - 3 * y2),
    };
}

const Node = struct { p: Point, weight: f32, world: Field };
fn quadrature() [26]Node {
    // Lebedev's 6 axes + 12 edge midpoints + 8 cube vertices.
    // Exact through degree 7, hence for all products of two order-3 SHs.
    var grid: [26]Node = undefined;
    var n: usize = 0;
    for (0..3) |i| for (0..3) |j| for (0..3) |k| {
        const v = Point{ @as(f32, @floatFromInt(i)) - 1, @as(f32, @floatFromInt(j)) - 1, @as(f32, @floatFromInt(k)) - 1 };
        const norm = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
        if (norm == 0) continue;
        const p = Point{ v[0] / @sqrt(norm), v[1] / @sqrt(norm), v[2] / @sqrt(norm) };
        grid[n] = .{ .p = p, .weight = if (norm == 1) 1.0 / 21.0 else if (norm == 2) 4.0 / 105.0 else 9.0 / 280.0, .world = basis(p) };
        n += 1;
    };
    return grid;
}
const nodes = quadrature();
const identity: [16]Field = blk: {
    var m: [16]Field = @splat(@splat(0));
    for (&m, 0..) |*row, k| row.*[k] = 1;
    break :blk m;
};
fn close(a: Quaternion, b: Quaternion) bool {
    // Handle the antipodal representation without multiplying near-unit
    // quaternions: a change below 0.001 degrees is inaudible here.
    const s: f32 = if (a.w * b.w + a.x * b.x + a.y * b.y + a.z * b.z < 0) -1 else 1;
    return @max(@abs(a.w - s * b.w), @abs(a.x - s * b.x), @abs(a.y - s * b.y), @abs(a.z - s * b.z)) < 0.000008;
}
const Rotation = struct {
    q: Quaternion = .identity,
    current: [16]Field = identity,
    target: [16]Field = identity,
    remaining: usize = 0,

    fn set(self: *Rotation, q: Quaternion) void {
        if (close(q, self.q)) return;
        self.q = q;
        var next: [16]Field = @splat(@splat(0));
        // Column j is the projected expansion of Y(q*u) against Y_j(u).
        // Degree weights invert the SN3D Gram matrix.
        for (nodes) |node| {
            const rotated = basis(q.rotate(node.p)) * @as(Field, @splat(node.weight));
            const weighted = node.world * degree_weight;
            inline for (&next, 0..) |*column, j| column.* += rotated * @as(Field, @splat(weighted[j]));
        }
        self.target = next;
        self.remaining = 32;
    }
    fn apply(self: *Rotation, v: Field) Field {
        var y: Field = @splat(0);
        if (self.remaining != 0) {
            const step: Field = @splat(1 / @as(f32, @floatFromInt(self.remaining)));
            inline for (&self.current, self.target, 0..) |*col, end, j| {
                col.* += (end - col.*) * step;
                y += col.* * @as(Field, @splat(v[j]));
            }
            self.remaining -= 1;
        } else if (close(self.q, .identity)) return v else inline for (self.current, 0..) |col, j| {
            y += col * @as(Field, @splat(v[j]));
        }
        return y;
    }
};

const Kernel = struct { l: Field = @splat(0), r: Field = @splat(0) };
pub const Decoder = struct {
    coeff: []Kernel,
    history: []Field,
    cursor: usize = 0,
    tail: usize = 0,
    rotation: Rotation = .{},

    pub fn init(a: std.mem.Allocator, bank: *const hrtf.Bank) !Decoder {
        const coeff = try a.alloc(Kernel, bank.taps);
        errdefer a.free(coeff);
        @memset(coeff, .{});
        const history = try a.alloc(Field, bank.taps);
        errdefer a.free(history);
        @memset(history, @splat(0));
        const temp = try a.alloc(hrtf.Stereo, bank.taps);
        defer a.free(temp);
        // Use a denser equal-area midpoint grid than the rotation cubature;
        // measured impulses are not third-order polynomials. This projection
        // and all bank/grid queries happen once on the control thread.
        const nz = 24;
        const na = 64;
        for (0..nz) |iz| {
            const z = 2 * (@as(f32, @floatFromInt(iz)) + 0.5) / nz - 1;
            const r = @sqrt(1 - z * z);
            for (0..na) |ia| {
                const theta = 2 * std.math.pi * (@as(f32, @floatFromInt(ia)) + 0.5) / na;
                const p = Point{ r * @cos(theta), r * @sin(theta), z };
                bank.filter(.{ .x = p[0], .y = p[1], .z = p[2] }, temp);
                const w = basis(p) * degree_weight * @as(Field, @splat(1.0 / @as(f32, nz * na)));
                for (coeff, temp) |*k, h| {
                    k.l += w * @as(Field, @splat(h[0]));
                    k.r += w * @as(Field, @splat(h[1]));
                }
            }
        }
        return .{ .coeff = coeff, .history = history };
    }
    pub fn deinit(self: *Decoder, a: std.mem.Allocator) void {
        a.free(self.history);
        a.free(self.coeff);
    }
    pub fn reset(self: *Decoder) void {
        @memset(self.history, @splat(0));
        self.cursor = 0;
        self.tail = 0;
        self.rotation = .{};
    }
    pub fn setPose(self: *Decoder, q: Quaternion) void {
        self.rotation.set(q);
    }
    pub fn add(self: *Decoder, field: Field, pair: *hrtf.Stereo) void {
        // Orientation is applied on arrival, before head-local convolution.
        const f = self.rotation.apply(field);
        if (@reduce(.Or, f != @as(Field, @splat(0)))) self.tail = self.coeff.len;
        if (self.tail == 0) return;
        self.tail -= 1;
        self.history[self.cursor] = f;
        var l: Field = @splat(0);
        var r: Field = @splat(0);
        var pos = self.cursor;
        for (self.coeff) |k| {
            const v = self.history[pos];
            l = @mulAdd(Field, v, k.l, l);
            r = @mulAdd(Field, v, k.r, r);
            pos = if (pos == 0) self.history.len - 1 else pos - 1;
        }
        self.cursor = if (self.cursor + 1 == self.history.len) 0 else self.cursor + 1;
        pair[0] += @reduce(.Add, l);
        pair[1] += @reduce(.Add, r);
    }
};
