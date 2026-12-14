const std = @import("std");

/// Rational rate conversion for an asynchronous graph edge. The callback
/// never calls this cursor. Windowed sinc taps are normalized once at setup.
pub fn Resampler(comptime channels: usize) type {
    return struct {
        const Self = @This();
        pub const Sample = [channels]f32;
        pub const radius = 24;
        const taps = 2 * radius;
        const phases = 512;
        const capacity = 16384;

        a: std.mem.Allocator,
        ratios: [2]u32,
        weights: [][taps]f32,
        buffer: []Sample,
        input_frame: u64 = 0,
        position: u64 = 0,

        pub fn init(a: std.mem.Allocator, input_rate: u32, output_rate: u32) !Self {
            if (input_rate == 0 or output_rate == 0) return error.InvalidSampleRate;
            const weights = try a.alloc([taps]f32, phases);
            errdefer a.free(weights);
            const cutoff = @min(@as(f64, 1), @as(f64, @floatFromInt(output_rate)) /
                @as(f64, @floatFromInt(input_rate))) * 0.94;
            for (weights, 0..) |*phase, index| {
                const fraction = @as(f64, @floatFromInt(index)) / phases;
                var sum: f32 = 0;
                for (phase, 0..) |*weight, tap| {
                    const x = @as(f64, @floatFromInt(tap)) - radius + 1 - fraction;
                    const angle = std.math.pi * x * cutoff;
                    const window = 0.42 + 0.5 * @cos(std.math.pi * x / radius) + 0.08 * @cos(2 * std.math.pi * x / radius);
                    const sinc = if (@abs(angle) < 1e-12) 1 else @sin(angle) / angle;
                    weight.* = @floatCast(cutoff * sinc * window);
                    sum += weight.*;
                }
                for (phase) |*weight| weight.* /= sum;
            }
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
        pub fn put(self: *Self, sample: Sample) void {
            self.buffer[@intCast(self.input_frame % capacity)] = sample;
            self.input_frame += 1;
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
