const std = @import("std");

/// Single producer/single consumer. Storage is allocated once, never in render.
pub fn Ring(comptime T: type) type {
    return struct {
        const Self = @This();
        data: []T,
        read: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        write: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
        pub fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            if (capacity < 2 or !std.math.isPowerOfTwo(capacity)) return error.InvalidCapacity;
            return .{ .data = try allocator.alloc(T, capacity) };
        }
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.data);
        }
        pub fn available(self: *const Self) usize {
            const read = self.read.load(.acquire);
            return @min(self.data.len, self.write.load(.acquire) -% read);
        }
        pub fn push(self: *Self, input: []const T) usize {
            const write = self.write.load(.monotonic);
            const count = @min(input.len, self.data.len - (write -% self.read.load(.acquire)));
            if (count == 0) return 0;
            const offset = write & (self.data.len - 1);
            const first = @min(count, self.data.len - offset);
            @memcpy(self.data[offset..][0..first], input[0..first]);
            @memcpy(self.data[0 .. count - first], input[first..count]);
            self.write.store(write +% count, .release);
            return count;
        }
        pub const ReadBatch = struct {
            first: []const T,
            second: []const T,
            start: usize,

            pub fn len(self: ReadBatch) usize {
                return self.first.len + self.second.len;
            }

            pub fn at(self: ReadBatch, index: usize) T {
                return if (index < self.first.len) self.first[index] else self.second[index - self.first.len];
            }
        };

        /// Producer only. The consumer can advance read but cannot overwrite
        /// records. Borrow only until this producer pushes or resets again.
        pub fn peekForProducer(self: *const Self) ReadBatch {
            const read = self.read.load(.acquire);
            const write = self.write.load(.monotonic);
            const count = write -% read;
            const offset = read & (self.data.len - 1);
            const first = @min(count, self.data.len - offset);
            return .{ .first = self.data[offset..][0..first], .second = self.data[0 .. count - first], .start = read };
        }

        /// Consumer only. Do not issue another read/discard/reset until finishing the batch.
        /// Borrowed storage remains protected from the producer until finishRead.
        pub fn beginRead(self: *const Self, limit: usize) ReadBatch {
            const read = self.read.load(.monotonic);
            const count = if (limit == 0) 0 else @min(limit, self.write.load(.acquire) -% read);
            const offset = read & (self.data.len - 1);
            const first = @min(count, self.data.len - offset);
            return .{ .first = self.data[offset..][0..first], .second = self.data[0 .. count - first], .start = read };
        }

        /// Consumer only. The slices are invalid after this releases their storage.
        pub fn finishRead(self: *Self, batch: ReadBatch) void {
            const count = batch.len();
            if (count != 0) self.read.store(batch.start +% count, .release);
        }

        pub fn pop(self: *Self, output: []T) usize {
            const batch = self.beginRead(output.len);
            @memcpy(output[0..batch.first.len], batch.first);
            @memcpy(output[batch.first.len..][0..batch.second.len], batch.second);
            self.finishRead(batch);
            return batch.len();
        }
        pub fn discard(self: *Self, limit: usize) usize {
            const read = self.read.load(.monotonic);
            const count = @min(limit, self.write.load(.acquire) -% read);
            self.read.store(read +% count, .release);
            return count;
        }
        /// Only when both producer and consumer are stopped.
        pub fn reset(self: *Self) void {
            self.read.store(0, .monotonic);
            self.write.store(0, .monotonic);
        }
    };
}

test "ring wraps and never overwrites unread PCM" {
    var ring = try Ring(f32).init(std.testing.allocator, 4);
    defer ring.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), ring.push(&.{ 1, 2, 3, 4, 5 }));
    var out: [3]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 3), ring.pop(&out));
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 3 }, &out);
    try std.testing.expectEqual(@as(usize, 2), ring.push(&.{ 5, 6 }));
    try std.testing.expectEqual(@as(usize, 3), ring.pop(&out));
    try std.testing.expectEqualSlices(f32, &.{ 4, 5, 6 }, &out);
}

test "read batch borrows both sides of a wrap until the consumer releases them" {
    var ring = try Ring(u32).init(std.testing.allocator, 4);
    defer ring.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), ring.push(&.{ 10, 11, 12 }));
    try std.testing.expectEqual(@as(usize, 3), ring.discard(3));
    try std.testing.expectEqual(@as(usize, 4), ring.push(&.{ 20, 21, 22, 23 }));

    const batch = ring.beginRead(3);
    try std.testing.expectEqualSlices(u32, &.{20}, batch.first);
    try std.testing.expectEqualSlices(u32, &.{ 21, 22 }, batch.second);
    try std.testing.expectEqual(@as(usize, 0), ring.push(&.{24}));
    try std.testing.expectEqual(@as(u32, 22), batch.at(2));
    ring.finishRead(batch);

    try std.testing.expectEqual(@as(usize, 1), ring.push(&.{24}));
    var tail: [2]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), ring.pop(&tail));
    try std.testing.expectEqualSlices(u32, &.{ 23, 24 }, &tail);
    ring.finishRead(ring.beginRead(128));
    try std.testing.expectEqual(@as(usize, 0), ring.available());
}
