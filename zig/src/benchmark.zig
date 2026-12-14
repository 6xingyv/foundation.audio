const std = @import("std");
const g = @import("graph/graph.zig");
const PlaybackNodes = @import("nodes/playback.zig").PlaybackNodes;
const blocks = 10000;
const rate = 48000;

pub fn main(init: std.process.Init) !void {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buffer);
    var settings: std.atomic.Value(u32) = .init(0);
    var nodes = PlaybackNodes.init(&settings);
    for ([_]bool{ false, true }) |eq| {
        settings.store(if (eq) 0x0c628c6c else 0, .release);
        const plan = try nodes.compile(init.gpa, rate, eq, null);
        defer plan.destroy();
        const input: [g.block_frames]g.Stereo = @splat(.{ 0.3, -0.2 });
        const incoming: [g.block_frames]g.Stereo = @splat(.{ -0.1, 0.4 });
        const controls: [g.block_frames]g.Stereo = @splat(.{ 0.5, 0.5 });
        const flags: [g.block_frames]g.Stereo = @splat(.{ 0, 1 });
        const volume: [g.block_frames]g.Stereo = @splat(.{ 1, 0 });
        var output: [g.block_frames]g.Stereo = undefined;
        const timings = try init.gpa.alloc(u64, blocks);
        defer init.gpa.free(timings);
        var sum: u64 = 0;
        var checksum: f32 = 0;
        for (timings, 0..) |*time, i| {
            const start = std.Io.Timestamp.now(init.io, .awake);
            plan.pull(i * g.block_frames, g.block_frames, &.{ &input, &incoming, &controls, &flags, &.{}, &volume }, &.{&output});
            time.* = @intCast(start.durationTo(std.Io.Timestamp.now(init.io, .awake)).nanoseconds);
            sum += time.*;
            checksum += output[i % g.block_frames][0];
        }
        std.mem.sort(u64, timings, {}, std.sort.asc(u64));
        try writer.interface.print(
            "EQ={}: mean {d} ns, p99 {d} ns per {d} frames, block budget {d} ns, checksum {d}\n",
            .{ eq, sum / blocks, timings[blocks * 99 / 100], g.block_frames, g.block_frames * 1000000000 / rate, checksum },
        );
    }
    try writer.interface.flush();
}
