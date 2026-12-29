const graph = @import("../graph/graph.zig");
const std = @import("std");
const presentation = @import("program_presentation.zig");

const frequencies = [_]f32{ 60, 230, 910, 3600, 14000 };

const Band = struct {
    b0: f32 = 1,
    b1: f32 = 0,
    b2: f32 = 0,
    a1: f32 = 0,
    a2: f32 = 0,
    z1: [2]f32 = .{ 0, 0 },
    z2: [2]f32 = .{ 0, 0 },

    fn peaking(hz: f32, gain_db: f32, rate: u32) Band {
        if (gain_db == 0) return .{};
        const a = std.math.pow(f32, 10, gain_db / 40);
        const omega = 2 * std.math.pi * hz / @as(f32, @floatFromInt(rate));
        const alpha = @sin(omega) / 2;
        const middle = -2 * @cos(omega);
        const a0 = 1 + alpha / a;
        return .{
            .b0 = (1 + alpha * a) / a0,
            .b1 = middle / a0,
            .b2 = (1 - alpha * a) / a0,
            .a1 = middle / a0,
            .a2 = (1 - alpha / a) / a0,
        };
    }

    fn apply(self: *Band, sample: f32, channel: usize) f32 {
        const output = self.b0 * sample + self.z1[channel];
        self.z1[channel] = self.b1 * sample - self.a1 * output + self.z2[channel];
        self.z2[channel] = self.b2 * sample - self.a2 * output;
        return output;
    }
};

pub const Equalizer = struct {
    // Zero bypasses all processing. Enabled profiles encode five signed gains as gain + 12.
    settings: u32 = 0,
    rate: u32 = 0,
    bands: [frequencies.len]Band = @splat(.{}),
    headroom: f32 = 1,

    pub fn configure(self: *Equalizer, settings: u32, rate: u32) void {
        if (self.settings == settings and self.rate == rate) return;
        self.settings = settings;
        self.rate = rate;
        if (settings == 0) return;
        var boost: f32 = 0;
        for (frequencies, 0..) |frequency, index| {
            const shift: u5 = @intCast(index * 5);
            const gain = @as(f32, @floatFromInt(@min((settings >> shift) & 31, 24))) - 12;
            if (frequency < @as(f32, @floatFromInt(rate)) / 2) {
                self.bands[index] = Band.peaking(frequency, gain, rate);
                boost += @max(gain, 0);
            } else self.bands[index] = .{};
        }
        self.headroom = std.math.pow(f32, 10, -boost / 20);
    }

    pub fn reset(self: *Equalizer) void {
        for (&self.bands) |*band| {
            band.z1 = .{ 0, 0 };
            band.z2 = .{ 0, 0 };
        }
    }

    pub fn apply(self: *Equalizer, sample: f32, channel: usize) f32 {
        var output = sample * self.headroom;
        for (&self.bands) |*band| output = band.apply(output, channel);
        return output;
    }
};

pub const Filter = struct {
    equalizer: Equalizer = .{},
    settings: *const std.atomic.Value(u32),
    equalizer_reset_pending: bool = false,
    input_identity: u32 = 0,

    pub fn process(self: *Filter, b: graph.Block) void {
        const settings = self.settings.load(.acquire);
        self.equalizer.configure(settings, b.format.sample_rate);
        if (settings == 0) {
            @memcpy(b.outputs[0], b.inputs[0]);
            return;
        }
        for (b.inputs[0], b.inputs[1], b.outputs[0], 0..) |input, control, *output, i| {
            if (b.inputs.len == 3) {
                const identity = presentation.laneIdentity(b.inputs[2][i][1]);
                if (self.input_identity != identity) {
                    self.input_identity = identity;
                    self.equalizer_reset_pending = true;
                }
            }
            if (control[0] != 0 or self.equalizer_reset_pending) {
                self.equalizer.reset();
                self.equalizer_reset_pending = false;
            }
            output.* = .{
                self.equalizer.apply(input[0], 0),
                self.equalizer.apply(input[1], 1),
            };
        }
    }
};
