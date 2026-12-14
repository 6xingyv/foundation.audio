const std = @import("std");

pub fn gain(db: f32) f32 {
    return if (std.math.isFinite(db)) std.math.pow(f32, 10, std.math.clamp(db, -60, 24) / 20) else 1;
}

pub const Ramp = struct {
    value: f32 = 1,
    target: f32 = 1,
    remaining: u64 = 0,
    pub fn set(self: *Ramp, target: f32, frames: u64) void {
        self.target = target;
        self.remaining = frames;
        if (frames == 0) self.value = target;
    }
    pub fn next(self: *Ramp) f32 {
        if (self.remaining > 0) {
            self.value += (self.target - self.value) / @as(f32, @floatFromInt(self.remaining));
            self.remaining -= 1;
        }
        return self.value;
    }
};

test "ramp reaches its target at the specified frame" {
    var ramp: Ramp = .{};
    ramp.set(0, 4);
    for (0..4) |_| _ = ramp.next();
    try std.testing.expectEqual(@as(f32, 0), ramp.value);
}
