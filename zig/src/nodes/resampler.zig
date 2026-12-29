const std = @import("std");

const filter_radius = 24;
const taps = 2 * filter_radius;
const phases = 512;
pub const capacity = 16384;

fn writable(input_frame: u64, position: u64, output_rate: u32) usize {
    const first_needed = (position / output_rate) -| (filter_radius - 1);
    return @intCast(capacity -| (input_frame -| first_needed));
}

fn makeWeights(a: std.mem.Allocator, input_rate: u32, output_rate: u32) ![][taps]f32 {
    if (input_rate == 0 or output_rate == 0) return error.InvalidSampleRate;
    const weights = try a.alloc([taps]f32, phases);
    const cutoff = @min(@as(f64, 1), @as(f64, @floatFromInt(output_rate)) /
        @as(f64, @floatFromInt(input_rate))) * 0.94;
    for (weights, 0..) |*phase, index| {
        const fraction = @as(f64, @floatFromInt(index)) / phases;
        var sum: f32 = 0;
        for (phase, 0..) |*weight, tap| {
            const x = @as(f64, @floatFromInt(tap)) - filter_radius + 1 - fraction;
            const angle = std.math.pi * x * cutoff;
            const window = 0.42 + 0.5 * @cos(std.math.pi * x / filter_radius) + 0.08 * @cos(2 * std.math.pi * x / filter_radius);
            const sinc = if (@abs(angle) < 1e-12) 1 else @sin(angle) / angle;
            weight.* = @floatCast(cutoff * sinc * window);
            sum += weight.*;
        }
        for (phase) |*weight| weight.* /= sum;
    }
    return weights;
}

/// Rational rate conversion on the pull path. All scratch and normalized
/// windowed-sinc coefficients are allocated and computed during setup.
pub fn Resampler(comptime channels: usize) type {
    return struct {
        const Self = @This();
        pub const Sample = [channels]f32;
        pub const radius = filter_radius;

        a: std.mem.Allocator,
        ratios: [2]u32,
        weights: [][taps]f32,
        buffer: []Sample,
        input_frame: u64 = 0,
        position: u64 = 0,

        pub fn init(a: std.mem.Allocator, input_rate: u32, output_rate: u32) !Self {
            const weights = try makeWeights(a, input_rate, output_rate);
            errdefer a.free(weights);
            return .{ .a = a, .ratios = .{ input_rate, output_rate }, .weights = weights, .buffer = try a.alloc(Sample, capacity) };
        }

        pub fn destroy(self: *Self) void {
            self.a.free(self.weights);
            self.a.free(self.buffer);
        }
        pub fn reset(self: *Self) void {
            self.input_frame = 0;
            self.position = 0;
        }
        pub fn writableFrames(self: *const Self) usize {
            return writable(self.input_frame, self.position, self.ratios[1]);
        }
        pub fn put(self: *Self, sample: Sample) bool {
            if (self.writableFrames() == 0) return false;
            self.buffer[@intCast(self.input_frame % capacity)] = sample;
            self.input_frame += 1;
            return true;
        }
        pub fn next(self: *Self) ?Sample {
            const base = self.position / self.ratios[1];
            if (base + radius >= self.input_frame) return null;
            const phase: usize = @intCast((self.position % self.ratios[1]) * phases / self.ratios[1]);
            const start: i64 = @as(i64, @intCast(base)) - radius + 1;
            const Vector = @Vector(channels, f32);
            var sample: Vector = @splat(0);
            for (self.weights[phase], 0..) |weight, i| {
                const index = start + @as(i64, @intCast(i));
                if (index < 0) continue;
                const source: Vector = self.buffer[@intCast(@as(u64, @intCast(index)) % capacity)];
                sample += source * @as(Vector, @splat(weight));
            }
            self.position += self.ratios[0];
            return sample;
        }
    };
}

/// A shared rational cursor preserves phase across every channel without
/// padding interleaved wide layouts to a compile-time SIMD width.
pub const Interleaved = struct {
    channels: usize,
    ratios: [2]u32,
    weights: [][taps]f32,
    history: []f32,
    input_frame: u64 = 0,
    position: u64 = 0,

    pub fn init(a: std.mem.Allocator, input_rate: u32, output_rate: u32, channels: usize) !Interleaved {
        if (channels == 0) return error.InvalidChannelCount;
        const history_size = try std.math.mul(usize, capacity, channels);
        const weights = try makeWeights(a, input_rate, output_rate);
        errdefer a.free(weights);
        return .{
            .channels = channels,
            .ratios = .{ input_rate, output_rate },
            .weights = weights,
            .history = try a.alloc(f32, history_size),
        };
    }

    pub fn reset(self: *Interleaved) void {
        self.input_frame = 0;
        self.position = 0;
    }

    pub fn writableFrames(self: *const Interleaved) usize {
        return writable(self.input_frame, self.position, self.ratios[1]);
    }
    pub fn push(self: *Interleaved) ?[]f32 {
        if (self.writableFrames() == 0) return null;
        const at: usize = @intCast(self.input_frame % capacity);
        self.input_frame += 1;
        return self.history[at * self.channels ..][0..self.channels];
    }

    /// False means there is no interpolated frame yet; true may be PCM silence.
    pub fn next(self: *Interleaved, out: []f32) bool {
        const base = self.position / self.ratios[1];
        if (out.len != self.channels or base + filter_radius >= self.input_frame) return false;
        @memset(out, 0);
        const phase: usize = @intCast((self.position % self.ratios[1]) * phases / self.ratios[1]);
        const start: i64 = @as(i64, @intCast(base)) - filter_radius + 1;
        for (self.weights[phase], 0..) |weight, i| {
            const index = start + @as(i64, @intCast(i));
            if (index < 0) continue;
            const at: usize = @intCast(@as(u64, @intCast(index)) % capacity);
            const source = self.history[at * self.channels ..][0..self.channels];
            for (out, source) |*sample, input| sample.* += input * weight;
        }
        self.position += self.ratios[0];
        return true;
    }
};
