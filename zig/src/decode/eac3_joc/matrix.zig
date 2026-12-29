//! Retains a bounded TS 103 420 §6 JOC matrix payload and expands its coded
//! coefficient deltas to per-timeslot basis weights for reconstruction.zig.
//! The normative Annex A.1 Huffman tables must be supplied by the caller.
const std = @import("std");
const Bits = @import("carrier.zig").Bits;
const qmf = @import("reconstruction.zig");

const widths = [_][]const u8{
    &.{64},
    &.{ 3, 11, 50 },
    &.{ 1, 2, 6, 14, 41 },
    &.{ 1, 1, 2, 4, 6, 9, 41 },
    &.{ 1, 1, 1, 2, 2, 2, 5, 9, 41 },
    &.{ 1, 1, 1, 1, 2, 2, 3, 3, 4, 5, 12, 29 },
    &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 3, 4, 5, 12, 29 },
    &.{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 4, 5, 6, 7, 16 },
};

const max_bands = 23;
const Coefficients = [qmf.max_input_channels][max_bands]f64;

pub const Tables = struct {
    coarse_full: []const [2]i16,
    fine_full: []const [2]i16,
    coarse_sparse: []const [2]i16,
    fine_sparse: []const [2]i16,
    position_5: []const [2]i16,
    position_7: []const [2]i16,
};

const Row = struct {
    band_index: u3 = 0,
    count: u2 = 0,
    offsets: [2]u6 = @splat(0),
    steep: bool = false,
    sparse: bool = false,
    fine: bool = false,
    points: [2]Coefficients = @splat(@splat(@splat(0))),
};

pub const Frame = struct {
    downmix_index: u3,
    input_count: usize,
    row_count: usize,
    sequence: u10,
    clip_gain: f64,
    rows: [qmf.max_rows]Row = @splat(.{}),

    pub fn parse(data: []const u8, tables: *const Tables, into: *Frame) !void {
        if (data.len > std.math.maxInt(usize) / 8) return error.PayloadTooLarge;
        var reader: Bits = .{ .bytes = data, .end = data.len * 8 };
        const downmix: u3 = @intCast(try reader.read(3));
        const channels: usize = switch (downmix) {
            0, 3 => 5,
            1, 2, 4 => 7,
            else => return error.ReservedDownmix,
        };
        const rows = (try reader.read(6)) + 1;
        if (rows > qmf.max_rows) return error.UnsupportedShape;
        if (try reader.read(3) != 0) return error.UnsupportedExtension;
        const gain_x = try reader.read(3);
        const gain_y: f64 = @floatFromInt(try reader.read(5));
        into.* = .{
            .downmix_index = downmix,
            .input_count = channels,
            .row_count = @intCast(rows),
            .sequence = @intCast(try reader.read(10)),
            .clip_gain = (1 + gain_y / 32) * @exp2(@as(f64, @floatFromInt(gain_x)) - 4),
        };
        for (into.rows[0..into.row_count]) |*row| {
            if (!try reader.flag()) continue;
            row.band_index = @intCast(try reader.read(3));
            row.sparse = try reader.flag();
            row.fine = try reader.flag();
            row.steep = try reader.flag();
            row.count = if (try reader.flag()) 2 else 1;
            if (row.steep) {
                for (row.offsets[0..row.count]) |*offset| offset.* = @as(u6, @intCast(try reader.read(5))) + 1;
                if (row.count == 2 and row.offsets[0] > row.offsets[1]) return error.UnorderedOffsets;
            }
        }
        for (into.rows[0..into.row_count]) |*row| {
            const band_count = widths[row.band_index].len;
            const steps: u16 = if (row.fine) 192 else 96;
            for (row.points[0..row.count]) |*point| {
                if (row.sparse) {
                    const table = if (row.fine) tables.fine_sparse else tables.coarse_sparse;
                    const position_table = if (channels == 5) tables.position_5 else tables.position_7;
                    var selected = @as(usize, @intCast(try reader.read(3)));
                    if (selected >= channels) return error.InvalidSparseChannel;
                    var positions: [max_bands]usize = undefined;
                    positions[0] = selected;
                    for (positions[1..band_count]) |*position| {
                        selected = (selected + try symbol(&reader, position_table, @intCast(channels))) % channels;
                        position.* = selected;
                    }
                    var previous: u16 = 0;
                    for (positions[0..band_count], 0..) |position, band| {
                        const predictor = if (band != 0 and positions[band - 1] == position)
                            previous
                        else if (row.fine) @as(u16, 100) else 50;
                        previous = (predictor + try symbol(&reader, table, steps)) % steps;
                        point[position][band] = coefficient(previous, row.fine);
                    }
                } else {
                    const table = if (row.fine) tables.fine_full else tables.coarse_full;
                    for (point[0..channels]) |*channel| {
                        var previous = steps / 2;
                        for (channel[0..band_count]) |*band| {
                            previous = (previous + try symbol(&reader, table, steps)) % steps;
                            band.* = coefficient(previous, row.fine);
                        }
                    }
                }
            }
        }
        const padding = reader.end - reader.offset;
        if (padding > 7 or try reader.read(@intCast(padding)) != 0) return error.InvalidPadding;
    }

    /// Deliberately limit the scene route to matrix syntax verified against
    /// independent decoder output. Other matrices remain diagnostic only.
    pub fn supportsOrdinaryScene(self: *const Frame) bool {
        if (self.downmix_index != 0 or self.input_count != 5 or self.clip_gain != 1 or
            (self.row_count != 1 and self.row_count != 15)) return false;
        for (self.rows[0..self.row_count]) |*row| {
            if (row.band_index != 0 or row.sparse or row.fine or !row.steep or row.count != 1 or row.offsets[0] != 1) return false;
        }
        return true;
    }

    /// Expands one timeslot using the previous frame's raw final weights.
    /// Output has the current frame clip gain applied; carried state does not.
    pub fn weights(self: *const Frame, previous: []const qmf.Weights, slot: usize, slots: usize, into: []qmf.Weights) !void {
        return self.weightsTimed(previous, null, slot, slots, into);
    }

    /// Observed index-3 receivers blend on a single-precision 24-slot clock.
    /// Availability is per row, since an absent row does not establish history.
    pub fn weightsTimed(self: *const Frame, previous: []const qmf.Weights, available: ?[]const bool, slot: usize, slots: usize, into: []qmf.Weights) !void {
        if (available) |history| if (slots != 24 or history.len != self.row_count) return error.InvalidDimensions;
        if (slots == 0 or slot >= slots or previous.len != self.row_count or into.len != self.row_count)
            return error.InvalidDimensions;
        for (self.rows[0..self.row_count], previous, into, 0..) |*row, *old, *out, ri| {
            out.* = @splat(@splat(0));
            for (out[0..self.input_count], 0..) |*result, channel| {
                var bin: usize = 0;
                for (widths[row.band_index], 0..) |width, band| {
                    for (bin..bin + width) |k| {
                        const start = old[channel][k];
                        const first = row.points[0][channel][band];
                        const second = row.points[1][channel][band];
                        const value = if (row.count == 0) start else if (available) |history|
                            vendorCoefficient(row, slot, if (history[ri]) start else null, first, second)
                        else if (row.steep)
                            (if (slot < row.offsets[0]) start else if (row.count == 2 and slot >= row.offsets[1]) second else first)
                        else if (row.count == 1)
                            linear(start, first, slot + 1, slots)
                        else if (slot < slots / 2)
                            linear(start, first, slot + 1, slots / 2)
                        else
                            linear(first, second, slot - slots / 2 + 1, slots - slots / 2);
                        result[k] = value * self.clip_gain;
                    }
                    bin += width;
                }
            }
        }
    }

    /// Commits unscaled final coefficients after all PCM slots were decoded
    /// successfully. The caller resets history across sequence discontinuity.
    pub fn rowPresent(self: *const Frame, i: usize) bool {
        return self.rows[i].count != 0;
    }

    pub fn finish(self: *const Frame, previous: []qmf.Weights) !void {
        if (previous.len != self.row_count) return error.InvalidDimensions;
        for (self.rows[0..self.row_count], previous) |*row, *out| {
            if (row.count == 0) continue;
            out.* = @splat(@splat(0));
            for (out[0..self.input_count], 0..) |*result, channel| {
                var cursor: usize = 0;
                for (widths[row.band_index], 0..) |width, band| {
                    @memset(result[cursor..][0..width], row.points[row.count - 1][channel][band]);
                    cursor += width;
                }
            }
        }
    }
};

fn vendorCoefficient(row: *const Row, slot: usize, prior: ?f64, first: f64, second: f64) f64 {
    if (row.steep) {
        if (slot + 1 < row.offsets[0]) return prior orelse first;
        if (row.count == 2 and slot + 1 >= row.offsets[1]) return second;
        return first;
    }
    if (row.count == 1) return if (prior) |old| vendorBlend(old, first, slot + 1, 24) else first;
    if (slot < 12) return if (prior) |old| vendorBlend(old, first, slot + 1, 12) else first;
    if (slot == 12) return first;
    return vendorBlend(first, second, slot - 12, 12);
}

fn vendorBlend(previous: f64, current: f64, position: usize, comptime span: f32) f64 {
    const weight = @as(f32, @floatFromInt(position)) * (1.0 / span);
    const before = (1.0 - weight) * @as(f32, @floatCast(previous));
    const after = weight * @as(f32, @floatCast(current));
    return @as(f64, after + before);
}

fn linear(a: f64, b: f64, i: usize, n: usize) f64 {
    return a + @as(f64, @floatFromInt(i)) * (b - a) / @as(f64, @floatFromInt(n));
}

fn coefficient(value: u16, fine: bool) f64 {
    const center: f64 = if (fine) 96 else 48;
    return (@as(f64, @floatFromInt(value)) - center) * 820 / (if (fine) @as(f64, 8192) else 4096);
}

fn symbol(bits: *Bits, table: []const [2]i16, alphabet: u16) !u16 {
    var node: usize = 0;
    for (0..table.len) |_| {
        if (node >= table.len) return error.InvalidTree;
        const edge = table[node][@intFromBool(try bits.flag())];
        if (edge < 0) {
            const value: u16 = @intCast(-@as(i32, edge) - 1);
            if (value >= alphabet) return error.InvalidSymbol;
            return value;
        }
        if (edge == 0) return error.InvalidTree;
        node = @intCast(edge);
    }
    return error.InvalidTree;
}

test "JOC full coefficient decoding, temporal expansion, and prior weight commit" {
    // Compact syntax vector: 5 coded channels, 1 row and one full smooth
    // coarse point. A test-only binary tree decodes bit one to delta 1.
    const binary = [_][2]i16{.{ -1, -2 }};
    const table: Tables = .{
        .coarse_full = &binary,
        .fine_full = &binary,
        .coarse_sparse = &binary,
        .fine_sparse = &binary,
        .position_5 = &binary,
        .position_7 = &binary,
    };
    const good = [_]u8{ 0x0, 0x8, 0x0, 0x6, 0x2, 0x0 };
    var frame: Frame = undefined;
    try Frame.parse(&good, &table, &frame);
    try std.testing.expectEqual(@as(usize, 5), frame.input_count);
    try std.testing.expectEqual(@as(usize, 1), frame.row_count);
    var last: [1]qmf.Weights = @splat(@splat(@splat(0)));
    var result: [1]qmf.Weights = undefined;
    try frame.weights(&last, 0, 24, &result);
    try std.testing.expectApproxEqAbs(coefficient(49, false) / 24, result[0][0][15], 1e-13);
    try std.testing.expectEqual(@as(f64, 0), result[0][1][15]);
    try frame.finish(&last);
    try std.testing.expectEqual(coefficient(49, false), last[0][0][63]);
    try std.testing.expectError(error.InvalidPadding, Frame.parse(&(good ++ [_]u8{0}), &table, &frame));
}
