const std = @import("std");

const smoothProgress = @import("../graph/automation.zig").smoothProgress;

pub fn crossfade(a: f32, b: f32, progress: f32) f32 {
    const t = std.math.clamp(progress, 0, 1);
    return a * @sqrt(1 - t) + b * @sqrt(t);
}

/// Complementary stereo gains bound each output channel by its input peaks.
/// Widening, peak limiting and level tracking would change the tracks' mix.
pub fn autoMix(a: [2]f32, b: [2]f32, progress: f32, gain_value: f32) [2]f32 {
    if (progress <= 0) return .{ a[0] * gain_value, a[1] * gain_value };
    if (progress >= 1) return .{ b[0] * gain_value, b[1] * gain_value };
    const next = smoothProgress(progress);
    const lead = 1 - next;
    return .{
        (a[0] * lead + b[0] * next) * gain_value,
        (a[1] * lead + b[1] * next) * gain_value,
    };
}

test "equal-power crossfade preserves its endpoints" {
    try std.testing.expectApproxEqAbs(@as(f32, 1), crossfade(1, 0, 0), 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), crossfade(0, 1, 1), 0.00001);
}

test "AutoMix peak bound and stereo gains are independent of the PCM" {
    for (0..257) |frame| {
        const phase = @as(f32, @floatFromInt(frame)) / 256;
        const a = [2]f32{ @sin(phase * 159), @cos(phase * 101) };
        const b = [2]f32{ @sin(phase * 201), @cos(phase * 131) };
        const sum = autoMix(a, b, 0.5, 1);
        for (a, b, sum) |left, right, value| {
            try std.testing.expect(@abs(value) <= 1);
            try std.testing.expectApproxEqAbs((left + right) * 0.5, value, 1e-7);
        }
        try std.testing.expectEqual(a, autoMix(a, b, 0, 1));
        try std.testing.expectEqual(b, autoMix(a, b, 1, 1));
    }
    // Even when the mid component is hot, the side undergoes only the fade.
    const stereo = autoMix(.{ 1.0, 0.2 }, .{ 0.9, 0.9 }, 0.5, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), stereo[0] - stereo[1], 1e-7);
}

/// Two copies of a riff can be anywhere between independent and identical.
/// Track stereo power and covariance together so identical signals stay at
/// unity and unrelated signals retain equal power. Never invert a phase null.
pub const MatchedFade = struct {
    power_a: f32 = 0,
    power_b: f32 = 0,
    cross: f32 = 0,
    peak_gain: f32 = 1,

    pub fn apply(self: *MatchedFade, a: [2]f32, b: [2]f32, progress: f32, volume: f32, rate: u32) [2]f32 {
        if (progress <= 0 or progress >= 1) {
            self.* = .{};
            return autoMix(a, b, progress, volume);
        }
        const sample_rate: f32 = @floatFromInt(rate);
        const alpha = 1 / (0.05 * sample_rate);
        self.power_a += alpha * (a[0] * a[0] + a[1] * a[1] - self.power_a);
        self.power_b += alpha * (b[0] * b[0] + b[1] * b[1] - self.power_b);
        self.cross += alpha * (a[0] * b[0] + a[1] * b[1] - self.cross);

        const t = smoothProgress(progress);
        const left = @sqrt(1 - t);
        const right = @sqrt(t);
        const target = (1 - t) * self.power_a + t * self.power_b;
        const predicted = target + 2 * left * right * self.cross;
        const scale = if (target > 1e-12) @sqrt(target / @max(target * 0.75, predicted)) else 1;
        var sum: [2]f32 = undefined;
        for (&sum, a, b) |*v, x, y| v.* = (left * x + right * y) * scale * volume;
        const peak = @max(@abs(sum[0]), @abs(sum[1]));
        self.peak_gain = @min(1, self.peak_gain + 1 / (0.018 * sample_rate));
        if (peak > 1) self.peak_gain = @min(self.peak_gain, 1 / peak);
        for (&sum) |*v| v.* *= self.peak_gain;
        return sum;
    }
};

test "matched fade preserves coherent stereo and independent power" {
    var coherent: MatchedFade = .{};
    var independent: MatchedFade = .{};
    const a = [2]f32{ 0.6, -0.3 };
    const b = [2]f32{ 0.3, 0.6 };
    for (0..48001) |i| {
        const p = @as(f32, @floatFromInt(i)) / 48000;
        const same = coherent.apply(a, a, p, 1, 48000);
        for (same, a) |v, original| try std.testing.expectApproxEqAbs(original, v, 0.00001);
        const result = independent.apply(a, b, p, 1, 48000);
        try std.testing.expectApproxEqAbs(@as(f32, 0.45), result[0] * result[0] + result[1] * result[1], 0.00001);
    }
}

test "matched fade bounds peaks and cannot amplify an antiphase null" {
    var fade: MatchedFade = .{};
    for (0..4800) |_| _ = fade.apply(.{ 1, 0 }, .{ 0, 1 }, 0.4, 1, 48000);
    const peak = fade.apply(.{ 1, 0.5 }, .{ 1, 0.5 }, 0.5, 1, 48000);
    try std.testing.expect(peak[0] <= 1 and peak[0] > 0.99);
    try std.testing.expectApproxEqAbs(peak[0] / 2, peak[1], 0.00001);
    const null_mix = fade.apply(.{ 1, 0 }, .{ -1, 0 }, 0.5, 1, 48000);
    try std.testing.expectEqual(@as(f32, 0), null_mix[0]);
}
