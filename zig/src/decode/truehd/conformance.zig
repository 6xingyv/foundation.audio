// SPDX-License-Identifier: Apache-2.0
const std = @import("std");
const au = @import("access_unit.zig");
const restart = @import("restart.zig");
const pcm = @import("independent_pcm.zig");
const oamd = @import("oamd.zig");
const decoder = @import("../../nodes/decoder.zig").Decoder;
extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;

fn dir() ![]const u8 {
    return if (getenv("FA_TRUEHD_CONFORMANCE_DIR")) |p| std.mem.span(p) else error.SkipZigTest;
}

fn fixture(name: []const u8) ![]u8 {
    const a = std.testing.allocator;
    const path = try std.fs.path.join(a, &.{ try dir(), name });
    defer a.free(path);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(1 << 20));
}

fn compareCaf(input: []const u8, expected_file: []const u8, num_frames: usize, first_clock: u16, first_oamd: usize, channels: usize) !void {
    const a = std.testing.allocator;
    const compressed = try fixture(input);
    defer a.free(compressed);
    const expected = try fixture(expected_file);
    defer a.free(expected);
    var parser: au.Parser = .{};
    var d: pcm.Decoder = .{};
    var output: pcm.Pcm = undefined;
    var scratch: [8192]u8 = undefined;
    var compressed_at: usize = 0;
    var expected_at: usize = 0;
    var frames_read: usize = 0;
    while (compressed_at < compressed.len) {
        const unit = try parser.inspect(compressed[compressed_at..], &scratch);
        if (compressed_at == 0) try std.testing.expectEqual(first_oamd, unit.count);
        try d.decode(&unit, &output);
        try std.testing.expectEqual(channels, output.channel_count);
        try std.testing.expectEqual(@as(u32, 48000), output.sample_rate);
        try std.testing.expectEqual(first_clock +% @as(u16, @truncate(frames_read)), output.codec_output_timing);
        for (output.rows[0..output.count]) |row| {
            for (row[0..channels]) |value| {
                if (expected.len - expected_at < 4) return error.ReferenceSizeMismatch;
                const ref = std.mem.readInt(i32, expected[expected_at..][0..4], .little) >> 8;
                try std.testing.expectEqual(ref, value);
                expected_at += 4;
            }
        }
        frames_read += output.count;
        compressed_at += unit.consumed;
    }
    try std.testing.expectEqual(expected.len, expected_at);
    try std.testing.expectEqual(num_frames, frames_read);
}

test "truehd real independent authored and CBI fourth PCM match truehdd oracle" {
    try compareCaf("fba_atmos_obj.mlp", "obj.s32", 5600, 0, 1, 16);
    try compareCaf("fba_atmos_cbi.mlp", "cbi.s32", 5440, 52224, 0, 16);
}

test "truehd real layered presentation combines all residual layers before the fourth matrix" {
    const a = std.testing.allocator;
    const input = try fixture("fba_atmos_dimtrim.mlp");
    defer a.free(input);
    var parser: au.Parser = .{};
    var scratch: [8192]u8 = undefined;
    const unit = try parser.inspect(input, &scratch);
    const fourth = (try restart.firstBlock(unit.segment(3).?, unit.stream)).?;
    try std.testing.expectEqual(@as(u4, 8), fourth.first_coded_channel);
    try std.testing.expectEqual(@as(usize, 12), fourth.outputChannels());
    var md: oamd.Metadata = .{};
    try oamd.parse(unit.oamd()[0], 0, &md);
    try std.testing.expectEqual(@as(usize, 1), md.program.bed_count);
    try std.testing.expectEqual(@as(usize, 11), md.program.dynamic_count);
    try std.testing.expectEqual(@as(u2, 0), md.trim.?.warp_mode);
    try std.testing.expectEqual(@as(u2, 0), md.trim.?.global_mode);
    try std.testing.expect(!md.trim.?.per_object);
    var native: pcm.Decoder = .{};
    var out: pcm.Pcm = undefined;
    var missing = unit;
    missing.stream.extended_substream_info = 0;
    try std.testing.expectError(error.InvalidLayerRange, native.decode(&missing, &out));
    try compareCaf("fba_atmos_dimtrim.mlp", "dim.s32", 16000, 0, 1, 12);
}

test "truehd production demux exposes verified native leases" {
    const a = std.testing.allocator;
    const d = try dir();
    const path = try std.fmt.allocPrintSentinel(a, "{s}/fba_atmos_obj.mlp", .{d}, 0);
    defer a.free(path);
    var native = try decoder.openPath(a, path, 48000, 2);
    defer native.deinit();
    try std.testing.expect(native.spatialFormat() == null);
    var count: usize = 0;
    while (try native.readBlock()) |block| {
        try block.validate(native.spatialFormat().?);
        try std.testing.expectEqual(@as(u64, @intCast(count)), block.first_media_frame);
        try std.testing.expectEqual(@as(usize, 15), block.payload.objects.planes.len);
        try std.testing.expectEqual(@as(u32, 1), block.payload.objects.planes[0].id);
        try std.testing.expectEqualSlices(@import("../../graph/format.zig").Speaker, &.{.lfe}, block.payload.objects.bed.?.layout.speakers());
        count += block.frames;
    }
    try std.testing.expectEqual(@as(usize, 5600), count);
    try std.testing.expectError(error.TrueHdReadModeConflict, native.read());
}

test "truehd conventional stream retains first fallback packet after a failed probe" {
    const a = std.testing.allocator;
    const layer = try std.fmt.allocPrintSentinel(a, "{s}/fba_2ch.mlp", .{try dir()}, 0);
    defer a.free(layer);
    var attempted = try decoder.openPath(a, layer, 48000, 2);
    defer attempted.deinit();
    var ordinary = try decoder.openPath(a, layer, 48000, 2);
    defer ordinary.deinit();
    try std.testing.expectError(error.NoComposition, attempted.readBlock());
    try std.testing.expect(attempted.spatialFormat() == null);
    const ref = try ordinary.read();
    try std.testing.expect(ref.len != 0);
    try std.testing.expectEqualSlices(f32, ref, try attempted.read());
}

test "truehd successful scene probe retains the first legacy packet even after repeated probes" {
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/fba_atmos_obj.mlp", .{try dir()}, 0);
    defer a.free(path);
    var prepared = try decoder.openPath(a, path, 48000, 2);
    defer prepared.deinit();
    var ordinary = try decoder.openPath(a, path, 48000, 2);
    defer ordinary.deinit();
    for (0..2) |_| {
        try std.testing.expectEqual(@as(?u32, 48000), try prepared.probeTrueHd());
        try std.testing.expectEqual(@as(usize, 15), prepared.spatialFormat().?.objects.maximum_objects);
    }
    for (0..5) |_| {
        const expected = try ordinary.read();
        try std.testing.expect(expected.len != 0);
        try std.testing.expectEqualSlices(f32, expected, try prepared.read());
    }
    try std.testing.expect(prepared.spatialFormat() == null);
    try std.testing.expect(try prepared.probeTrueHd() == null);
}

// Endpoints from truehdd 0.8.0 dim-ref.atmos.metadata (DAMF). Translate
// its right/front/up values to listener axes; compare the 1536-sample
// authored motion, even for seeks landing *inside* that pending ramp.
const damf_destinations = [_][3]f32{
    .{ -1, 0.89677419, 0 }, .{ -1, 0.03225806, 0 },  .{ 0, 1, 0 },
    .{ -1, -1, 0 },         .{ 1, 0.89677419, 0 },   .{ -1, 0.83870968, 1 },
    .{ 1, 0.03225806, 0 },  .{ -1, -0.83870968, 1 }, .{ 1, -1, 0 },
    .{ 1, 0.83870968, 1 },  .{ 1, -0.83870968, 1 },
};

fn verifyMotion(width: usize, ordinal: usize, at: usize, key: @import("../../spatial/objects.zig").Keyframe) !void {
    const origin = [3]f32{ 1, 1, 0 };
    const goal = if (width == 12) damf_destinations[ordinal] else [3]f32{ -1, 1, 0 };
    const target = [3]f32{ goal[1], -goal[0], goal[2] };
    const fraction = @as(f32, @floatFromInt(at -| 15360)) / 1536;
    inline for (origin, target, 0..) |a, b, i| {
        try std.testing.expectApproxEqAbs(a + (b - a) * fraction, key.position[i], 2e-6);
    }
    try std.testing.expectEqual(@as(f32, 1), key.gain);
    try std.testing.expectEqual(@as(f32, 0), key.size);
}

fn verifySeeks(file: []const u8, oracle: []const u8, width: usize, times: []const u64) !void {
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ try dir(), file }, 0);
    defer a.free(path);
    const expected = try fixture(oracle);
    defer a.free(expected);
    var source = try decoder.openPath(a, path, 44100, 2);
    defer source.deinit();
    // Use the authored 48 kHz clock, not the requested legacy output rate.
    // Include unaligned seeks, an exact AU boundary, a second restart,
    // backwards seeks, a seek after EOF and a seek before the first probe.
    for (times) |ms| {
        try source.seek(ms);
        var at: usize = @intCast(ms * 48);
        var first = true;
        try std.testing.expectEqual(@as(?u32, 48000), try source.probeTrueHd());
        while (try source.readBlock()) |block| {
            try block.validate(source.spatialFormat().?);
            try std.testing.expectEqual(@as(u64, at), block.first_media_frame);
            try std.testing.expectEqual(first, block.discontinuity);
            if (first and std.mem.eql(u8, file, "fba_atmos_cbi.mlp")) {
                // Match the FBA major-sync assignment groups, not a generic
                // sixteen-channel layout, FFmpeg default, or guessed objects.
                try std.testing.expectEqualSlices(@import("../../graph/format.zig").Speaker, &.{
                    .front_left,     .front_right,     .front_center,  .lfe,
                    .side_left,      .side_right,      .back_left,     .back_right,
                    .top_front_left, .top_front_right, .top_side_left, .top_side_right,
                    .top_back_left,  .top_back_right,  .wide_left,     .wide_right,
                }, block.payload.pcm.layout.speakers());
            }
            first = false;
            for (0..block.frames) |sample| {
                for (0..width) |lane| {
                    const offset = (at * width + lane) * 4;
                    const ref: f32 = @as(f32, @floatFromInt(std.mem.readInt(i32, expected[offset..][0..4], .little) >> 8)) / 8388608.0;
                    switch (block.payload) {
                        .pcm => |pcm_block| try std.testing.expectEqual(ref, pcm_block.interleaved[sample * width + lane]),
                        .objects => |scene| {
                            if (lane == 0) {
                                // Both authored LFE beds carry unity gain.
                                try std.testing.expectEqual(ref, scene.bed.?.interleaved[sample]);
                                continue;
                            }
                            const plane = scene.planes[lane - 1];
                            try std.testing.expectEqual(@as(u32, @intCast(lane)), plane.id);
                            try std.testing.expectEqual(ref, plane.samples[sample]);
                            try std.testing.expectEqual(@as(u64, at), plane.keys[sample].frame);
                            try verifyMotion(width, lane - 1, at, plane.keys[sample]);
                        },
                        else => return error.UnexpectedFormat,
                    }
                }
                at += 1;
            }
        }
        try std.testing.expectEqual(expected.len, at * width * 4);
    }
}

test "truehd seeks rebuild metadata and predictor state before trimming every signal at the same sample" {
    const times = [_]u64{ 13, 110, 0, 45, 107, 1, 87 };
    try verifySeeks("fba_atmos_obj.mlp", "obj.s32", 16, &times);
    try verifySeeks("fba_atmos_cbi.mlp", "cbi.s32", 16, &times);
    try verifySeeks("fba_atmos_dimtrim.mlp", "dim.s32", 12, &.{ 324, 5, 317, 173, 0 });
}

test "truehd rich layered FATE PCM matches truehdd and does not invent OAMD before first update" {
    try compareCaf("fate.atmos.thd", "fate.s32", 5120, 0x44a0, 0, 12);
    const a = std.testing.allocator;
    const input = try fixture("fate.atmos.thd");
    defer a.free(input);
    var parser: au.Parser = .{};
    var scratch: [8192]u8 = undefined;
    var pos: usize = 0;
    var at: u64 = 0;
    var seen: usize = 0;
    const damf = [_][3]f32{
        .{ -0.03225806, 1, 0 },                   .{ -1, 1, 0 },                   .{ 1, 1, 0 },
        .{ -1, 0.03225806, 0 },                   .{ 1, 0.03225806, 0 },           .{ -1, -1, 0 },
        .{ 1, -1, 0 },                            .{ 0.48387097, 0.03225806, 1 },  .{ -1, 1, 0.93333333 },
        .{ 0.96774194, -0.83870968, 0.86666667 }, .{ -0.51612903, 0.03225806, 1 },
    };
    while (pos < input.len) {
        const unit = try parser.inspect(input[pos..], &scratch);
        for (unit.oamd()) |payload| {
            var metadata: oamd.Metadata = .{};
            try oamd.parse(payload, at, &metadata);
            if (seen == 0) {
                try std.testing.expectEqual(oamd.Update{ .sample = 1021, .ramp_samples = 1536 }, metadata.updates[0]);
                try std.testing.expectEqual(@as(usize, 11), metadata.program.dynamic_count);
                try std.testing.expectEqual(@as(u17, 8), metadata.program.beds[0]);
                for (damf, 1..) |target, lane| {
                    const e = metadata.element(lane, 0).?;
                    try std.testing.expect(e.active);
                    try std.testing.expectEqual(@as(i8, 0), e.gain_db);
                    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, e.size);
                    const axes = e.listenerAxes();
                    const reference = [3]f32{ target[1], -target[0], target[2] };
                    for (axes, reference) |v, expected| try std.testing.expectApproxEqAbs(expected, v, 2e-6);
                }
            }
            seen += 1;
        }
        pos += unit.consumed;
        at += 40;
    }
    try std.testing.expect(seen != 0);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/fate.atmos.thd", .{try dir()}, 0);
    defer a.free(path);
    var candidate = try decoder.openPath(a, path, 48000, 2);
    defer candidate.deinit();
    var ordinary = try decoder.openPath(a, path, 48000, 2);
    defer ordinary.deinit();
    try std.testing.expectEqual(@as(?u32, 48000), try candidate.probeTrueHd());
    try std.testing.expectEqual(@as(?u32, 48000), try candidate.probeTrueHd());
    try std.testing.expectEqual(@as(usize, 11), candidate.spatialFormat().?.objects.maximum_objects);
    var total: usize = 0;
    while (true) {
        const expected = try ordinary.read();
        try std.testing.expectEqualSlices(f32, expected, try candidate.read());
        if (expected.len == 0) break;
        total += expected.len / 2;
    }
    try std.testing.expectEqual(@as(usize, 5120), total);
}

test "truehd late OAMD starts at the precise sample following genuine FFmpeg 7.1 bed with no object placeholders" {
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/fate.atmos.thd", .{try dir()}, 0);
    defer a.free(path);
    const expected = try fixture("fate.s32");
    defer a.free(expected);
    var source = try decoder.openPath(a, path, 48000, 2);
    defer source.deinit();
    const bed = try a.alloc(f32, 1021 * 8);
    defer a.free(bed);
    {
        var ordinary = try decoder.openPath(a, path, 48000, 8);
        defer ordinary.deinit();
        var n: usize = 0;
        while (n < bed.len) {
            const chunk = try ordinary.read();
            try std.testing.expect(chunk.len != 0);
            const count = @min(chunk.len, bed.len - n);
            @memcpy(bed[n..][0..count], chunk[0..count]);
            n += count;
        }
    }
    for ([_]u64{ 0, 21, 22, 65, 1 }) |ms| {
        if (ms != 0) try source.seek(ms);
        try std.testing.expectEqual(@as(?u32, 48000), try source.probeTrueHd());
        const fmt = source.spatialFormat().?;
        try std.testing.expectEqualSlices(@import("../../graph/format.zig").Speaker, &.{
            .front_left, .front_right, .front_center, .lfe, .back_left, .back_right, .side_left, .side_right,
        }, fmt.objects.bed_layout.?.speakers());
        var at: usize = @intCast(ms * 48);
        var first = true;
        while (try source.readBlock()) |block| {
            try block.validate(fmt);
            try std.testing.expectEqual(@as(u64, at), block.first_media_frame);
            try std.testing.expectEqual(first, block.discontinuity);
            first = false;
            const scene = block.payload.objects;
            const samples = scene.bed.?.interleaved;
            if (at < 1021) {
                try std.testing.expectEqual(@as(usize, 0), scene.planes.len);
                try std.testing.expect(block.frames <= 160 and at + block.frames <= 1021);
                try std.testing.expectEqualSlices(f32, bed[at * 8 .. (at + block.frames) * 8], samples);
            } else {
                try std.testing.expectEqual(@as(usize, 11), scene.planes.len);
                for (0..block.frames) |i| {
                    for (0..12) |lane| {
                        const offset = ((at + i) * 12 + lane) * 4;
                        const ref: f32 = @as(f32, @floatFromInt(std.mem.readInt(i32, expected[offset..][0..4], .little) >> 8)) / 8388608.0;
                        if (lane == 0) {
                            for (0..8) |channel| try std.testing.expectEqual(if (channel == 3) ref else 0, samples[i * 8 + channel]);
                        } else {
                            const plane = scene.planes[lane - 1];
                            try std.testing.expectEqual(@as(u64, at + i), plane.keys[i].frame);
                            try std.testing.expectEqual(ref, plane.samples[i]);
                        }
                    }
                }
            }
            at += block.frames;
        }
        try std.testing.expectEqual(@as(usize, 5120), at);
    }
}

test "truehd late scene crosses the activation sample through one fixed session and owned queue" {
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/fate.atmos.thd", .{try dir()}, 0);
    defer a.free(path);
    var source = try decoder.openPath(a, path, 48000, 2);
    defer source.deinit();
    const rate = (try source.probeTrueHd()).?;
    const sessions = @import("../../spatial/scene_session.zig");
    const session = try sessions.Session.create(a, .{
        .sample_rate = 48000,
        .layout = .seven_one_four,
    }, source.spatialFormat().?, rate, 7, .world_locked, sessions.Sizing.truehd);
    defer session.destroy();
    var frame: usize = 0;
    var dest: [1024 * 12]f32 = undefined;
    var energy = [_]f64{ 0, 0 };
    while (frame < 5120) {
        while (session.primary.queue.canPush()) {
            const block = try source.readBlock() orelse break;
            try session.primary.queue.tryPushTagged(7, block);
        }
        const frames: usize = @min(1024, 5120 - frame);
        const output = dest[0 .. frames * 12];
        const result = try session.render(output, frame, null, false);
        try std.testing.expect(!result.missing);
        try std.testing.expectEqual(@as(u64, frame + frames - 1), result.point.?.frame);
        for (output, 0..) |value, sample| {
            try std.testing.expect(std.math.isFinite(value));
            energy[@intFromBool(frame + sample / 12 >= 1021)] += value * value;
        }
        frame += frames;
    }
    try std.testing.expect(energy[0] > 0.001 and energy[1] > 0.001);
}

test "truehd anonymous short stream without scene metadata returns every buffered packet on decline" {
    const Memory = struct {
        data: []const u8,
        fn read(context: ?*anyopaque, offset: i64, dest: [*]u8, len: c_int) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (offset < 0 or len < 0) return -1;
            if (offset >= self.data.len) return 0;
            const start: usize = @intCast(offset);
            const count: usize = @min(@as(usize, @intCast(len)), self.data.len - start);
            @memcpy(dest[0..count], self.data[start..][0..count]);
            return @intCast(count);
        }
        fn size(context: ?*anyopaque) callconv(.c) i64 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return @intCast(self.data.len);
        }
        fn nop(_: ?*anyopaque) callconv(.c) void {}
    };
    const a = std.testing.allocator;
    const input = try fixture("fate.atmos.thd");
    defer a.free(input);
    var parser: au.Parser = .{};
    var scratch: [8192]u8 = undefined;
    var end: usize = 0;
    for (0..12) |_| end += (try parser.inspect(input[end..], &scratch)).consumed;
    var bytes = Memory{ .data = input[0..end] };
    const source = @import("../../audio_source.zig").Source{
        .context = &bytes,
        .read_at = Memory.read,
        .get_size = Memory.size,
        .cancel = Memory.nop,
        .close = Memory.nop,
    };
    var candidate = try decoder.openSource(a, source, false, 48000);
    defer candidate.deinit();
    var ordinary = try decoder.openSource(a, source, false, 48000);
    defer ordinary.deinit();
    try std.testing.expectError(error.MetadataNotReady, candidate.probeTrueHd());
    try std.testing.expect(candidate.spatialFormat() == null);
    try std.testing.expectError(error.NotSeekable, candidate.seek(0));
    var frames: usize = 0;
    while (true) {
        const expected = try ordinary.read();
        try std.testing.expectEqualSlices(f32, expected, try candidate.read());
        if (expected.len == 0) break;
        frames += expected.len / 2;
    }
    try std.testing.expectEqual(@as(usize, 480), frames);
}
