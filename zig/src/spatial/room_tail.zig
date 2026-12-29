const std = @import("std");
const Ramp = @import("../nodes/gain.zig").Ramp;

/// Shared target only. Each software binaural path owns its own delay history.
pub const Strength = struct {
    bits: std.atomic.Value(u32) = .init(0),

    pub fn set(self: *Strength, value: f32) void {
        const safe: f32 = if (std.math.isFinite(value)) std.math.clamp(value, 0, 1) else 0;
        self.bits.store(@bitCast(safe), .monotonic);
    }

    pub fn get(self: *const Strength) f32 {
        return @bitCast(self.bits.load(.monotonic));
    }
};

const Delay = struct {
    samples: []f32,
    cursor: usize = 0,

    fn read(self: *const Delay, age: usize) f32 {
        return if (age < self.samples.len) 0 else self.samples[self.cursor];
    }

    fn push(self: *Delay, value: f32) void {
        self.samples[self.cursor] = if (@abs(value) > 1e-20) value else 0;
        self.cursor += 1;
        if (self.cursor == self.samples.len) self.cursor = 0;
    }

    fn diffuse(self: *Delay, age: usize, sample: f32) f32 {
        const output = self.read(age) - 0.61 * sample;
        self.push(sample + 0.61 * output);
        return output;
    }
};

/// Synthetic small-room return, not a measured BRIR. Two allpasses per ear
/// scatter the excitation before an eight-line damped feedback network.
/// No direct signal in the return, no buffering/attenuation of the dry path.
pub const Tail = struct {
    storage: []f32,
    lines: [8]Delay = undefined,
    scatter: [4]Delay = undefined,
    feedback: [8]f32 = undefined,
    low: [8]f32 = @splat(0),
    damping: f32,
    object_room: bool = false,
    high_feedback: [8]f32 = @splat(0),
    age: usize = 0,
    ramp: Ramp = .{ .value = 0, .target = 0 },
    ramp_frames: u32,
    strength: *const Strength,
    next_frame: ?u64 = null,

    pub fn init(a: std.mem.Allocator, rate: u32, strength: *const Strength) !Tail {
        return initMode(a, rate, strength, false);
    }

    pub fn initMode(a: std.mem.Allocator, rate: u32, strength: *const Strength, object_room: bool) !Tail {
        if (rate < 8000 or rate > 384000) return error.InvalidRoomRate;
        const fs: f32 = @floatFromInt(rate);
        // Object reflections arrive through ~40 ms. Overlap their end, not the direct attack.
        const delays_us = if (object_room) [_]u32{ 32630, 34730, 36890, 39130, 41210, 43770, 46410, 49490, 2030, 3290, 2530, 3810 } else [_]u32{ 13230, 15170, 17890, 19130, 22210, 24770, 28410, 31490, 2030, 3290, 2530, 3810 };
        var lengths: [delays_us.len]usize = undefined;
        var total: usize = 0;
        for (delays_us, &lengths) |us, *length| {
            length.* = @intCast((@as(u64, rate) * us + 500000) / 1000000);
            total += length.*;
        }
        var self: Tail = .{
            .storage = try a.alloc(f32, total),
            .strength = strength,
            .object_room = object_room,
            .damping = @exp(-2 * std.math.pi * (if (object_room) @as(f32, 2700) else 5400) / fs),
            .ramp_frames = rate / 50,
        };
        var start: usize = 0;
        for (lengths, 0..) |n, i| {
            const delay: Delay = .{ .samples = self.storage[start..][0..n] };
            if (i < 8) {
                self.lines[i] = delay;
                // -60 dB in ~300 ms at low frequencies, faster at high frequencies.
                self.feedback[i] = @exp(-6.907755 * @as(f32, @floatFromInt(n)) / (0.30 * fs));
                if (object_room) {
                    // Shelving loss per delay length. LF RT60 340 ms, HF target 155 ms.
                    const duration = @as(f32, @floatFromInt(n)) / fs;
                    self.feedback[i] = @exp(-6.907755 * duration / 0.34);
                    self.high_feedback[i] = @exp(-6.907755 * duration / 0.155);
                }
            } else self.scatter[i - 8] = delay;
            start += n;
        }
        return self;
    }

    pub fn deinit(self: *Tail, a: std.mem.Allocator) void {
        a.free(self.storage);
    }

    pub fn reset(self: *Tail) void {
        // A line is only read after a full turn of writes. No callback memset
        // of the delay buffers on seek, route switch or a completed fade-out.
        self.age = 0;
        self.low = @splat(0);
        self.ramp.set(0, 0);
        self.next_frame = null;
    }

    pub fn process(self: *Tail, stereo: []f32, first_frame: u64, muted: bool) void {
        if (self.next_frame) |expected| if (first_frame != expected) self.reset();
        const target = if (muted) 0 else self.strength.get();
        if (target != self.ramp.target) self.ramp.set(target, self.ramp_frames);
        if (target == 0 and self.ramp.remaining == 0) return;
        self.next_frame = first_frame +| stereo.len / 2;
        var i: usize = 0;
        while (i < stereo.len) : (i += 2) {
            const wet = self.ramp.next() * 0.16;
            if (target == 0 and self.ramp.remaining == 0) {
                self.reset();
                return;
            }
            const left = self.scatter[1].diffuse(self.age, self.scatter[0].diffuse(self.age, stereo[i]));
            const right = self.scatter[3].diffuse(self.age, self.scatter[2].diffuse(self.age, stereo[i + 1]));
            var paths: [8]f32 = undefined;
            inline for (0..8) |j| {
                const delayed = self.lines[j].read(self.age);
                const low = delayed + self.damping * (self.low[j] - delayed);
                self.low[j] = if (@abs(low) > 1e-20) low else 0;
                paths[j] = if (self.object_room)
                    self.feedback[j] * self.low[j] + self.high_feedback[j] * (delayed - self.low[j])
                else
                    self.low[j];
            }
            // Orthogonal Walsh projections for the two ears and a normalized
            // Hadamard feedback matrix. All loop gains are strictly below one.
            inline for (.{ 1, 2, 4 }) |stride| {
                inline for (0..8) |j| {
                    if ((j & stride) == 0) {
                        const x = paths[j];
                        const y = paths[j + stride];
                        paths[j] = x + y;
                        paths[j + stride] = x - y;
                    }
                }
            }
            const norm = 1.0 / @sqrt(8.0);
            stereo[i] += wet * norm * paths[2];
            stereo[i + 1] += wet * norm * paths[4];
            inline for (0..8) |j| {
                const excitation = if (j % 2 == 0) left else right;
                self.lines[j].push(0.5 * excitation + (if (self.object_room) @as(f32, 1) else self.feedback[j]) * norm * paths[j]);
            }
            self.age +|= 1;
        }
    }
};

test "room leaves dry onset in place, then decorrelates and decays at the selected sample rate" {
    const a = std.testing.allocator;
    var control: Strength = .{};
    control.set(1);
    for ([_]u32{ 8000, 44100, 48000, 96000, 192000, 384000 }) |rate| {
        var tail = try Tail.init(a, rate, &control);
        defer tail.deinit(a);
        const pcm = try a.alloc(f32, rate);
        defer a.free(pcm);
        @memset(pcm, 0);
        pcm[0] = 1;
        pcm[1] = 1;
        tail.process(pcm, 0, false);
        try std.testing.expectEqualSlices(f32, &.{ 1, 1 }, pcm[0..2]);
        var l: f64 = 0;
        var r: f64 = 0;
        var lr: f64 = 0;
        var late: f64 = 0;
        var onset: ?usize = null;
        for (1..pcm.len / 2) |frame| {
            const x: f64 = pcm[frame * 2];
            const y: f64 = pcm[frame * 2 + 1];
            if (onset == null and (x != 0 or y != 0)) onset = frame;
            l += x * x;
            r += y * y;
            lr += x * y;
            if (frame > rate / 4) late += x * x + y * y;
        }
        try std.testing.expect(onset.? >= rate * 13 / 1000 and onset.? < rate * 14 / 1000);
        try std.testing.expect(l > 1e-5 and r > 1e-5 and l + r < 0.1);
        try std.testing.expect(@abs(lr) < 0.4 * @sqrt(l * r));
        try std.testing.expect(late < (l + r) * 0.001);
    }
}

test "room is dry by default, ramps, and never replays stale audio on reset, a timeline jump or re-enable" {
    const a = std.testing.allocator;
    var control: Strength = .{};
    var tail = try Tail.init(a, 48000, &control);
    defer tail.deinit(a);
    var pcm: [4096]f32 = @splat(0);
    pcm[0] = 1;
    tail.process(&pcm, 0, false);
    try std.testing.expectEqual(0, tail.age);
    control.set(std.math.nan(f32));
    try std.testing.expectEqual(0, control.get());
    control.set(2);
    try std.testing.expectEqual(1, control.get());
    tail.process(pcm[0..256], 2048, false);
    try std.testing.expect(tail.ramp.value > 0 and tail.ramp.value < 1);
    tail.reset();
    @memset(&pcm, 0);
    tail.process(&pcm, 2176, false);
    for (pcm) |sample| try std.testing.expectEqual(0, sample);
    pcm[0] = 1;
    tail.process(pcm[0..256], 4224, false);
    pcm[0] = 0;
    tail.process(&pcm, 1000, false);
    for (pcm) |sample| try std.testing.expectEqual(0, sample);
    pcm[1] = 1;
    tail.process(pcm[0..256], 3048, false);
    pcm[1] = 0;
    control.set(0);
    tail.process(pcm[0..256], 3176, false);
    try std.testing.expect(tail.ramp.value > 0 and tail.ramp.value < 1);
    tail.process(&pcm, 3304, false);
    try std.testing.expectEqual(0, tail.age);
    control.set(1);
    @memset(&pcm, 0);
    tail.process(&pcm, 5352, false);
    for (pcm) |sample| try std.testing.expectEqual(0, sample);
}

test "object late return preserves attack, decays and obeys zero strength" {
    var level: Strength = .{};
    const a = std.testing.allocator;
    var tail = try Tail.initMode(a, 48000, &level, true);
    defer tail.deinit(a);
    var x: [48000]f32 = @splat(0);
    x[0] = 1;
    tail.process(&x, 0, false);
    for (x[1..]) |v| try std.testing.expect(v == 0);
    level.set(1);
    tail.process(&x, 0, false);
    var energy: f32 = 0;
    for (x, 0..) |v, i| {
        if (i > 0 and i < 3000) try std.testing.expect(v == 0);
        if (i > 3000) energy += v * v;
        if (i > 43000) try std.testing.expect(@abs(v) < 0.0001);
    }
    try std.testing.expect(energy > 0.00001);
}
