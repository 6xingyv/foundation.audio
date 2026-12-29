const std = @import("std");
const decoded = @import("block.zig");
const objects = @import("../spatial/objects.zig");
const hoa = @import("../spatial/ambisonics.zig");

/// Per-track single-producer/single-consumer transport. Ownership is copied
/// from a decoder loan into bounded storage allocated at initialization.
/// The render consumer borrows one slot until the final subspan is released.
pub const SceneQueue = struct {
    pub const Limits = struct {
        format: decoded.Format,
        sample_rate: u32,
        max_frames: usize,
        max_keys_per_object: usize = 64,
    };
    pub const Lease = struct {
        block: decoded.Block,
        generation: u64,
        owner: *const SceneQueue,
        ticket: usize,
    };
    const Slot = struct { block: decoded.Block, generation: u64 };
    const Shape = struct {
        lanes: usize,
        object_planes: usize = 0,
        hoa_planes: usize = 0,
    };
    limits: Limits,
    slots: []Slot,
    samples: []f32,
    object_planes: []objects.Plane,
    keys: []objects.Keyframe,
    hoa_planes: [][]const f32,
    samples_per_slot: usize,
    objects_per_slot: usize,
    keys_per_slot: usize,
    hoa_per_slot: usize,
    read: std.atomic.Value(usize) = .init(0),
    write: std.atomic.Value(usize) = .init(0),
    // Single consumer only, never read by producer.
    borrowed: bool = false,

    pub fn init(a: std.mem.Allocator, slots: usize, limits: Limits) !SceneQueue {
        if (slots == 0 or !std.math.isPowerOfTwo(slots)) return error.InvalidQueueCapacity;
        if (limits.max_frames == 0 or limits.sample_rate < 8_000 or limits.sample_rate > 384_000)
            return error.InvalidQueueLimits;
        const shape: Shape = switch (limits.format) {
            .pcm, .channel_bed => |layout| blk: {
                if (!layout.valid()) return error.InvalidQueueLimits;
                break :blk .{ .lanes = layout.channels() };
            },
            .objects => |fmt| blk: {
                const bed = if (fmt.bed_layout) |layout| bed: {
                    if (!layout.valid()) return error.InvalidQueueLimits;
                    break :bed layout.channels();
                } else 0;
                if ((fmt.maximum_objects == 0 and bed == 0) or
                    (fmt.maximum_objects != 0 and limits.max_keys_per_object == 0))
                    return error.InvalidQueueLimits;
                break :blk .{
                    .lanes = try std.math.add(usize, bed, fmt.maximum_objects),
                    .object_planes = fmt.maximum_objects,
                };
            },
            .ambisonics => |fmt| blk: {
                const n = try hoa.coefficientCount(fmt.order);
                break :blk .{ .lanes = n, .hoa_planes = n };
            },
        };
        const floats = try std.math.mul(usize, limits.max_frames, shape.lanes);
        const key_count = try std.math.mul(usize, limits.max_keys_per_object, shape.object_planes);
        const store = try a.alloc(Slot, slots);
        errdefer a.free(store);
        const samples = try a.alloc(f32, try std.math.mul(usize, slots, floats));
        errdefer a.free(samples);
        const planes = try a.alloc(objects.Plane, try std.math.mul(usize, slots, shape.object_planes));
        errdefer a.free(planes);
        const keys = try a.alloc(objects.Keyframe, try std.math.mul(usize, slots, key_count));
        errdefer a.free(keys);
        const signals = try a.alloc([]const f32, try std.math.mul(usize, slots, shape.hoa_planes));
        return .{
            .limits = limits,
            .slots = store,
            .samples = samples,
            .object_planes = planes,
            .keys = keys,
            .hoa_planes = signals,
            .samples_per_slot = floats,
            .objects_per_slot = shape.object_planes,
            .keys_per_slot = key_count,
            .hoa_per_slot = shape.hoa_planes,
        };
    }

    /// Both ends must be stopped and the consumer lease released.
    pub fn deinit(self: *SceneQueue, a: std.mem.Allocator) void {
        std.debug.assert(!self.borrowed);
        a.free(self.hoa_planes);
        a.free(self.keys);
        a.free(self.object_planes);
        a.free(self.samples);
        a.free(self.slots);
        self.* = undefined;
    }

    pub fn capacity(self: *const SceneQueue) usize {
        return self.slots.len;
    }

    /// Observational count, including any outstanding head lease.
    pub fn available(self: *const SceneQueue) usize {
        const read = self.read.load(.acquire);
        return @min(self.capacity(), self.write.load(.acquire) -% read);
    }

    /// Producer only. Check before decoding to avoid evicting decoder memory
    /// or replaying decode while awaiting ring capacity.
    pub fn canPush(self: *const SceneQueue) bool {
        return self.write.load(.monotonic) -% self.read.load(.acquire) < self.capacity();
    }

    pub fn tryPush(self: *SceneQueue, block: decoded.Block) !void {
        return self.tryPushTagged(0, block);
    }

    /// Producer only. Full, mismatched, oversize, and malformed blocks do
    /// not advance the queue. Generations identify discontinuous track/range
    /// changes without resetting the reader from another thread.
    pub fn tryPushTagged(self: *SceneQueue, generation: u64, block: decoded.Block) !void {
        const write = self.write.load(.monotonic);
        if (write -% self.read.load(.acquire) >= self.capacity()) return error.Full;
        if (block.sample_rate != self.limits.sample_rate) return error.MismatchedSampleRate;
        // Empty codec preroll/trim results must be handled upstream. Otherwise
        // a producer can keep the consumer draining slots without advancing.
        if (block.frames == 0) return error.InvalidDecodedBlock;
        if (block.frames > self.limits.max_frames) return error.CapacityExceeded;
        if (block.payload == .objects) {
            if (self.limits.format != .objects) return error.MismatchedDecodedFormat;
            if (block.payload.objects.planes.len > self.objects_per_slot) return error.CapacityExceeded;
            for (block.payload.objects.planes) |plane|
                if (plane.keys.len > self.limits.max_keys_per_object) return error.CapacityExceeded;
        }
        try block.validate(self.limits.format);
        const index = write & (self.capacity() - 1);
        var copy = block;
        copy.payload = self.copyPayload(index, block.payload);
        self.slots[index] = .{ .block = copy, .generation = generation };
        self.write.store(write +% 1, .release);
    }

    fn copyPayload(self: *SceneQueue, index: usize, payload: decoded.Payload) decoded.Payload {
        const slot_samples = self.samples[index * self.samples_per_slot ..][0..self.samples_per_slot];
        var dest = slot_samples;
        switch (payload) {
            .pcm => |input| return .{ .pcm = .{ .layout = input.layout, .interleaved = copyLane(&dest, input.interleaved) } },
            .objects => |scene| {
                const planes = self.object_planes[index * self.objects_per_slot ..][0..scene.planes.len];
                const keys = self.keys[index * self.keys_per_slot ..][0..self.keys_per_slot];
                const bed: ?objects.Bed = if (scene.bed) |input|
                    .{ .layout = input.layout, .interleaved = copyLane(&dest, input.interleaved) }
                else
                    null;
                for (scene.planes, planes, 0..) |source, *target, lane| {
                    const key_copy = keys[lane * self.limits.max_keys_per_object ..][0..source.keys.len];
                    @memcpy(key_copy, source.keys);
                    target.* = .{ .id = source.id, .samples = copyLane(&dest, source.samples), .keys = key_copy };
                }
                return .{ .objects = .{ .first_frame = scene.first_frame, .frames = scene.frames, .bed = bed, .planes = planes } };
            },
            .ambisonics => |signal| {
                const planes = self.hoa_planes[index * self.hoa_per_slot ..][0..signal.planes.len];
                for (signal.planes, planes) |source, *target| target.* = copyLane(&dest, source);
                return .{ .ambisonics = .{ .format = signal.format, .planes = planes } };
            },
        }
    }

    fn copyLane(dest: *[]f32, samples: []const f32) []const f32 {
        const lane = dest.*[0..samples.len];
        @memcpy(lane, samples);
        dest.* = dest.*[samples.len..];
        return lane;
    }

    /// Consumer only. A second acquire before release returns null. All
    /// borrowed slices expire at release.
    pub fn acquire(self: *SceneQueue) ?Lease {
        if (self.borrowed) return null;
        const read = self.read.load(.monotonic);
        if (self.write.load(.acquire) == read) return null;
        const slot = &self.slots[read & (self.capacity() - 1)];
        self.borrowed = true;
        return .{ .block = slot.block, .generation = slot.generation, .owner = self, .ticket = read };
    }

    /// Consumer only. A stale or foreign lease does not release the head.
    pub fn release(self: *SceneQueue, lease: Lease) void {
        if (!self.borrowed or lease.owner != self or lease.ticket != self.read.load(.monotonic)) return;
        self.borrowed = false;
        self.read.store(lease.ticket +% 1, .release);
    }

    /// Both threads must be quiescent. Refuse to recycle live slices even
    /// with runtime safety disabled. Concurrent seeks use generation tags.
    pub fn reset(self: *SceneQueue) error{OutstandingLease}!void {
        if (self.borrowed) return error.OutstandingLease;
        self.read.store(self.write.load(.monotonic), .monotonic);
    }
};

const testing = std.testing;

test "PCM leases survive producer reuse and full queue, and wrap transitions exactly" {
    var q = try SceneQueue.init(testing.allocator, 2, .{ .format = .{ .pcm = .stereo }, .sample_rate = 48_000, .max_frames = 8192 });
    defer q.deinit(testing.allocator);
    // Force native-width counter wrap as well as physical ring wrap.
    q.read.store(std.math.maxInt(usize) - 1, .monotonic);
    q.write.store(std.math.maxInt(usize) - 1, .monotonic);
    var samples = [_]f32{ 1, 2, 3, 4 };
    var block: decoded.Block = .{
        .sample_rate = 48_000,
        .first_media_frame = 9,
        .frames = 2,
        .payload = .{ .pcm = .{ .layout = .stereo, .interleaved = &samples } },
    };
    try q.tryPushTagged(11, block);
    samples[0] = 10;
    block.first_media_frame = 11;
    try q.tryPushTagged(11, block);
    const head = q.acquire().?;
    block.first_media_frame = 2000;
    block.discontinuity = true;
    try testing.expectError(error.Full, q.tryPushTagged(12, block));
    try testing.expectEqual(@as(usize, 2), q.available());
    try testing.expect(!q.canPush());
    try testing.expect(q.acquire() == null);
    try testing.expectEqual(@as(u64, 9), head.block.first_media_frame);
    try testing.expectEqualSlices(f32, &.{ 1, 2, 3, 4 }, head.block.payload.pcm.interleaved);
    q.release(head);
    try testing.expect(q.canPush());
    try q.tryPushTagged(12, block);
    const next = q.acquire().?;
    q.release(head);
    try testing.expectEqual(@as(usize, 2), q.available());
    try testing.expectEqual(@as(u64, 11), next.generation);
    try testing.expectEqual(@as(f32, 10), next.block.payload.pcm.interleaved[0]);
    q.release(next);
    const after_seek = q.acquire().?;
    try testing.expect(after_seek.block.discontinuity);
    try testing.expectEqual(@as(u64, 12), after_seek.generation);
    try testing.expectEqual(@as(u64, 2000), after_seek.block.first_media_frame);
    q.release(after_seek);
    try testing.expect(q.acquire() == null);
}

test "object metadata, bed and planes survive decoder overwrite with stable repeated IDs" {
    var q = try SceneQueue.init(testing.allocator, 2, .{
        .format = .{ .objects = .{ .bed_layout = .stereo, .maximum_objects = 2 } },
        .sample_rate = 48_000,
        .max_frames = 8,
        .max_keys_per_object = 2,
    });
    defer q.deinit(testing.allocator);
    var bed = [_]f32{ 0.1, 0.2, 0.3, 0.4 };
    var tone = [_]f32{ 1, 2 };
    var keys = [_]objects.Keyframe{
        .{ .frame = 90, .position = .{ 1, 0, 0 }, .gain = 0.2, .size = 0.3 },
        .{ .frame = 100, .position = .{ 0, 1, 0 }, .gain = 0.9, .size = 0.8 },
    };
    var planes = [_]objects.Plane{
        .{ .id = 501, .samples = &tone, .keys = &keys },
        .{ .id = 42, .samples = &.{ 3, 4 }, .keys = keys[0..1] },
    };
    var block: decoded.Block = .{
        .sample_rate = 48_000,
        .first_media_frame = 95,
        .frames = 2,
        .payload = .{ .objects = .{
            .first_frame = 95,
            .frames = 2,
            .bed = .{ .layout = .stereo, .interleaved = &bed },
            .planes = &planes,
        } },
    };
    try q.tryPush(block);
    bed[0] = 10;
    tone[0] = 20;
    keys[0].size = 0.9;
    std.mem.swap(objects.Plane, &planes[0], &planes[1]);
    block.payload.objects.first_frame = 97;
    block.first_media_frame = 97;
    try q.tryPush(block);
    const before = q.acquire().?;
    const scene = before.block.payload.objects;
    try testing.expectEqual(@as(f32, 0.1), scene.bed.?.interleaved[0]);
    try testing.expectEqual(@as(u32, 501), scene.planes[0].id);
    try testing.expectEqualSlices(f32, &.{ 1, 2 }, scene.planes[0].samples);
    try testing.expectEqual(@as(u64, 90), scene.planes[0].keys[0].frame);
    try testing.expectEqual(@as(f32, 0.2), scene.planes[0].keys[0].gain);
    try testing.expectEqual(@as(f32, 0.3), scene.planes[0].keys[0].size);
    q.release(before);
    const after = q.acquire().?;
    try testing.expectEqual(@as(u32, 42), after.block.payload.objects.planes[0].id);
    try testing.expectEqual(@as(u32, 501), after.block.payload.objects.planes[1].id);
    try testing.expectEqual(@as(f32, 20), after.block.payload.objects.planes[1].samples[0]);
    q.release(after);
    planes[0].id = 501;
    try testing.expectError(error.DuplicateObjectId, q.tryPush(block));
    try testing.expectEqual(@as(usize, 0), q.available());
}

test "HOA planar data and indirection are owned; invalid formats do not publish" {
    var q = try SceneQueue.init(testing.allocator, 1, .{ .format = .{ .ambisonics = .{ .order = 1 } }, .sample_rate = 44_100, .max_frames = 4 });
    defer q.deinit(testing.allocator);
    var data = [_][2]f32{ .{ 1, 2 }, .{ 3, 4 }, .{ 5, 6 }, .{ 7, 8 } };
    var planes = [_][]const f32{ &data[0], &data[1], &data[2], &data[3] };
    var block: decoded.Block = .{
        .sample_rate = 48_000,
        .first_media_frame = 100,
        .frames = 2,
        .payload = .{ .ambisonics = .{ .format = .{ .order = 1 }, .planes = &planes } },
    };
    try testing.expectError(error.MismatchedSampleRate, q.tryPush(block));
    block.sample_rate = 44_100;
    block.frames = 5;
    try testing.expectError(error.CapacityExceeded, q.tryPush(block));
    block.frames = 2;
    block.payload.ambisonics.format.order = 0;
    try testing.expectError(error.MismatchedDecodedFormat, q.tryPush(block));
    block.payload.ambisonics.format.order = 1;
    try testing.expect(q.canPush());
    try q.tryPush(block);
    data[1][0] = 22;
    planes[3] = &.{ 0, 0 };
    const lease = q.acquire().?;
    try testing.expectEqual(@as(u64, 100), lease.block.first_media_frame);
    try testing.expectEqualSlices(f32, &.{ 3, 4 }, lease.block.payload.ambisonics.planes[1]);
    try testing.expectEqualSlices(f32, &.{ 7, 8 }, lease.block.payload.ambisonics.planes[3]);
    q.release(lease);
}

test "metadata budget, checked arithmetic and quiescent reset" {
    try testing.expectError(error.InvalidQueueCapacity, SceneQueue.init(testing.allocator, 0, .{
        .format = .{ .pcm = .stereo },
        .sample_rate = 48_000,
        .max_frames = 1,
    }));
    try testing.expectError(error.Overflow, SceneQueue.init(testing.allocator, 2, .{
        .format = .{ .pcm = .stereo },
        .sample_rate = 48_000,
        .max_frames = std.math.maxInt(usize),
    }));
    var q = try SceneQueue.init(testing.allocator, 1, .{
        .format = .{ .objects = .{ .maximum_objects = 1 } },
        .sample_rate = 48_000,
        .max_frames = 1,
        .max_keys_per_object = 1,
    });
    defer q.deinit(testing.allocator);
    const keys = [_]objects.Keyframe{
        .{ .frame = 0, .position = .{ 1, 0, 0 } }, .{ .frame = 1, .position = .{ 0, 1, 0 } },
    };
    var plane: objects.Plane = .{ .id = 5, .samples = &.{1}, .keys = &keys };
    const block: decoded.Block = .{
        .sample_rate = 48_000,
        .first_media_frame = 0,
        .frames = 1,
        .payload = .{ .objects = .{ .first_frame = 0, .frames = 1, .planes = (&plane)[0..1] } },
    };
    try testing.expectError(error.CapacityExceeded, q.tryPush(block));
    plane.keys = keys[0..1];
    try q.tryPush(block);
    try q.reset();
    try testing.expect(q.acquire() == null);
    try q.tryPush(block);
    const lease = q.acquire().?;
    q.release(lease);
}

test "foreign and stale lease copies cannot recycle a live slot across seek and reset" {
    const limits: SceneQueue.Limits = .{ .format = .{ .pcm = .mono }, .sample_rate = 48_000, .max_frames = 1 };
    var first = try SceneQueue.init(testing.allocator, 1, limits);
    defer first.deinit(testing.allocator);
    var second = try SceneQueue.init(testing.allocator, 1, limits);
    defer second.deinit(testing.allocator);
    var block: decoded.Block = .{
        .sample_rate = 48_000,
        .first_media_frame = 100,
        .frames = 1,
        .payload = .{ .pcm = .{ .layout = .mono, .interleaved = &.{1} } },
    };
    try first.tryPushTagged(1, block);
    try second.tryPushTagged(1, block);
    const before = first.acquire().?;
    const foreign = second.acquire().?;
    first.release(foreign);
    second.release(foreign);
    try testing.expectError(error.OutstandingLease, first.reset());
    block.first_media_frame = 7;
    block.discontinuity = true;
    block.payload.pcm.interleaved = &.{2};
    try testing.expectError(error.Full, first.tryPushTagged(2, block));
    try testing.expectEqual(@as(f32, 1), before.block.payload.pcm.interleaved[0]);
    first.release(before);
    try first.tryPushTagged(2, block);
    try first.reset();
    try first.tryPushTagged(3, block);
    const after = first.acquire().?;
    first.release(before);
    try testing.expect(!first.canPush());
    try testing.expectEqual(@as(u64, 3), after.generation);
    try testing.expectEqual(@as(u64, 7), after.block.first_media_frame);
    try testing.expectEqual(@as(f32, 2), after.block.payload.pcm.interleaved[0]);
    first.release(after);
    first.release(after);
    try testing.expectEqual(@as(usize, 0), first.available());
}

test "timeline overflow and empty codec output cannot advance the queue" {
    var q = try SceneQueue.init(testing.allocator, 1, .{ .format = .{ .pcm = .stereo }, .sample_rate = 48_000, .max_frames = 1 });
    defer q.deinit(testing.allocator);
    var block: decoded.Block = .{
        .sample_rate = 48_000,
        .first_media_frame = std.math.maxInt(u64),
        .frames = 1,
        .payload = .{ .pcm = .{ .layout = .stereo, .interleaved = &.{ 1, 2 } } },
    };
    try testing.expectError(error.Overflow, q.tryPush(block));
    block.frames = 0;
    block.payload.pcm.interleaved = &.{};
    try testing.expectError(error.InvalidDecodedBlock, q.tryPush(block));
    try testing.expect(q.canPush());
    try testing.expect(q.acquire() == null);
}

test "concurrent producer and render consumer see complete immutable slots" {
    const count = 4096;
    const Producer = struct {
        fn run(queue: *SceneQueue) void {
            var samples: [2]f32 = undefined;
            for (0..count) |i| {
                samples = .{ @floatFromInt(i), @floatFromInt(i + count) };
                const block: decoded.Block = .{
                    .sample_rate = 48_000,
                    .first_media_frame = i,
                    .frames = 1,
                    .discontinuity = i == count / 2,
                    .payload = .{ .pcm = .{ .layout = .stereo, .interleaved = &samples } },
                };
                while (true) {
                    queue.tryPushTagged(i / (count / 2), block) catch |err| {
                        if (err != error.Full) @panic("valid SPSC fixture block was rejected");
                        std.atomic.spinLoopHint();
                        continue;
                    };
                    break;
                }
                samples = .{ -1, -1 };
            }
        }
    };
    var queue = try SceneQueue.init(testing.allocator, 4, .{ .format = .{ .pcm = .stereo }, .sample_rate = 48_000, .max_frames = 1 });
    defer queue.deinit(testing.allocator);
    const producer = try std.Thread.spawn(.{}, Producer.run, .{&queue});
    defer producer.join();
    var i: usize = 0;
    var valid = true;
    while (i < count) {
        const lease = queue.acquire() orelse {
            std.atomic.spinLoopHint();
            continue;
        };
        const samples = lease.block.payload.pcm.interleaved;
        valid = valid and lease.block.first_media_frame == i and lease.generation == i / (count / 2) and
            lease.block.discontinuity == (i == count / 2) and samples.len == 2 and
            samples[0] == @as(f32, @floatFromInt(i)) and samples[1] == @as(f32, @floatFromInt(i + count));
        queue.release(lease);
        i += 1;
    }
    try testing.expect(valid);
}
