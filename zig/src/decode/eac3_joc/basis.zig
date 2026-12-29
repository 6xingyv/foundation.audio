//! E-AC-3 JOC reconstruction-basis decoding of a bounded 48 kHz access
//! unit when its canonical decoded PCM and Annex A.1 data are available.
//! This stage deliberately does not label rows as authored or decoded
//! spatial objects. Those labels require separately proven OAMD binding.
const std = @import("std");
const qmf = @import("reconstruction.zig");
const matrix = @import("matrix.zig");
pub const carrier = @import("carrier.zig");

pub const samples_per_unit = 1536;
pub const sample_rate = 48000;
pub const basis_latency_samples = 577;
const slots = samples_per_unit / qmf.bands;
pub const Plane = [samples_per_unit]f64;

pub const Format = struct {
    /// Independent/downmix topology from TS 103 420 Table 47. Channel count
    /// alone can never distinguish the different seven-channel orderings.
    downmix_index: u3,
    input_count: usize,
    row_count: usize,
};

pub const AccessUnit = struct {
    /// Audio planes in the canonical order for this downmix index, not e.g.
    /// an FFmpeg default channel order. Base LFE is not an input plane.
    planes: []const Plane,
    sample_rate_hz: u32,
    downmix_index: u3,
    first_media_frame: u64,
    discontinuity: bool = false,
    observed_matrix_timing: bool = false,
};

pub const Outcome = struct {
    format: Format,
    /// Input media clock. Causal basis samples correspond to media frames
    /// `first_media_frame - delay_samples ...`; the consumer must compensate
    /// or trim initial zero history and handle the final tail.
    first_media_frame: u64,
    delay_samples: usize = basis_latency_samples,
    sequence: u10,
    reset_history: bool,
};

pub const Decoder = struct {
    bank: *const qmf.Bank,
    tables: *const matrix.Tables,
    transform: ?qmf.Decoder = null,
    previous_format: ?Format = null,
    sequence: ?u10 = null,
    next_media_frame: ?u64 = null,
    matrix_available: [qmf.max_rows]bool = @splat(false),
    prior: [qmf.max_rows]qmf.Weights = @splat(@splat(@splat(0))),

    pub fn init(bank: *const qmf.Bank, tables: *const matrix.Tables) Decoder {
        return .{ .bank = bank, .tables = tables };
    }

    pub fn reset(self: *Decoder) void {
        self.transform = null;
        self.previous_format = null;
        self.sequence = null;
        self.next_media_frame = null;
    }

    /// Per-track synchronous decode. `joc_payload` is the exact payload
    /// from the same validated E-AC-3 access unit as `input`. This function
    /// never downmixes or infers a layout; a wrong declared topology is rejected.
    pub fn decode(self: *Decoder, joc_payload: []const u8, input: AccessUnit, output: []Plane) !Outcome {
        var frame: matrix.Frame = undefined;
        try matrix.Frame.parse(joc_payload, self.tables, &frame);
        return self.decodeFrame(&frame, input, output);
    }

    pub fn decodeFrame(self: *Decoder, frame: *const matrix.Frame, input: AccessUnit, output: []Plane) !Outcome {
        const format: Format = .{
            .downmix_index = frame.downmix_index,
            .input_count = frame.input_count,
            .row_count = frame.row_count,
        };
        if (input.sample_rate_hz != sample_rate or input.downmix_index != format.downmix_index or
            input.planes.len != format.input_count or output.len != format.row_count)
            return error.UnsupportedAccessUnit;
        const next_frame = try std.math.add(u64, input.first_media_frame, samples_per_unit);
        for (input.planes) |*plane| for (plane) |value| {
            if (!std.math.isFinite(value)) return error.InvalidPcm;
        };
        const reset_filter = input.discontinuity or
            self.previous_format == null or !std.meta.eql(self.previous_format.?, format) or
            (self.sequence != null and !nextSequence(self.sequence.?, frame.sequence)) or
            (self.next_media_frame != null and self.next_media_frame.? != input.first_media_frame);
        if (reset_filter) {
            self.transform = try qmf.Decoder.init(self.bank, format.input_count, format.row_count);
            self.matrix_available = @splat(false);
            self.prior = @splat(@splat(@splat(0)));
        }
        var inputs: [qmf.max_input_channels]qmf.PcmSlot = undefined;
        var outputs: [qmf.max_rows]qmf.PcmSlot = undefined;
        var weights: [qmf.max_rows]qmf.Weights = undefined;
        for (0..slots) |slot| {
            const first = slot * qmf.bands;
            for (input.planes, inputs[0..format.input_count]) |*from, *to|
                to.* = from[first..][0..qmf.bands].*;
            try frame.weightsTimed(self.prior[0..format.row_count], if (input.observed_matrix_timing)
                self.matrix_available[0..format.row_count]
            else
                null, slot, slots, weights[0..format.row_count]);
            try self.transform.?.step(inputs[0..format.input_count], weights[0..format.row_count], outputs[0..format.row_count]);
            for (outputs[0..format.row_count], output) |*from, *to|
                to[first..][0..qmf.bands].* = from.*;
        }
        try frame.finish(self.prior[0..format.row_count]);
        for (self.matrix_available[0..format.row_count], 0..) |*available, i|
            available.* = available.* or frame.rowPresent(i);
        self.previous_format = format;
        self.sequence = frame.sequence;
        self.next_media_frame = next_frame;
        return .{
            .format = format,
            .first_media_frame = input.first_media_frame,
            .sequence = frame.sequence,
            .reset_history = reset_filter,
        };
    }

    /// Finish exactly the causal QMF delay, then invalidate this sequence.
    /// With no further matrix events the last unscaled coefficients hold.
    /// Native admission is restricted to unity clip gain.
    pub fn drain(self: *Decoder, output: []Plane) !usize {
        const format = self.previous_format orelse return 0;
        if (format.row_count != output.len) return error.InvalidDimensions;
        defer self.reset();
        const zero: [qmf.max_input_channels]qmf.PcmSlot = @splat(@splat(0));
        var slot: [qmf.max_rows]qmf.PcmSlot = undefined;
        var at: usize = 0;
        while (at < basis_latency_samples) {
            try self.transform.?.step(zero[0..format.input_count], self.prior[0..format.row_count], slot[0..format.row_count]);
            const count = @min(qmf.bands, basis_latency_samples - at);
            for (output, slot[0..format.row_count]) |*row, *source| {
                @memcpy(row[at..][0..count], source[0..count]);
            }
            at += count;
        }
        return at;
    }
};

pub fn nextSequence(previous: u10, next: u10) bool {
    if (previous == 1023) return next == 1;
    return next == previous + 1;
}

test "basis decode carries media timestamps, rejects a wrong declared carrier, and clears sequence gaps" {
    const tree = [_][2]i16{.{ -1, -2 }};
    const tables: matrix.Tables = .{
        .coarse_full = &tree,
        .fine_full = &tree,
        .coarse_sparse = &tree,
        .fine_sparse = &tree,
        .position_5 = &tree,
        .position_7 = &tree,
    };
    const joc = [_]u8{ 0, 8, 0, 6, 2, 0 };
    var prototype: [qmf.prototype_len]f32 = @splat(0);
    prototype[0..qmf.bands].* = @splat(1);
    var bank: qmf.Bank = undefined;
    try bank.prepare(&prototype);
    var decoder = Decoder.init(&bank, &tables);
    var inputs: [5]Plane = @splat(@splat(0));
    inputs[0][qmf.bands - 1] = 1;
    var output: [1]Plane = undefined;
    var input: AccessUnit = .{
        .planes = &inputs,
        .sample_rate_hz = sample_rate,
        .downmix_index = 0,
        .first_media_frame = 1234,
    };
    const first = try decoder.decode(&joc, input, &output);
    try std.testing.expect(first.reset_history);
    try std.testing.expectEqual(@as(u64, 1234), first.first_media_frame);
    try std.testing.expectEqual(@as(u10, 1), first.sequence);
    try std.testing.expect(@abs(output[0][0]) > 0.001);
    input.downmix_index = 3; // same channel count, not the same case
    try std.testing.expectError(error.UnsupportedAccessUnit, decoder.decode(&joc, input, &output));
    input.downmix_index = 0;
    input.first_media_frame += samples_per_unit;
    var next = joc;
    next[3] = 10; // sequence 2 at the same metadata flags
    try std.testing.expect(!(try decoder.decode(&next, input, &output)).reset_history);
    input.first_media_frame += samples_per_unit;
    try std.testing.expect((try decoder.decode(&next, input, &output)).reset_history);
}

test "counter rollover bypasses the reserved reset code" {
    try std.testing.expect(nextSequence(1023, 1));
    try std.testing.expect(!nextSequence(1023, 0));
    try std.testing.expect(nextSequence(0, 1));
}
