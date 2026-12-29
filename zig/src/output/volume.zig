const std = @import("std");
const Ramp = @import("../nodes/gain.zig").Ramp;

/// An app-only, post-mix attenuator. Only the output render thread owns the ramp.
pub const Volume = struct {
    request: std.atomic.Value(u32) = .init(unity),
    observed: u32 = unity,
    ramp: Ramp = .{},

    const unity: u32 = @bitCast(@as(f32, 1));
    const immediate: u32 = 0x80000000;

    pub fn set(self: *Volume, gain: f32, idle: bool) bool {
        if (!std.math.isFinite(gain) or gain < 0 or gain > 1) return false;
        const bits: u32 = @bitCast(if (gain == 0) @as(f32, 0) else gain);
        self.request.store(bits | (if (idle) immediate else 0), .release);
        return true;
    }

    pub fn apply(self: *Volume, frames: []f32, channels: usize, rate: u32) void {
        const requested = self.request.load(.acquire);
        if (requested != self.observed) {
            const target: f32 = @bitCast(requested & ~immediate);
            if (target != self.ramp.target or requested & immediate != 0)
                self.ramp.set(target, if (requested & immediate == 0) @max(1, rate / 100) else 0);
            self.observed = requested;
        }

        const ramping_frames = @min(self.ramp.remaining, frames.len / channels);
        var i: usize = 0;
        for (0..ramping_frames) |_| {
            const gain = self.ramp.next();
            for (frames[i..][0..channels]) |*sample| sample.* *= gain;
            i += channels;
        }
        if (self.ramp.remaining == 0) self.ramp.value = self.ramp.target;
        if (self.ramp.value == 1) return;
        if (self.ramp.value == 0) {
            @memset(frames[i..], 0);
            return;
        }
        const gain = self.ramp.value;
        for (frames[i..]) |*sample| sample.* *= gain;
    }
};

test "unity preserves samples, attenuation is linked per frame and mute settles exactly" {
    var user: Volume = .{};
    var unchanged = [_]f32{ 0.25, -0.125, 1, -1, 0, 0.75 };
    const original = unchanged;
    user.apply(&unchanged, 6, 48_000);
    try std.testing.expectEqualSlices(f32, &original, &unchanged);
    try std.testing.expect(user.set(0, false));
    var samples: [520 * 6]f32 = @splat(1);
    user.apply(samples[0 .. 120 * 6], 6, 48_000);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), samples[119 * 6], 0.00001);
    user.apply(samples[120 * 6 ..], 6, 48_000);
    for (0..480) |frame| {
        for (1..6) |channel|
            try std.testing.expectEqual(samples[frame * 6], samples[frame * 6 + channel]);
        if (frame > 0) try std.testing.expect(samples[frame * 6] <= samples[(frame - 1) * 6]);
    }
    for (samples[479 * 6 ..]) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try std.testing.expect(user.set(1, false));
    var restore: [481 * 2]f32 = @splat(0.5);
    user.apply(&restore, 2, 48_000);
    try std.testing.expect(restore[0] > 0 and restore[0] < 0.005);
    try std.testing.expectEqual(@as(f32, 0.5), restore[480 * 2]);
}

test "pre-play mute never leaks samples, invalid values do not change the target" {
    var user: Volume = .{};
    try std.testing.expect(user.set(0, true));
    try std.testing.expect(!user.set(std.math.nan(f32), true));
    try std.testing.expect(!user.set(1.1, false));
    try std.testing.expect(!user.set(-0.01, false));
    var samples: [12]f32 = @splat(std.math.nan(f32));
    user.apply(&samples, 2, 44_100);
    for (samples) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
}
