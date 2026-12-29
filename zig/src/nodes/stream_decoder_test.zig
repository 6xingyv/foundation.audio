// Real encoded files delivered through the read_at ABI in small HTTP-like
// ranges. No network or physical device is required.
const std = @import("std");
const testing = std.testing;
const c = @import("decoder.zig").c;
const Worker = @import("stream_decoder.zig").Worker;
const Wake = @import("../wake.zig").Wake;
const Queue = @import("../decode/scene_queue.zig").SceneQueue;
const engine = @import("../engine.zig");
const Source = @import("../audio_source.zig").Source;
extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;

fn fixture(directory: [*:0]const u8, name: []const u8) ![]u8 {
    const path = try std.fs.path.join(testing.allocator, &.{ std.mem.span(getenv(directory) orelse return error.SkipZigTest), name });
    defer testing.allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
}

const Range = struct {
    bytes: []const u8,
    closed: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),

    fn source(self: *Range) Source {
        return .{ .context = self, .read_at = read, .get_size = size, .cancel = cancel, .close = close };
    }
    fn get(context: ?*anyopaque) *Range {
        return @ptrCast(@alignCast(context.?));
    }
    fn size(context: ?*anyopaque) callconv(.c) i64 {
        return @intCast(get(context).bytes.len);
    }
    fn read(context: ?*anyopaque, offset: i64, out: [*]u8, count: c_int) callconv(.c) c_int {
        const self = get(context);
        if (offset < 0 or count < 0 or self.cancelled.load(.acquire)) return -1;
        if (offset >= self.bytes.len) return 0;
        const from = self.bytes[@intCast(offset)..];
        const n = @min(from.len, @as(usize, @intCast(count)), 1024);
        @memcpy(out[0..n], from[0..n]);
        return @intCast(n);
    }
    fn cancel(context: ?*anyopaque) callconv(.c) void {
        get(context).cancelled.store(true, .release);
    }
    fn close(context: ?*anyopaque) callconv(.c) void {
        std.debug.assert(!get(context).closed.swap(true, .acq_rel));
    }
};

fn waitMetadata(player: *engine.Engine, deadline: u64) !void {
    // The metadata command synchronizes with the Engine control thread.
    while (true) {
        var request: engine.Request = .{ .kind = .metadata };
        try testing.expect(player.submit(&request));
        const data = request.bytes.?;
        defer testing.allocator.free(data);
        if (data.len != 0) {
            try testing.expect(data.len >= 8);
            try testing.expectEqual(@import("../metadata.zig").magic, std.mem.readInt(u32, data[0..4], .little));
            break;
        }
        if (c.fa_monotonic_ns() > deadline or player.source_failed.load(.acquire)) return error.NoRemoteMetadata;
        c.fa_sleep_ms(1);
    }
}

fn remoteScene(bytes: []const u8, codec: enum { hoa, truehd, joc }) !void {
    var sources = [_]Range{ .{ .bytes = bytes }, .{ .bytes = bytes } };
    const player = try engine.Engine.createWithRate(testing.allocator, true, 48000);
    defer player.destroy();
    if (codec == .joc) {
        const asset = try fixture("FA_JOC_CONFORMANCE_DIR", "etsi.bin");
        defer testing.allocator.free(asset);
        try testing.expect(player.prepareJocAsset(asset));
    }
    var previous: u64 = player.status().generation;
    for (&sources, 0..) |*source, i| {
        const seek_ms: u64 = if (i == 0) 0 else 13;
        const start_ms: u64 = if (i == 0) 500 else seek_ms;
        var play: engine.Request = .{ .kind = .play_source, .source = source.source(), .a = 1, .b = 1, .start_ms = start_ms, .seek_ms = seek_ms };
        try testing.expect(player.submit(&play));
        if (i != 0) try testing.expect(sources[0].closed.load(.acquire));
        const generation = player.status().generation;
        try testing.expect(generation > previous);
        previous = generation;

        const deadline = c.fa_monotonic_ns() + 3 * std.time.ns_per_s;
        try waitMetadata(player, deadline);
        const session = player.scene orelse return error.RemoteSceneDeclined;
        const lane = &session.primary.lane;
        while (lane.available() == 0) {
            if (c.fa_monotonic_ns() > deadline or lane.producer_finished.load(.acquire)) return error.NoRemoteSamples;
            c.fa_sleep_ms(1);
        }
        const lease = lane.lease.?;
        try testing.expectEqual(generation, lease.generation);
        try testing.expectEqual(seek_ms * 48, lease.block.first_media_frame);
        if (codec != .hoa) {
            const scene = lease.block.payload.objects;
            try testing.expectEqual(@as(usize, if (codec == .truehd) 15 else 1), scene.planes.len);
            try testing.expectEqual(@as(u32, 1), scene.planes[0].id);
            // JOC stores one static position per 1536-frame access unit in
            // this vector. A mid-unit seek must not retimestamp that key.
            const first_key = if (codec == .joc) lease.block.first_media_frame / 1536 * 1536 else lease.block.first_media_frame;
            try testing.expectEqual(first_key, scene.planes[0].keys[0].frame);
        } else try testing.expectEqual(@as(usize, 4), lease.block.payload.ambisonics.planes.len);

        var output: [256]f32 = undefined;
        player.render(&output);
        try testing.expectEqual(start_ms, player.status().position_ms);
        player.scheduleResume(c.fa_monotonic_ns());
        player.render(output[0..2]);
        const anchor = player.presentationClock() orelse return error.MissingRemoteAnchor;
        try testing.expectEqual(generation, anchor.generation);
        try testing.expectEqual(start_ms * 1000, anchor.media_time_us);
        // Require more than four short TrueHD access units so a lost producer
        // wake cannot pass simply because the initial queue was prefilled.
        while (player.status().position_ms < start_ms + 8) {
            if (c.fa_monotonic_ns() > deadline or player.source_failed.load(.acquire)) return error.RemoteClockStalled;
            player.render(&output);
            c.fa_sleep_ms(1);
        }
    }
    var stop: engine.Request = .{ .kind = .stop };
    try testing.expect(player.submit(&stop));
    try testing.expect(sources[1].closed.load(.acquire));
}

test "remote typed engine reopens IAMF HOA after seeking without losing its media anchor" {
    const bytes = try fixture("FA_IAMF_CONFORMANCE_DIR", "test_000038.iamf");
    defer testing.allocator.free(bytes);
    try remoteScene(bytes, .hoa);
}

test "remote typed engine reopens TrueHD objects with sample-aligned OAMD after seeking" {
    const bytes = try fixture("FA_TRUEHD_CONFORMANCE_DIR", "fba_atmos_obj.mlp");
    defer testing.allocator.free(bytes);
    try remoteScene(bytes, .truehd);
}

test "remote typed engine primes JOC before seeking and retains carrier object IDs" {
    const bytes = try fixture("FA_JOC_CONFORMANCE_DIR", "test1.ec3");
    defer testing.allocator.free(bytes);
    try remoteScene(bytes, .joc);
}

test "remote typed worker supports cancellation during admission, PCM decline, and failed scene copy" {
    const bytes = try fixture("FA_IAMF_CONFORMANCE_DIR", "test_000038.iamf");
    defer testing.allocator.free(bytes);
    var ready = try Wake.init();
    defer ready.deinit();
    for (0..4) |attempt| {
        var source: Range = .{ .bytes = bytes };
        var queue = try Queue.init(testing.allocator, 1, .{ .format = .{ .ambisonics = .{ .order = 1 } }, .sample_rate = 48000, .max_frames = if (attempt == 2) 1 else 8192 });
        defer queue.deinit(testing.allocator);
        var finished: std.atomic.Value(bool) = .init(false);
        const worker = try Worker.openSpatial(testing.allocator, source.source(), true, 48000, 0, null, 8192, &ready, null);
        defer worker.deinit();
        const deadline = c.fa_monotonic_ns() + 3 * std.time.ns_per_s;
        while (worker.sceneCandidate() == null) {
            if (worker.done.load(.acquire) or c.fa_monotonic_ns() > deadline) return error.NoSceneOffer;
            c.fa_sleep_ms(1);
        }
        try testing.expectEqual(@as(usize, 0), worker.pcm.available());
        if (attempt == 0) continue;
        if (attempt == 1) worker.beginScene(null, 0, null) else worker.beginScene(&queue, 12, &finished);
        while (!worker.done.load(.acquire) and worker.pcm.available() == 0 and queue.available() == 0) {
            if (c.fa_monotonic_ns() > deadline) return error.AdmissionTimeout;
            c.fa_sleep_ms(1);
        }
        if (attempt == 1) {
            try testing.expect(worker.pcm.available() > 0);
            try testing.expect(!worker.failed.load(.acquire));
        } else if (attempt == 2) {
            try testing.expect(finished.load(.acquire));
            try testing.expect(worker.failed.load(.acquire));
            try testing.expect(queue.acquire() == null);
        } else {
            const lease = queue.acquire() orelse return error.MissingQueuedScene;
            try testing.expectEqual(@as(u64, 12), lease.generation);
            queue.release(lease);
            // Omit a space notification: deinit must wake the producer.
        }
    }
}

test "remote typed crossfade joins a backpressured producer before retiring its loaned scene" {
    const bytes = try fixture("FA_IAMF_CONFORMANCE_DIR", "test_000038.iamf");
    defer testing.allocator.free(bytes);
    var first: Range = .{ .bytes = bytes };
    var second: Range = .{ .bytes = bytes };
    const player = try engine.Engine.createWithRate(testing.allocator, true, 48000);
    defer player.destroy();
    var fade: engine.Request = .{ .kind = .crossfade, .a = 30 };
    try testing.expect(player.submit(&fade));
    // Announce an early end so promotion happens while the actual 500 ms
    // bitstream still has unread packets and its producer is waiting for space.
    var play: engine.Request = .{ .kind = .play_source, .source = first.source(), .a = 1, .b = 1, .duration_ms = 110 };
    try testing.expect(player.submit(&play));
    const deadline = c.fa_monotonic_ns() + 3 * std.time.ns_per_s;
    try waitMetadata(player, deadline);
    const session = player.scene orelse return error.RemoteSceneDeclined;
    const initial = player.status().generation;
    var next: engine.Request = .{ .kind = .prepare_source, .source = second.source(), .a = 1, .duration_ms = 500, .transition_id = 42 };
    try testing.expect(player.submit(&next));
    while (true) {
        if (session.pending.load(.acquire)) |pending| {
            if (pending.queue.available() == pending.queue.capacity()) break;
        }
        if (c.fa_monotonic_ns() > deadline) return error.NoRemoteFollow;
        c.fa_sleep_ms(1);
    }
    player.scheduleResume(c.fa_monotonic_ns());
    var pcm: [512]f32 = undefined;
    while (true) {
        player.render(&pcm);
        const status = player.status();
        if (status.generation > initial and status.position_ms > 150 and first.closed.load(.acquire)) {
            try testing.expectEqual(initial + 1, status.generation);
            try testing.expectEqual(@as(u64, 42), player.presented_transition.load(.acquire));
            try testing.expectEqual(@as(u64, 500), status.duration_ms);
            break;
        }
        if (c.fa_monotonic_ns() > deadline or player.source_failed.load(.acquire)) return error.RemoteTransitionStalled;
        c.fa_sleep_ms(1);
    }
    try testing.expect(first.cancelled.load(.acquire));
    try testing.expect(!second.closed.load(.acquire));
}
