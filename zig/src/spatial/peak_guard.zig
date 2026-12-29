const std = @import("std");
const Stereo = @import("hrtf.zig").Stereo;

/// Output safety for virtualized two-channel PCM. Coherent speaker samples
/// can sum above full scale even with exact, finite convolution. The two
/// ears share the same gain (rather than clipping each waveform separately).
/// This is a sample-peak guard, not true-peak limiting or normalization.
pub const PeakGuard = struct {
    pub const knee: f32 = 0.88;
    pub const ceiling: f32 = 0.97;
    gain: f32 = 1,
    release: f32,

    pub fn init(rate: u32) PeakGuard {
        // No lookahead or new graph delay. Recover gain over ~40 ms,
        // rather than jumping back to unity each time the waveform crosses zero.
        const samples = 0.04 * @as(f32, @floatFromInt(@max(1, rate)));
        return .{ .release = 1 - @exp(-1 / samples) };
    }

    pub fn reset(self: *PeakGuard) void {
        self.gain = 1;
    }

    pub fn process(self: *PeakGuard, stereo: []Stereo) void {
        self.processPcm(std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(stereo)), 2);
    }

    pub fn processPcm(self: *PeakGuard, samples: []f32, channels: usize) void {
        if (channels == 0 or samples.len % channels != 0) return;
        var offset: usize = 0;
        while (offset < samples.len) : (offset += channels) {
            const frame = samples[offset..][0..channels];
            var peak: f32 = 0;
            for (frame) |sample| {
                if (!std.math.isFinite(sample)) {
                    @memset(frame, 0);
                    break;
                }
                peak = @max(peak, @abs(sample));
            }
            // Unity below the knee. Above it the target is the smooth
            // saturating amplitude curve, not two separately clipped ears.
            const desired = if (peak > knee) blk: {
                const width = ceiling - knee;
                const over = peak - knee;
                break :blk (knee + width * (over / (width + over))) / peak;
            } else 1;
            if (desired < self.gain) {
                self.gain = desired;
            } else {
                self.gain += self.release * (desired - self.gain);
                if (desired == 1 and self.gain > 0.9999) self.gain = 1;
            }
            if (self.gain == 1) continue;
            for (frame) |*sample| sample.* *= self.gain;
        }
    }
};

test "stereo peak guard leaves quiet samples exact and uses one gain for both ears" {
    var guard = PeakGuard.init(48_000);
    var quiet: [2]Stereo = .{ .{ 0.6, -0.15 }, .{ -0.5, 0.8 } };
    const original = quiet;
    guard.process(&quiet);
    try std.testing.expectEqualDeep(original, quiet);
    var loud: [2]Stereo = .{ .{ 2, -1 }, .{ -0.9, 1.8 } };
    guard.process(&loud);
    for (loud) |pair| for (pair) |x| {
        try std.testing.expect(@abs(x) <= PeakGuard.ceiling);
    };
    try std.testing.expectApproxEqAbs(loud[0][0], -2 * loud[0][1], 0.000001);
    try std.testing.expectApproxEqAbs(loud[1][1], -2 * loud[1][0], 0.000001);
}

test "stereo peak guard preserves release state across blocks, with reset and non-finite handling" {
    var guard = PeakGuard.init(48_000);
    var first: [3]Stereo = .{ .{ 1.5, 0.4 }, .{ 0.25, 0.4 }, .{ 0.25, 0.4 } };
    var together = first;
    guard.process(&together);
    guard.reset();
    guard.process(first[0..1]);
    guard.process(first[1..]);
    try std.testing.expectEqualDeep(together, first);
    try std.testing.expect(first[1][1] < first[2][1]);
    try std.testing.expect(first[2][1] < 0.4);
    var invalid: [1]Stereo = .{.{ std.math.nan(f32), 0.4 }};
    guard.process(&invalid);
    try std.testing.expectEqual(Stereo{ 0, 0 }, invalid[0]);
    try std.testing.expect(std.math.isFinite(guard.gain));
    var recovery: [128]Stereo = @splat(.{ 0, 0 });
    for (0..160) |_| guard.process(&recovery);
    try std.testing.expectEqual(@as(f32, 1), guard.gain);
    guard.reset();
    var quiet: [1]Stereo = .{.{ 0.25, 0.4 }};
    guard.process(&quiet);
    try std.testing.expectEqual(Stereo{ 0.25, 0.4 }, quiet[0]);
}
