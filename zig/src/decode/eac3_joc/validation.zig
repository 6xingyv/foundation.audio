//! Differential integration tests against an external OpenJOC oracle. The
//! normal build requires neither a reference decoder nor companion data.
const std = @import("std");
const tables = @import("tables.zig");
const basis = @import("basis.zig");
const Decoder = @import("../../nodes/decoder.zig").Decoder;
const a = std.testing.allocator;
extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;

fn pathFor(name: []const u8) ![:0]u8 {
    const dir = getenv("FA_JOC_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ std.mem.span(dir), name }, 0);
}

fn fixture(name: []const u8) ![]u8 {
    const path = try pathFor(name);
    defer a.free(path);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(1 << 20));
}

fn assetForTest() !*tables.Asset {
    const asset = try a.create(tables.Asset);
    errdefer a.destroy(asset);
    const bytes = try fixture("etsi.bin");
    defer a.free(bytes);
    try asset.load(bytes);
    return asset;
}

const Reference = struct {
    file: []u8,
    data: []const u8,
    count: usize = 0,
    maximum: f64 = 0,
    energy: f64 = 0,
    squared: f64 = 0,

    fn init(name: []const u8) !Reference {
        const wav = try fixture(name);
        errdefer a.free(wav);
        const pos = std.mem.indexOf(u8, wav, "data") orelse return error.NoDataChunk;
        if (wav.len - pos < 8) return error.InvalidReference;
        const len = std.mem.readInt(u32, wav[pos + 4 ..][0..4], .little);
        if (len > wav.len - pos - 8 or len % 8 != 0) return error.InvalidReference;
        return .{ .file = wav, .data = wav[pos + 8 ..][0..len] };
    }
    fn compare(self: *Reference, first: usize, samples: []const f32) !void {
        for (samples, first..) |sample, i| {
            if (i >= self.data.len / 8) break;
            const reference: f64 = @bitCast(std.mem.readInt(u64, self.data[i * 8 ..][0..8], .little));
            const err = sample - reference;
            self.energy += reference * reference;
            self.squared += err * err;
            self.maximum = @max(self.maximum, @abs(err));
            self.count += 1;
        }
    }
    fn check(self: Reference, skip: usize) !void {
        try std.testing.expectEqual(self.data.len, (self.count + skip) * 8);
        try std.testing.expect(self.energy > 1);
        try std.testing.expect(self.maximum < 2e-4);
        try std.testing.expect(@sqrt(self.squared / self.energy) < 1e-4);
    }
};

fn compareCarrier(comptime count: usize) !void {
    const asset = try assetForTest();
    defer a.destroy(asset);
    const filename = std.fmt.comptimePrint("test{d}.ec3", .{count});
    const path = try pathFor(filename);
    defer a.free(path);
    const prefix = std.fmt.comptimePrint("oracle{d}/diagnostics/", .{count});
    var refs: [count]Reference = undefined;
    var initialized: usize = 0;
    defer for (refs[0..initialized]) |ref| a.free(ref.file);
    for (&refs, 0..) |*ref, i| {
        var buffer: [128]u8 = undefined;
        ref.* = try Reference.init(try std.fmt.bufPrint(&buffer, prefix ++ "reconstruction_rows/row_{d:0>3}.wav", .{i}));
        initialized += 1;
    }
    var lfe = try Reference.init(prefix ++ "base_lfe.wav");
    defer a.free(lfe.file);
    var decoder = try Decoder.openPath(a, path, 48000, 2);
    defer decoder.deinit();
    try decoder.enableJoc(asset);
    try std.testing.expectEqual(@as(?u32, 48000), decoder.nativeSampleRate());
    var media: usize = 0;
    var seek_sample: f32 = 0;
    while (try decoder.readBlock()) |block| {
        try block.validate(decoder.spatialFormat().?);
        try std.testing.expectEqual(media, block.first_media_frame);
        try std.testing.expectEqual(media == 0, block.discontinuity);
        try std.testing.expectEqual(basis.samples_per_unit, block.frames);
        const scene = block.payload.objects;
        try std.testing.expectEqual(count, scene.planes.len);
        const bed = scene.bed.?;
        try std.testing.expect(bed.layout == .five_one);
        for (0..block.frames) |i| {
            const channels = bed.interleaved[i * 6 ..][0..6];
            for (channels, 0..) |sample, ch| if (ch != 3) try std.testing.expectEqual(@as(f32, 0), sample);
            try lfe.compare(media + i, channels[3..4]);
        }
        for (scene.planes, &refs, 0..) |plane, *ref, i| {
            try std.testing.expectEqual(i + 1, plane.id);
            try std.testing.expectEqual(media, plane.keys[0].frame);
            const x: f32 = if (count == 1) 31 else @floatFromInt(3 + 4 * i);
            try std.testing.expectEqual(@as(@Vector(3, f32), .{ 1, 1 - 2 * (x / 62), 0 }), plane.keys[0].position);
            try std.testing.expectEqual(@as(f32, 1), plane.keys[0].gain);
            try std.testing.expectEqual(@as(f32, 0), plane.keys[0].size);
            // OpenJOC diagnostic WAV is causal and omits the flushed tail.
            try ref.compare(media + basis.basis_latency_samples, plane.samples);
        }
        if (media == 3 * 1536) seek_sample = scene.planes[0].samples[192];
        media += block.frames;
    }
    try std.testing.expectEqual(@as(usize, 7 * 1536), media);
    try std.testing.expect((try decoder.readBlock()) == null);
    try std.testing.expectError(error.JocReadModeConflict, decoder.read());
    try lfe.check(0);
    for (refs) |ref| try ref.check(basis.basis_latency_samples);
    try decoder.seek(100);
    const resumed = (try decoder.readBlock()) orelse return error.MissingSeekOutput;
    try std.testing.expect(resumed.discontinuity);
    try std.testing.expectEqual(@as(u64, 4800), resumed.first_media_frame);
    try std.testing.expectEqual(@as(usize, 1536 - 192), resumed.frames);
    try std.testing.expectApproxEqAbs(seek_sample, resumed.payload.objects.planes[0].samples[0], 1e-5);
}

test "strict FFmpeg core + native JOC scenes match OpenJOC causal rows, Base LFE, timing and seek" {
    try compareCarrier(1);
    try compareCarrier(15);
}

test "unsupported JOC and deliberate legacy selection both preserve the first PCM packet" {
    const asset = try assetForTest();
    defer a.destroy(asset);
    for ([_][]const u8{ "synthetic-base.ec3", "test1.ec3" }, 0..) |name, i| {
        const path = try pathFor(name);
        defer a.free(path);
        var standard = try Decoder.openPath(a, path, 48000, 2);
        defer standard.deinit();
        var decoder = try Decoder.openPath(a, path, 48000, 2);
        defer decoder.deinit();
        if (i == 0) try std.testing.expectError(error.UnsupportedJocProfile, decoder.enableJoc(asset)) else try decoder.enableJoc(asset);
        const first = try standard.read();
        try std.testing.expect(first.len > 0);
        try std.testing.expectEqualSlices(f32, first, try decoder.read());
        try std.testing.expect(decoder.spatialFormat() == null);
        try std.testing.expectError(error.UnsupportedJocProfile, decoder.enableJoc(asset));
    }
}

test "a later missing JOC carrier drains the pending QMF tail and continues as genuine 5.1 with no objects" {
    const asset = try assetForTest();
    defer a.destroy(asset);
    const path = try pathFor("mixed.ec3");
    defer a.free(path);
    const path_base = try pathFor("synthetic-base.ec3");
    defer a.free(path_base);
    const path_prefix = try pathFor("prefix.ec3");
    defer a.free(path_prefix);
    var native = try Decoder.openPath(a, path, 48000, 2);
    defer native.deinit();
    var prefix = try Decoder.openPath(a, path_prefix, 48000, 2);
    defer prefix.deinit();
    var pcm = try Decoder.openPathLayout(a, path_base, 48000, .five_one);
    defer pcm.deinit();
    try native.enableJoc(asset);
    try prefix.enableJoc(asset);
    var count: usize = 0;
    var energy: f64 = 0;
    while (try native.readBlock()) |block| : (count += 1) {
        const reference = try pcm.read();
        try std.testing.expectEqual(@as(usize, 1536 * 6), reference.len);
        try std.testing.expectEqual(count * 1536, block.first_media_frame);
        try std.testing.expectEqual(count == 0, block.discontinuity);
        const scene = block.payload.objects;
        if (count < 3) {
            const expected = (try prefix.readBlock()).?;
            try std.testing.expectEqual(@as(usize, 1), scene.planes.len);
            try std.testing.expectEqualSlices(f32, expected.payload.objects.planes[0].samples, scene.planes[0].samples);
            if (count == 2) {
                var tail_energy: f64 = 0;
                for (scene.planes[0].samples[1536 - basis.basis_latency_samples ..]) |sample| tail_energy += sample * sample;
                try std.testing.expect(tail_energy > 1);
            }
        } else {
            try std.testing.expectEqual(@as(usize, 0), scene.planes.len);
            try std.testing.expectEqualSlices(f32, reference, scene.bed.?.interleaved);
            for (scene.bed.?.interleaved) |sample| energy += sample * sample;
        }
    }
    try std.testing.expectEqual(@as(usize, 7), count);
    try std.testing.expect(energy > 1);
}

test "live JOC scene observes asset lifetime and scheduled pause/resume clock" {
    const engine_api = @import("../../engine.zig");
    const c = @import("../../c.zig").api;
    const bytes = try fixture("etsi.bin");
    defer a.free(bytes);
    const path = try pathFor("test1.ec3");
    defer a.free(path);
    const engine = try engine_api.Engine.createWithRate(a, true, 48000);
    defer engine.destroy();
    try std.testing.expect(!engine.prepareJocAsset(bytes[0..10]));
    // With a bundled asset, exercise the actual default playback path with
    // no runtime preparation call. Without one, exercise explicit injection.
    if (@import("tables.zig").bundled != null) {
        try std.testing.expect(engine.joc_asset != null);
    } else {
        try std.testing.expect(engine.joc_asset == null);
        try std.testing.expect(engine.prepareJocAsset(bytes));
    }
    var request: engine_api.Request = .{ .kind = .play_path, .path = path, .b = 1 };
    try std.testing.expect(engine.submit(&request));
    try std.testing.expect(engine.scene != null);
    try std.testing.expect(!engine.prepareJocAsset(null));
    const deadline = c.fa_monotonic_ns() + 2 * std.time.ns_per_s;
    while (engine.scene.?.primary.queue.available() == 0 and c.fa_monotonic_ns() < deadline) c.fa_sleep_ms(1);
    try std.testing.expect(engine.scene.?.primary.queue.available() != 0);
    var samples: [256]f32 = undefined;
    engine.render(&samples);
    try std.testing.expectEqual(@as(u64, 0), engine.status().position_ms);
    engine.scheduleResume(c.fa_monotonic_ns());
    var energy: f64 = 0;
    for (0..200) |_| {
        engine.render(&samples);
        for (samples) |sample| energy += sample * sample;
        if (energy > 0.01 and engine.status().position_ms > 0) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(energy > 0.01);
    try std.testing.expect(engine.status().position_ms > 0);
    try std.testing.expectEqual(@as(u32, 0), engine.status().paused);
}

test "independent OpenJOC timeline matches each decoded moving-object ID, sample, gain, size and axis" {
    const Event = struct {
        object_id: u32,
        start_sample: u64,
        ramp_duration: u32,
        active: bool,
        position: struct { anchor: []const u8, value: std.json.Value },
        size: struct { width: f32, depth: f32, height: f32 },
        gain_db: f32,
    };
    const Room = struct { x: f32, y: f32, z: f32 };
    const asset = try assetForTest();
    defer a.destroy(asset);
    const path = try pathFor("motion.ec3");
    defer a.free(path);
    const bytes = try fixture("motion_oracle/metadata/timeline.json");
    defer a.free(bytes);
    const events = try std.json.parseFromSlice([]const Event, a, bytes, .{ .ignore_unknown_fields = true });
    defer events.deinit();
    var decoder = try Decoder.openPath(a, path, 48000, 2);
    defer decoder.deinit();
    try decoder.enableJoc(asset);
    var checked: usize = 0;
    for (events.value) |event| {
        if (event.object_id == 0) continue;
        const scene = (try decoder.readBlock()).?.payload.objects;
        try std.testing.expect(event.active and event.ramp_duration == 0);
        try std.testing.expectEqual(event.start_sample, scene.first_frame);
        try std.testing.expectEqual(@as(usize, 1), scene.planes.len);
        const plane = scene.planes[0];
        try std.testing.expectEqual(event.object_id, plane.id);
        const key = plane.keys[0];
        try std.testing.expectEqual(event.start_sample, key.frame);
        try std.testing.expectEqualStrings("room", event.position.anchor);
        const decoded = try std.json.parseFromValue(Room, a, event.position.value, .{});
        defer decoded.deinit();
        const room = decoded.value;
        try std.testing.expectApproxEqAbs(1 - 2 * room.y, key.position[0], 1e-6);
        try std.testing.expectApproxEqAbs(1 - 2 * room.x, key.position[1], 1e-6);
        try std.testing.expectApproxEqAbs(room.z, key.position[2], 1e-6);
        try std.testing.expectApproxEqAbs(event.size.width, key.size, 1e-6);
        try std.testing.expectApproxEqAbs(event.size.depth, key.size, 1e-6);
        try std.testing.expectApproxEqAbs(event.size.height, key.size, 1e-6);
        try std.testing.expectApproxEqAbs(event.gain_db, 20 * @log10(key.gain), 1e-5);
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 7), checked);
    try std.testing.expect((try decoder.readBlock()) == null);
}

test "Apple public developer HLS 16/JOC skip-field carrier preserves 187 native 5.1 PCM packets" {
    const asset = try assetForTest();
    defer a.destroy(asset);
    const path = try pathFor("apple.ec3");
    defer a.free(path);
    const coded = fixture("apple.ec3") catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer a.free(coded);
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(coded, &sha, .{});
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "1c160d80a40f0fb4c65473c8275b230958c7965ed2a4666de82e30b4edb80069");
    try std.testing.expectEqualSlices(u8, &expected, &sha);
    var standard = try Decoder.openPathLayout(a, path, 48000, .five_one);
    defer standard.deinit();
    var decoder = try Decoder.openPathLayout(a, path, 48000, .five_one);
    defer decoder.deinit();
    try std.testing.expectError(error.UnsupportedJocProfile, decoder.enableJoc(asset));
    try std.testing.expect(decoder.spatialFormat() == null);
    var total: usize = 0;
    var energy: [6]f64 = @splat(0);
    while (true) {
        const base = try standard.read();
        const actual = try decoder.read();
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(base), std.mem.sliceAsBytes(actual));
        if (base.len == 0) break;
        try std.testing.expectEqual(@as(usize, 6 * 1536), actual.len);
        for (actual, 0..) |sample, i| energy[i % 6] += sample * sample;
        total += actual.len / 6;
    }
    try std.testing.expectEqual(@as(usize, 287232), total);
    for (energy) |e| try std.testing.expect(std.math.isFinite(e) and e > 0);
}

test "PS5 container detects deployed JOC with exact fallback PCM" {
    const path = try pathFor("ps5.mp4");
    defer a.free(path);
    std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    const asset = try assetForTest();
    defer a.destroy(asset);
    var inspected = try Decoder.openPathLayout(a, path, 48000, .five_one);
    defer inspected.deinit();
    var pcm = try Decoder.openPathLayout(a, path, 48000, .five_one);
    defer pcm.deinit();
    if (getenv("FA_EXPECT_JOC_SKIP_FIELDS") != null) {
        try inspected.enableJoc(asset);
        inspected.declineJoc();
    } else {
        try std.testing.expectError(error.UnsupportedJocProfile, inspected.enableJoc(asset));
    }
    var count: usize = 0;
    while (true) {
        const actual = try inspected.read();
        try std.testing.expectEqualSlices(f32, try pcm.read(), actual);
        if (actual.len == 0) break;
        for (actual) |sample| try std.testing.expect(std.math.isFinite(sample));
        count += actual.len / 6;
    }
    try std.testing.expectEqual(@as(usize, 564 * 1536), count);
}

test "PS5 full local excerpt continuously emits 15 real object rows" {
    if (getenv("FA_EXPECT_JOC_SKIP_FIELDS") == null) return error.SkipZigTest;
    const asset = try assetForTest();
    defer a.destroy(asset);
    const path = try pathFor("ps5.mp4");
    defer a.free(path);
    var decoder = try Decoder.openPath(a, path, 48000, 2);
    defer decoder.deinit();
    try decoder.enableJoc(asset);
    var media: usize = 0;
    var energy: [15]f64 = @splat(0);
    while (try decoder.readBlock()) |block| {
        try block.validate(decoder.spatialFormat().?);
        try std.testing.expectEqual(media, block.first_media_frame);
        try std.testing.expectEqual(@as(usize, 15), block.payload.objects.planes.len);
        for (block.payload.objects.planes, &energy, 0..) |plane, *total, i| {
            try std.testing.expectEqual(i + 1, plane.id);
            for (plane.samples) |sample| total.* += @as(f64, sample) * sample;
        }
        media += block.frames;
    }
    try std.testing.expectEqual(@as(usize, 564 * 1536), media);
    var active: usize = 0;
    for (energy) |sum| {
        if (sum > 0.01) active += 1;
    }
    try std.testing.expectEqual(@as(usize, 11), active);
}

test "PS5 exact carrier-local object rows and OAMD trajectory match OpenJOC oracle" {
    if (getenv("FA_EXPECT_JOC_SKIP_FIELDS") == null) return error.SkipZigTest;
    const path = try pathFor("ps5-short.mp4");
    defer a.free(path);
    const asset = try assetForTest();
    defer a.destroy(asset);
    var refs: [15]Reference = undefined;
    var n: usize = 0;
    defer for (refs[0..n]) |ref| a.free(ref.file);
    for (&refs, 0..) |*ref, i| {
        var buf: [120]u8 = undefined;
        ref.* = try Reference.init(try std.fmt.bufPrint(&buf, "ps5_oracle/diagnostics/reconstruction_rows/row_{d:0>3}.wav", .{i}));
        n += 1;
    }
    var lfe = try Reference.init("ps5_oracle/diagnostics/base_lfe.wav");
    defer a.free(lfe.file);
    const Event = struct {
        object_id: u32,
        start_sample: u64,
        ramp_duration: u32,
        position: struct { anchor: []const u8, value: std.json.Value },
        gain_db: f32,
    };
    const Room = struct { x: f32, y: f32, z: f32 };
    const json = try fixture("ps5_oracle/metadata/timeline.json");
    defer a.free(json);
    const events = try std.json.parseFromSlice([]const Event, a, json, .{ .ignore_unknown_fields = true });
    defer events.deinit();
    var decoder = try Decoder.openPath(a, path, 48000, 2);
    defer decoder.deinit();
    try decoder.enableJoc(asset);
    var media: usize = 0;
    var previous: [15]@Vector(3, f32) = undefined;
    while (try decoder.readBlock()) |block| {
        try std.testing.expectEqual(media, block.first_media_frame);
        try std.testing.expectEqual(@as(usize, 1536), block.frames);
        const scene = block.payload.objects;
        try std.testing.expectEqual(@as(usize, 15), scene.planes.len);
        for (scene.planes, &refs, 0..) |plane, *ref, i| {
            try ref.compare(media + basis.basis_latency_samples, plane.samples);
            const event = events.value[(media / 1536) * 16 + i + 1];
            try std.testing.expectEqual(event.object_id, plane.id);
            try std.testing.expectEqual(@as(usize, 2), plane.keys.len);
            try std.testing.expectEqual(media, plane.keys[0].frame);
            try std.testing.expectEqual(event.start_sample + event.ramp_duration, plane.keys[1].frame);
            try std.testing.expectEqualStrings("room", event.position.anchor);
            const room = try std.json.parseFromValue(Room, a, event.position.value, .{});
            defer room.deinit();
            const target: @Vector(3, f32) = .{ 1 - 2 * room.value.y, 1 - 2 * room.value.x, room.value.z };
            inline for (0..3) |j| {
                try std.testing.expectApproxEqAbs(target[j], plane.keys[1].position[j], 1e-6);
                try std.testing.expectApproxEqAbs(if (media == 0) target[j] else previous[i][j], plane.keys[0].position[j], 1e-6);
            }
            previous[i] = target;
            try std.testing.expectApproxEqAbs(std.math.pow(f32, 10, event.gain_db / 20), plane.keys[1].gain, 1e-6);
        }
        for (0..block.frames) |i| try lfe.compare(media + i, scene.bed.?.interleaved[i * 6 + 3 ..][0..1]);
        media += block.frames;
    }
    try std.testing.expectEqual(events.value.len, media / 1536 * 16);
    var energy: f64 = 0;
    var squared: f64 = 0;
    var maximum: f64 = 0;
    for (refs) |ref| {
        try std.testing.expectEqual(ref.data.len, (ref.count + basis.basis_latency_samples) * 8);
        energy += ref.energy;
        squared += ref.squared;
        maximum = @max(maximum, ref.maximum);
    }
    std.debug.print("PS5 JOC comparison: max={d} NRMSE={d} LFE max={d}\n", .{ maximum, @sqrt(squared / energy), lfe.maximum });
    try std.testing.expect(energy > 1);
    try std.testing.expect(maximum < 1e-6);
    try std.testing.expect(@sqrt(squared / energy) < 1e-6);
    try std.testing.expectEqual(lfe.data.len, lfe.count * 8);
    try std.testing.expect(lfe.energy > 0.0001);
    try std.testing.expect(lfe.maximum < 1e-6);
    try std.testing.expect(@sqrt(lfe.squared / lfe.energy) < 0.002);
}
