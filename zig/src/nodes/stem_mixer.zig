const std = @import("std");

const graph = @import("../graph/graph.zig");

pub const StemMixer = struct {
    gain: [4]std.atomic.Value(u32) = @splat(.init(@bitCast(@as(f32, 1)))),

    pub fn process(self: *StemMixer, b: graph.Block) void {
        @memset(b.outputs[0], .{ 0, 0 });
        for (b.inputs, &self.gain) |stem, *gain| {
            const level: f32 = @bitCast(gain.load(.acquire));
            for (stem, b.outputs[0]) |pcm, *out| {
                out[0] += pcm[0] * level;
                out[1] += pcm[1] * level;
            }
        }
    }
};
