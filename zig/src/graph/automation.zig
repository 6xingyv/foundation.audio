const std = @import("std");

pub fn smoothProgress(progress: f32) f32 {
    const t = std.math.clamp(progress, 0, 1);
    return std.math.clamp(t * t * t * (10 + t * (6 * t - 15)), 0, 1);
}

pub const Automation = struct {
    start: u64,
    end: u64,
    from: f32,
    to: f32,

    pub fn at(self: Automation, frame: u64) f32 {
        return self.value(frame, false);
    }

    pub fn value(self: Automation, frame: u64, smooth: bool) f32 {
        if (frame < self.start) return self.from;
        if (frame >= self.end or self.end <= self.start) return self.to;
        const weight = @as(f32, @floatFromInt(frame - self.start)) / @as(f32, @floatFromInt(self.end - self.start));
        return self.from + (self.to - self.from) * if (smooth) smoothProgress(weight) else weight;
    }
};
