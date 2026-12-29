//! Numerical complex QMF/reconstruction primitive for ETSI TS 103 420 §7.
//! The caller supplies the specification's 640 prototype coefficients and
//! decoded time-interpolated matrix. This does not parse coded coefficients
//! or prove which output rows correspond to OAMD movement. Samples in and
//! out are 64-sample planar slots; no functions allocate during processing.
const std = @import("std");

pub const bands = 64;
pub const prototype_len = 640;
pub const max_input_channels = 7;
pub const max_rows = 16;
const modulation_len = 2 * bands;

pub const Complex = struct { re: f64 = 0, im: f64 = 0 };
pub const PcmSlot = [bands]f64;
pub const Spectrum = [bands]Complex;
pub const Weights = [max_input_channels][bands]f64;

/// Prepared coefficients are borrowed by Decoder and initialized off its
/// processing path. Keep one shared bank per exact prototype.
pub const Bank = struct {
    prototype: [prototype_len]f64,
    analysis: [bands][modulation_len]Complex,
    synthesis: [modulation_len][bands]Complex,

    pub fn prepare(self: *Bank, prototype: *const [prototype_len]f32) !void {
        for (prototype, &self.prototype) |value, *out| {
            if (!std.math.isFinite(value)) return error.InvalidPrototype;
            out.* = value;
        }
        for (&self.analysis, 0..) |*row, bin| {
            for (row, 0..) |*coefficient, fold| {
                const phase = std.math.pi * (number(bin) + 0.5) * (number(fold) - 0.5) / bands;
                coefficient.* = .{ .re = @cos(phase), .im = @sin(phase) };
            }
        }
        for (&self.synthesis, 0..) |*row, sample| {
            for (row, 0..) |*coefficient, bin| {
                const phase = std.math.pi / 256.0 * (2 * number(bin) + 1) * (2 * number(sample) - 255);
                coefficient.* = .{ .re = @cos(phase) / bands, .im = @sin(phase) / bands };
            }
        }
    }
};

fn number(value: usize) f64 {
    return @floatFromInt(value);
}

const Analysis = struct {
    history: [prototype_len]f64 = @splat(0),

    fn run(self: *Analysis, bank: *const Bank, samples: *const PcmSlot, output: *Spectrum) void {
        std.mem.copyBackwards(f64, self.history[bands..], self.history[0 .. prototype_len - bands]);
        for (0..bands) |i| self.history[i] = samples[bands - 1 - i];
        var folded: [modulation_len]f64 = @splat(0);
        for (0..prototype_len) |i|
            folded[i % modulation_len] += self.history[i] * bank.prototype[i];
        for (output, &bank.analysis) |*bin, *phase| {
            var sum: Complex = .{};
            for (folded, phase) |sample, value| {
                sum.re += sample * value.re;
                sum.im += sample * value.im;
            }
            bin.* = sum;
        }
    }
};

const Synthesis = struct {
    history: [prototype_len * 2]f64 = @splat(0),

    fn run(self: *Synthesis, bank: *const Bank, spectrum: *const Spectrum, output: *PcmSlot) void {
        std.mem.copyBackwards(f64, self.history[modulation_len..], self.history[0 .. prototype_len * 2 - modulation_len]);
        for (self.history[0..modulation_len], &bank.synthesis) |*sample, *phase| {
            var sum: f64 = 0;
            for (spectrum, phase) |value, coefficient|
                sum += value.re * coefficient.re - value.im * coefficient.im;
            sample.* = sum;
        }
        for (output, 0..) |*sample, i| {
            var sum: f64 = 0;
            for (0..prototype_len / bands) |segment| {
                const polyphase = (segment / 2) * 4 + if (segment % 2 == 0) @as(usize, 0) else 3;
                sum += self.history[polyphase * bands + i] * bank.prototype[segment * bands + i];
            }
            sample.* = sum;
        }
    }
};

/// Tracks reconstruction history in one stream. The coefficient row ordinal
/// is explicitly a *basis row*, not an audible object's stable identity.
/// Reformat/reconfigure via init only on a verified stream discontinuity.
pub const Decoder = struct {
    bank: *const Bank,
    input_count: usize,
    row_count: usize,
    analyses: [max_input_channels]Analysis = @splat(.{}),
    syntheses: [max_rows]Synthesis = @splat(.{}),

    pub fn init(bank: *const Bank, inputs: usize, rows: usize) !Decoder {
        if ((inputs != 5 and inputs != 7) or rows == 0 or rows > max_rows)
            return error.UnsupportedShape;
        return .{ .bank = bank, .input_count = inputs, .row_count = rows };
    }

    pub fn reset(self: *Decoder) void {
        self.analyses = @splat(.{});
        self.syntheses = @splat(.{});
    }

    /// Uses one fully interpolated, validated time slot of coefficients. Source
    /// PCM is in canonical full-bandwidth channel order, with LFE excluded.
    /// Invalid dimensions/data are rejected before modifying filter state.
    pub fn step(self: *Decoder, inputs: []const PcmSlot, matrix: []const Weights, rows: []PcmSlot) !void {
        if (inputs.len != self.input_count or matrix.len != self.row_count or rows.len != self.row_count)
            return error.InvalidDimensions;
        for (inputs) |*input| for (input) |value| {
            if (!std.math.isFinite(value)) return error.InvalidPcm;
        };
        for (matrix) |*channels| for (channels[0..inputs.len]) |*channel| for (channel) |value| {
            if (!std.math.isFinite(value)) return error.InvalidCoefficient;
        };
        var spectra: [max_input_channels]Spectrum = undefined;
        for (inputs, self.analyses[0..inputs.len], spectra[0..inputs.len]) |*input, *analysis, *spectrum|
            analysis.run(self.bank, input, spectrum);
        for (matrix, rows, self.syntheses[0..rows.len]) |*channels, *output, *synthesis| {
            var reconstructed: Spectrum = @splat(.{});
            for (channels[0..inputs.len], spectra[0..inputs.len]) |*weights, *bins| {
                for (&reconstructed, weights, bins) |*out, coefficient, bin| {
                    out.re += coefficient * bin.re;
                    out.im += coefficient * bin.im;
                }
            }
            synthesis.run(self.bank, &reconstructed, output);
        }
    }
};

test "QMF matrix routes the selected PCM, does not invent other basis rows, and resets history" {
    // Short prototype for local math/ownership tests only; not an ETSI filter.
    var prototype: [prototype_len]f32 = @splat(0);
    prototype[0..bands].* = @splat(1);
    var bank: Bank = undefined;
    try bank.prepare(&prototype);
    var decoder = try Decoder.init(&bank, 5, 2);
    var inputs: [5]PcmSlot = @splat(@splat(0));
    inputs[2][bands - 1] = 1;
    var matrix: [2]Weights = @splat(@splat(@splat(0)));
    matrix[0][2] = @splat(1);
    var rows: [2]PcmSlot = undefined;
    try decoder.step(&inputs, &matrix, &rows);
    var energy: f64 = 0;
    for (rows[0]) |sample| energy += sample * sample;
    try std.testing.expect(energy > 0.1);
    for (rows[1]) |sample| try std.testing.expectEqual(@as(f64, 0), sample);
    try std.testing.expectError(error.InvalidDimensions, decoder.step(inputs[0..2], &matrix, &rows));
    decoder.reset();
    inputs[2][bands - 1] = 0;
    try decoder.step(&inputs, &matrix, &rows);
    for (rows[0]) |sample| try std.testing.expectEqual(@as(f64, 0), sample);
}
