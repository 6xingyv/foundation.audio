const std = @import("std");
const Slot = @import("buffer.zig").Slot;

pub const Pool = struct {
    const Range = struct { through: usize, channels: usize };

    ranges: []Range,
    count: usize = 0,

    pub fn claim(self: *Pool, first: usize, last: usize, channels: usize) usize {
        const slot = for (self.ranges[0..self.count], 0..) |range, i| {
            if (range.through < first) break i;
        } else slot: {
            defer self.count += 1;
            self.ranges[self.count] = .{ .through = last, .channels = channels };
            break :slot self.count;
        };
        self.ranges[slot].through = last;
        self.ranges[slot].channels = @max(self.ranges[slot].channels, channels);
        return slot;
    }

    pub fn init(a: std.mem.Allocator, capacity: usize) !Pool {
        return .{ .ranges = try a.alloc(Range, capacity) };
    }

    pub fn allocate(self: Pool, a: std.mem.Allocator, stride: usize) !struct {
        memory: []@Vector(2, f32),
        slots: []Slot,
    } {
        var capacity: usize = 0;
        for (self.ranges[0..self.count]) |range| {
            capacity = try std.math.add(usize, capacity, try vectorsFor(range.channels, stride));
        }
        const memory = try a.alloc(@Vector(2, f32), capacity);
        const slots = try a.alloc(Slot, self.count);
        var offset: usize = 0;
        for (slots, self.ranges[0..self.count]) |*slot, range| {
            const vectors = try vectorsFor(range.channels, stride);
            slot.* = .{ .storage = std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(memory[offset..][0..vectors])) };
            offset += vectors;
        }
        return .{ .memory = memory, .slots = slots };
    }

    fn vectorsFor(channels: usize, stride: usize) !usize {
        const samples = try std.math.mul(usize, channels, stride);
        return samples / 2 + samples % 2;
    }
};
