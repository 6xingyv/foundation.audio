const std = @import("std");
const hrtf = @import("hrtf.zig");
const reflections = @import("early_reflections.zig");
const Quaternion = @import("head_pose.zig").Quaternion;
const Stereo = @import("../graph/format.zig").Stereo;

/// Dense direct HRTF / object-size decorrelator. All early energy goes through
/// precisely the same world-space renderer as the legacy-rate and HOA paths.
pub const Room = struct {
    bank: hrtf.Bank,
    early: reflections.EarlyReflectionRenderer,
    spread: [1024]Stereo = @splat(.{ 0, 0 }),
    cursor: usize = 0,
    singleton: reflections.Source = .{},

    pub fn create(a: std.mem.Allocator) !*Room {
        const self = try a.create(Room);
        errdefer a.destroy(self);
        const bank = try hrtf.Bank.objectGrid(a);
        self.bank = bank;
        errdefer self.bank.deinit(a);
        self.early = try reflections.EarlyReflectionRenderer.init(a, &self.bank, 128);
        self.reset();
        return self;
    }
    pub fn destroy(self: *Room, a: std.mem.Allocator) void {
        self.early.deinit(a);
        self.bank.deinit(a);
        a.destroy(self);
    }
    pub fn reset(self: *Room) void {
        self.early.reset();
        self.singleton = .{};
        self.cursor = 0;
        @memset(&self.spread, .{ 0, 0 });
    }
    // Convenience for a standalone single-emitter room. Multi-emitter
    // rendering always supplies its own per-stable-source cache.
    pub fn emit(self: *Room, d: hrtf.Direction, signal: []const f32, offset: usize) void {
        self.early.emit(&self.singleton, .{ d.x, d.y, d.z }, signal, offset);
    }
    // Sparse decorrelator per object, replacing the shared head-locked pair.
    // Distinct delays and signs, equal expected power at the two ears.
    pub fn diffuse(self: *Room, id: u32, x: f32, offset: usize) void {
        if (x == 0) return;
        var rng = (id +% 1) *% 0x9e3779b9;
        for (0..12) |i| {
            rng = rng *% 1664525 +% 1013904223;
            const t = self.cursor + offset + 48 + i * 32 + (rng >> 27);
            const y = if (rng & 0x10000 == 0) x * 0.18 else -x * 0.18;
            const side = (rng >> 18) & 31;
            self.spread[(t + side) & 1023][0] += y;
            self.spread[(t + 31 - side) & 1023][1] += y;
        }
    }

    pub fn receivePosed(self: *Room, q: Quaternion, output: []Stereo) void {
        self.early.receive(q, output);
        for (output) |*frame| {
            const x = &self.spread[self.cursor];
            frame[0] += x[0];
            frame[1] += x[1];
            x.* = .{ 0, 0 };
            self.cursor = (self.cursor + 1) & 1023;
        }
    }
    pub fn receive(self: *Room, output: []Stereo) void {
        self.receivePosed(.identity, output);
    }
};

test "object room places an off-axis return in both ears and resets both wet sends" {
    const a = std.testing.allocator;
    const r = try Room.create(a);
    defer r.destroy(a);
    try std.testing.expectEqual(@as(usize, 6018), r.bank.directionCount());
    r.emit(.{ .x = 1, .y = 0.5, .z = 0 }, &.{1}, 0);
    var energy: [2]f32 = .{ 0, 0 };
    var side: f32 = 0;
    for (0..28) |block| {
        var out: [128]Stereo = @splat(.{ 0, 0 });
        r.receive(&out);
        for (out, 0..) |pair, i| {
            if (block * 128 + i > r.early.effectTailFrames())
                try std.testing.expectEqual(Stereo{ 0, 0 }, pair);
            try std.testing.expect(std.math.isFinite(pair[0]) and std.math.isFinite(pair[1]));
            energy[0] += pair[0] * pair[0];
            energy[1] += pair[1] * pair[1];
            side += (pair[0] - pair[1]) * (pair[0] - pair[1]);
        }
    }
    try std.testing.expect(energy[0] > 0.0000001 and energy[1] > 0.0000001 and side > 0.0000001);

    r.emit(.{ .x = 1, .y = 0.5, .z = 0 }, &.{1}, 0);
    r.diffuse(12, 1, 0);
    r.reset();
    var out: [4096]Stereo = @splat(.{ 0, 0 });
    for (0..32) |i| r.receive(out[i * 128 ..][0..128]);
    for (out) |pair| try std.testing.expectEqual(Stereo{ 0, 0 }, pair);
}
