const std = @import("std");
const Stereo = @import("../graph/format.zig").Stereo;

pub const Delay = struct {
    history: []Stereo = &.{},
    scratch: []Stereo = &.{},
    cursor: usize = 0,
    filled: usize = 0,

    pub fn init(a: std.mem.Allocator, frames: usize, capacity: usize) !Delay {
        if (frames == 0) return .{};
        return .{ .history = try a.alloc(Stereo, frames), .scratch = try a.alloc(Stereo, capacity) };
    }

    pub fn process(self: *Delay, samples: []const Stereo) []const Stereo {
        if (self.history.len == 0) return samples;
        const delayed = self.scratch[0..samples.len];
        for (samples, delayed) |sample, *out| {
            out.* = if (self.filled == self.history.len) self.history[self.cursor] else .{ 0, 0 };
            self.history[self.cursor] = sample;
            self.cursor += 1;
            self.filled = @min(self.filled + 1, self.history.len);
            if (self.cursor == self.history.len) self.cursor = 0;
        }
        return delayed;
    }

    pub fn reset(self: *Delay) void {
        self.cursor = 0;
        self.filled = 0;
    }
};
