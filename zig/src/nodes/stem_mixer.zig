const std = @import("std");

const graph = @import("../graph/graph.zig");

pub const StemMixer = struct {
    gain: [4]std.atomic.Value(u32) = @splat(.init(@bitCast(@as(f32, 1)))),

    levels: [4]f32 = @splat(1),

    pub fn process(self: *StemMixer, b: graph.Block) void {
        @memset(b.outputs[0], .{ 0, 0 });
        // Sample-rate-scaled 10 ms de-zipper. The same current level continues
        // across consecutive blocks; no delay, allocation or per-sample atomics.
        const step = 1.0 / @max(@as(f32, 1), @as(f32, @floatFromInt(b.format.sample_rate)) * 0.010);
        for (b.inputs[0..4], &self.gain, &self.levels) |stem, *gain, *current| {
            const target: f32 = @bitCast(gain.load(.acquire));
            if (b.discontinuity) current.* = target;
            var level = current.*;
            for (stem, b.outputs[0]) |pcm, *out| {
                level += std.math.clamp(target - level, -step, step);
                out[0] += pcm[0] * level;
                out[1] += pcm[1] * level;
            }
            current.* = level;
        }
        if (b.inputs.len == 6) {
            // Authoritative presentation bypasses all reconstructed stems,
            // including the fallback other-lane gain, at equal graph delay.
            for (b.outputs[0], b.inputs[4], b.inputs[5]) |*output, original, route| {
                if (route[0] < 0) output.* = original;
            }
        }
    }
};
