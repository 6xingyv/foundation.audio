const std = @import("std");
const Slot = @import("buffer.zig").Slot;

pub const Pool = struct {
    busy_through: []usize,
    count: usize = 0,

    pub fn claim(self: *Pool, first: usize, last: usize) usize {
        const slot = for (self.busy_through[0..self.count], 0..) |busy, i| {
            if (busy < first) break i;
        } else slot: {
            defer self.count += 1;
            break :slot self.count;
        };
        self.busy_through[slot] = last;
        return slot;
    }

    pub fn allocate(self: Pool, a: std.mem.Allocator, stride: usize) !struct {
        memory: []@Vector(2, f32),
        slots: []Slot,
    } {
        const memory = try a.alloc(@Vector(2, f32), try std.math.mul(usize, self.count, stride));
        const slots = try a.alloc(Slot, self.count);
        for (slots, 0..) |*slot, i| slot.* = .{ .storage = @ptrCast(memory[i * stride ..][0..stride]) };
        return .{ .memory = memory, .slots = slots };
    }
};
