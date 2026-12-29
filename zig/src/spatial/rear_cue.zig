const std = @import("std");
const objects = @import("objects.zig");

// Rear P0 cue for the compact KU100 object bank only (48 kHz).
// CIPIC horizontal rear/front median is ~3 dB near 1.1 kHz. Above ear
// level the feature shifts down. Use a smaller peak and fade at the sides.
// One state per emitter BEFORE binaural convolution, so both ears receive
// exactly the same correction. No correction on the diffuse or room sends.
pub const RearCue = struct {
    pub const ringout = 512;
    const k: f32 = 1.0 / 2.35;
    const peak: f32 = 0.2589254; // +2 dB at unity bandpass response
    g: f32 = 0,
    gain: f32 = 0,
    s1: f32 = 0,
    s2: f32 = 0,

    pub fn apply(self: *RearCue, direction: objects.Direction, signal: []f32) void {
        if (signal.len == 0) return;
        const d = objects.normalize(direction);
        const rear = std.math.clamp(-d[0], 0, 1);
        if (rear == 0 and self.gain == 0) {
            self.* = .{};
            return;
        }
        // Fit the shift in polar angle, not azimuth. Avoid extrapolation below
        // ear level and taper to zero overhead. Stable TPT bandpass during motion.
        const z = @max(0, d[2]);
        const lift = std.math.clamp(z / @max(0.0001, @sqrt(rear * rear + z * z)) * 1.41421356, 0, 1);
        const hz = 1120 - 320 * lift;
        const target_g = @tan(std.math.pi * hz / 48000);
        const target_gain = peak * rear;
        if (self.g == 0) {
            self.g = target_g;
            self.gain = target_gain;
        }
        const step = 1.0 / @as(f32, @floatFromInt(signal.len));
        const dg = (target_g - self.g) * step;
        const da = (target_gain - self.gain) * step;
        for (signal) |*sample| {
            self.g += dg;
            self.gain += da;
            const g = self.g;
            const bp = (self.s1 + g * (sample.* - self.s2)) / (1 + g * (g + k));
            const lp = self.s2 + g * bp;
            self.s1 = 2 * bp - self.s1;
            self.s2 = 2 * lp - self.s2;
            sample.* += self.gain * k * bp;
        }
        self.g = target_g;
        self.gain = target_gain;
        if (@abs(self.s1) + @abs(self.s2) < 1e-20) {
            self.s1 = 0;
            self.s2 = 0;
        }
    }
};

fn gainAt(direction: objects.Direction, hz: f32) f32 {
    var cue: RearCue = .{};
    var input: f32 = 0;
    var output: f32 = 0;
    for (0..100) |i| {
        var s: [48]f32 = undefined;
        for (&s, 0..) |*v, j| {
            v.* = @sin(2 * std.math.pi * hz * @as(f32, @floatFromInt(i * 48 + j)) / 48000);
            if (i >= 50) input += v.* * v.*;
        }
        cue.apply(direction, &s);
        if (i >= 50) for (s) |v| {
            output += v * v;
        };
    }
    return 10 * @log10(output / input);
}

test "rear P0 moves down with elevation and leaves forward and overhead directions dry" {
    const rear = objects.Direction{ -1, 0, 0 };
    const high = objects.Direction{ -1, 0, 1 };
    try std.testing.expectApproxEqAbs(@as(f32, 2), gainAt(rear, 1120), 0.03);
    try std.testing.expect(gainAt(high, 800) > gainAt(high, 1120) + 0.6);
    try std.testing.expect(gainAt(rear, 6300) < 0.03);
    for ([_]objects.Direction{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |d| try std.testing.expect(gainAt(d, 1120) == 0);
}
