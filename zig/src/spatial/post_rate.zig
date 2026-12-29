const std = @import("std");
const resampler = @import("../nodes/resampler.zig");
const formats = @import("../graph/format.zig");

const radius = resampler.Resampler(2).radius;

/// Per-track audio SRC after spatial rendering. Native layout, object IDs,
/// keyframes and the media clock are consumed at their authored sample rate.
/// Only mixed PCM crosses this edge. The FIR lookahead is staged ahead of the
/// requested output clock; it never adds a fictitious media time offset.
pub const Bridge = struct {
    source_rate: u32,
    output_rate: u32,
    channels: usize,
    origin: ?u64 = null,
    stop: ?u64 = null,
    src: resampler.Interleaved,

    pub fn init(a: std.mem.Allocator, source_rate: u32, output_rate: u32, channels: usize) !Bridge {
        return .{
            .source_rate = source_rate,
            .output_rate = output_rate,
            .channels = channels,
            .src = try resampler.Interleaved.init(a, source_rate, output_rate, channels),
        };
    }

    pub fn deinit(self: *Bridge, a: std.mem.Allocator) void {
        a.free(self.src.history);
        a.free(self.src.weights);
    }

    pub fn reset(self: *Bridge) void {
        self.src.reset();
        self.origin = null;
        self.stop = null;
    }

    /// Re-map already rendered lookahead on a changed presentation width.
    /// Output mapping operates on queued PCM only; new input is rendered
    /// with the selected spatial route. The rational phase is unchanged.
    pub fn inherit(self: *Bridge, old: *const Bridge, map: ?*const @import("../output/sink.zig").Mapper) void {
        std.debug.assert(self.source_rate == old.source_rate and self.output_rate == old.output_rate);
        self.origin = old.origin;
        self.stop = old.stop;
        self.src.input_frame = old.src.input_frame;
        self.src.position = old.src.position;
        const capacity = self.src.history.len / self.channels;
        // The unused leading/dangling region need not be copied or read.
        const written: usize = @intCast(@min(old.src.input_frame, capacity));
        const source = old.src.history[0 .. written * old.channels];
        const dest = self.src.history[0 .. written * self.channels];
        if (map) |mapper| mapper.apply(source, dest) else @memset(dest, 0);
    }

    pub fn begin(self: *Bridge, first: u64) void {
        self.reset();
        self.origin = first;
        // Align the first output with the common rational grid even after a
        // seek to a frame not divisible by the sample-rate ratio.
        const numerator = @as(u128, first) * self.output_rate;
        const aligned = (numerator + self.source_rate - 1) / self.source_rate * self.source_rate;
        self.src.position = @intCast(aligned - numerator);
    }

    pub fn expected(self: *const Bridge) ?u64 {
        if (self.stop != null) return null;
        return if (self.origin) |origin| origin + self.src.input_frame else null;
    }

    pub fn canAppend(self: *const Bridge, frames: usize) bool {
        return self.origin != null and self.stop == null and
            frames <= self.src.writableFrames() -| radius;
    }

    pub fn append(self: *Bridge, samples: []const f32) void {
        std.debug.assert(samples.len % self.channels == 0 and self.origin != null and self.stop == null);
        if (!self.canAppend(samples.len / self.channels)) return;
        for (0..samples.len / self.channels) |frame| {
            @memcpy(self.src.push() orelse unreachable, samples[frame * self.channels ..][0..self.channels]);
        }
    }

    pub fn finish(self: *Bridge) void {
        if (self.origin == null or self.stop != null) return;
        self.stop = self.src.input_frame;
        for (0..radius) |_| @memset(self.src.push() orelse unreachable, 0);
    }

    pub fn available(self: *const Bridge) usize {
        const latest = @min(self.src.input_frame -| radius, self.stop orelse std.math.maxInt(u64));
        const limit = @as(u128, latest) * self.output_rate;
        if (limit <= self.src.position) return 0;
        return @intCast((limit - 1 - self.src.position) / self.source_rate + 1);
    }

    pub fn sourcePosition(self: *const Bridge) ?u64 {
        return if (self.origin) |first| first + self.src.position / self.output_rate else null;
    }

    pub fn pull(self: *Bridge, out: []f32) u64 {
        const frames = out.len / self.channels;
        std.debug.assert(frames != 0 and frames <= self.available() and frames * self.channels == out.len);
        const last = self.origin.? + (self.src.position + (frames - 1) * self.source_rate) / self.output_rate;
        for (0..frames) |frame| {
            if (!self.src.next(out[frame * self.channels ..][0..self.channels])) unreachable;
        }
        return last;
    }

    /// Convert a native frame queued ahead of the current resampling cursor
    /// into its projected audible time. Use the phase numerator instead of
    /// truncating back to a source integer frame.
    pub fn presentationFor(self: *const Bridge, output_ns: ?u64, source_frame: u64) ?u64 {
        const projected = output_ns orelse return null;
        const origin = self.origin orelse return projected;
        const sample_numerator = @as(i128, source_frame -| origin) * self.output_rate;
        const difference = sample_numerator - @as(i128, self.src.position);
        const time = @divTrunc(difference * std.time.ns_per_s, @as(i128, self.output_rate) * self.source_rate);
        return if (time >= 0) projected +| @as(u64, @intCast(time)) else projected -| @as(u64, @intCast(-time));
    }
};

test "44.1 to 48 kHz preserves seek position, FIR lookahead and exact output count" {
    const a = std.testing.allocator;
    var bridge = try Bridge.init(a, 44100, 48000, 2);
    defer bridge.deinit(a);
    bridge.begin(441); // Exactly 10 ms, output frame 480.
    var pcm: [2 * 441]f32 = undefined;
    for (0..441) |i| {
        pcm[i * 2] = 0.25;
        pcm[i * 2 + 1] = -0.5;
    }
    bridge.append(pcm[0..44]); // Need 24 real source frames for the sinc.
    try std.testing.expectEqual(@as(usize, 0), bridge.available());
    bridge.append(pcm[44..]);
    try std.testing.expectEqual(@as(?u64, 1_010_000_000), bridge.presentationFor(1_000_000_000, 882));
    bridge.finish();
    try std.testing.expectEqual(@as(usize, 480), bridge.available());
    var out: [2 * 480]f32 = undefined;
    try std.testing.expectEqual(@as(u64, 881), bridge.pull(&out));
    try std.testing.expectEqual(@as(usize, 0), bridge.available());
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), out[200], 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), out[201], 0.000001);
}

/// Retiming HRIR coefficients on the control worker keeps actual ear delays in
/// seconds and corrects the impulse sum for a discrete-time rate change.
pub fn convertBank(a: std.mem.Allocator, bank: *const @import("hrtf.zig").Bank, rate: u32) !@import("hrtf.zig").Bank {
    return convertBankWithPolicy(a, bank, rate, true);
}

pub fn convertBankWithPolicy(
    a: std.mem.Allocator,
    bank: *const @import("hrtf.zig").Bank,
    rate: u32,
    allow_builtin_derived_hrir: bool,
) !@import("hrtf.zig").Bank {
    const hrtf = @import("hrtf.zig");
    if (bank.model == .spherical_head) return hrtf.Bank.analytic(rate);
    if (bank.sample_rate == 0 or rate == 0) return error.InvalidHrirBank;
    if (bank.model == .measured_grid and !hrtf.Bank.supportsGridRate(rate)) {
        if (!allow_builtin_derived_hrir) return error.UnsupportedExplicitHrirRate;
        return hrtf.Bank.analytic(rate);
    }
    const count = bank.directionCount();
    const taps: usize = @intCast((@as(u64, bank.taps) * rate + bank.sample_rate - 1) / bank.sample_rate);
    if (taps == 0 or taps > 4096 or count * taps > 8_388_608) return error.UnsupportedHrirLength;
    const directions = if (bank.model == .measured_grid) &.{} else try a.dupe(hrtf.Direction, bank.directions);
    errdefer a.free(directions);
    const impulse = try a.alloc(hrtf.Stereo, count * taps);
    errdefer a.free(impulse);
    var bridge = try Bridge.init(a, bank.sample_rate, rate, 2);
    defer bridge.deinit(a);
    const normalization = @as(f32, @floatFromInt(bank.sample_rate)) / @as(f32, @floatFromInt(rate));
    for (0..count) |i| {
        bridge.begin(0);
        const original = bank.impulse[i * bank.taps ..][0..bank.taps];
        bridge.append(std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(original)));
        bridge.finish();
        const out = impulse[i * taps ..][0..taps];
        _ = bridge.pull(std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(out)));
        for (out) |*sample| {
            sample[0] *= normalization;
            sample[1] *= normalization;
        }
    }
    return .{ .sample_rate = rate, .taps = taps, .directions = directions, .impulse = impulse, .model = bank.model, .grid = bank.grid };
}

test "analytic HRTF regenerates at the playback rate without copying measurement tables" {
    const a = std.testing.allocator;
    var original = try @import("hrtf.zig").Bank.analytic(48_000);
    defer original.deinit(a);
    var converted = try convertBank(a, &original, 44_100);
    defer converted.deinit(a);
    try std.testing.expectEqual(try @import("hrtf.zig").Bank.analytic(44_100), converted);
    try std.testing.expect(converted.taps < original.taps);
}

test "compact measured HRTF keeps the grid and both ears through render-rate conversion" {
    const a = std.testing.allocator;
    const Hrtf = @import("hrtf.zig");
    var original = try Hrtf.Bank.builtin(a, 48_000);
    defer original.deinit(a);
    for ([_]u32{ 44_100, 96_000, 192_000 }) |rate| {
        var adapted = try convertBank(a, &original, rate);
        defer adapted.deinit(a);
        try std.testing.expectEqual(rate, adapted.sample_rate);
        if (rate == 192_000) {
            try std.testing.expect(adapted.model == .spherical_head);
            continue;
        }
        try std.testing.expect(adapted.model == .measured_grid);
        try std.testing.expectEqual(original.directionCount(), adapted.directionCount());
        try std.testing.expectEqual(adapted.directionCount() * adapted.taps, adapted.impulse.len);
        var fir = try Hrtf.Fir.init(a, &adapted, rate, .{ .x = 0, .y = 1, .z = 0 }, 0);
        defer fir.deinit(a);
        var mono: [256]f32 = @splat(0);
        mono[0] = 1;
        var out: [256]Hrtf.Stereo = @splat(.{ 0, 0 });
        try std.testing.expect(fir.processAdd(&mono, &out));
        var peak_indices: [2]usize = @splat(0);
        for (out, 0..) |pair, i| for (pair, 0..) |sample, ear| {
            if (@abs(sample) > @abs(out[peak_indices[ear]][ear])) peak_indices[ear] = i;
        };
        try std.testing.expect(peak_indices[0] < peak_indices[1]);
    }
}
