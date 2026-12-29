// SPDX-License-Identifier: Apache-2.0
// Modified Zig adaptation for foundation.audio; see NOTICE for upstream sources.
const std = @import("std");
const au = @import("access_unit.zig");
const rh = @import("restart.zig");
const dither = @import("dither.zig").table;

/// Reconstruct the 0x31EC fourth presentation from its constituent
/// substreams. Only its own matrix and remap produce output. An output sample lane is not an object until bound to a supported,
/// genuine metadata scene with matching format and time.
pub const Error = rh.Error || error{
    NoFourthPresentation,
    NeedRestart,
    MissingLayer,
    InvalidLayerRange,
    UnsupportedMatrixMode,
    UnsupportedBlockProtection,
    StreamChanges,
    OutputDiscontinuity,
    BadBlockSize,
    BadFilter,
    BadHuffman,
    BadMatrix,
    BadSegmentTail,
    SegmentIntegrity,
    SampleOverflow,
    LosslessIntegrity,
};
pub const max_samples = 160;
pub const max_channels = 16;
pub const Row = [max_channels]i32;

pub const Pcm = struct {
    channel_count: usize,
    count: usize,
    sample_rate: u32,
    codec_output_timing: u16,
    rows: [max_samples]Row = undefined,
};

const Filter = struct {
    order: usize = 0,
    q: u4 = 0,
    coeff: [8]i32 = @splat(0),
    state: [8]i32 = @splat(0),
};

const Channel = struct {
    a: Filter = .{},
    b: Filter = .{},
    huff_offset: i32 = 0,
    huff_type: u2 = 0,
    huff_lsbs: u5 = 24,
    quant: u4 = 0,
    shift: i4 = 0,
};

const Matrix = struct {
    destination: u4 = 0,
    frac: u4 = 0,
    shift: i5 = 0,
    bypass: u2 = 0,
    scale: u4 = 0,
    mask: u16 = 0,
    coefficient: [16]i32 = @splat(0),
    delta_bits: u4 = 0,
    delta_precision: u2 = 0,
    delta: [16]i32 = @splat(0),
};

pub const Decoder = struct {
    layers: [4]Layer = @splat(.{}),
    first_layer: ?usize = null,

    pub fn reset(self: *Decoder) void {
        self.* = .{};
    }

    /// Lower presentations contribute unmatrixed predictor output, not
    /// speaker PCM. Keep each predictor and its own block sizes across AUs.
    /// The declared dependencies form a contiguous suffix of the directory.
    pub fn decode(self: *Decoder, unit: *const au.Unit, out: *Pcm) Error!void {
        errdefer self.reset();
        if (!unit.stream.hasFourthPresentation()) return error.NoFourthPresentation;
        const start = 3 - @as(usize, unit.stream.extended_substream_info);
        if (self.first_layer) |first| {
            if (start != first) return error.StreamChanges;
        } else self.first_layer = start;
        var first_channel: usize = 0;
        var timing: ?u16 = null;
        for (start..4) |i| {
            const layer = &self.layers[i];
            try layer.decodeSegment(unit, i, first_channel, out);
            if (timing) |t| {
                if (t != out.codec_output_timing) return error.OutputDiscontinuity;
            }
            timing = out.codec_output_timing;
            first_channel = @as(usize, layer.header.?.last_coded_channel) + 1;
        }
    }
};

const Layer = struct {
    header: ?rh.Restart = null,
    sample_rate: u32 = 0,
    block_size: usize = 8,
    channels: [16]Channel = @splat(.{}),
    matrices: [16]Matrix = @splat(.{}),
    matrix_count: usize = 0,
    guards: u8 = 0xff,
    seed: u23 = 0,
    lossless: u32 = 0,
    next_timing: ?u16 = null,

    fn decodeSegment(self: *Layer, unit: *const au.Unit, index: usize, first_channel: usize, out: *Pcm) Error!void {
        const segment = unit.segment(index) orelse return error.MissingLayer;
        const protected = unit.segment_crc_mask & (@as(u4, 1) << @as(u2, @intCast(index))) != 0;
        if (protected) try verifySegment(segment);
        var bits: au.Reader = .{ .bytes = if (protected) segment[0 .. segment.len - 2] else segment };
        const final = index == 3;
        const au_samples: usize = switch (unit.stream.sample_rate) {
            44100, 48000 => 40,
            88200, 96000 => 80,
            176400, 192000 => 160,
            else => return error.StreamChanges,
        };
        const initial_rate = self.sample_rate;
        if (initial_rate != 0 and unit.stream.sample_rate != initial_rate) return error.StreamChanges;
        self.sample_rate = unit.stream.sample_rate;
        var decoded: usize = 0;
        var output_count: usize = 0;
        var timing: u16 = self.next_timing orelse 0;
        var random: [256]i32 = undefined;
        const random_count: usize = switch (au_samples) {
            40 => 64,
            80 => 128,
            160 => 256,
            else => unreachable,
        };
        while (true) {
            if (try bits.flag()) {
                if (try bits.flag()) {
                    // This narrow path admits restart at the AU boundary.
                    if (decoded != 0) return error.OutputDiscontinuity;
                    const restart = (try rh.firstBlock(bits.bytes, unit.stream)).?;
                    if (final and restart.mode != .extended_matrix) return error.UnsupportedMatrixMode;
                    if (restart.first_coded_channel != first_channel or restart.last_coded_channel != restart.last_matrix_channel)
                        return error.InvalidLayerRange;
                    if (restart.error_protect) return error.UnsupportedBlockProtection;
                    if (self.next_timing) |expected| {
                        if (restart.output_timing != expected) return error.OutputDiscontinuity;
                        const fold: u8 = @truncate(self.lossless ^ (self.lossless >> 8) ^ (self.lossless >> 16) ^ (self.lossless >> 24));
                        if (final and fold != restart.prior_lossless_check) return error.LosslessIntegrity;
                        if (self.header.?.last_matrix_channel != restart.last_matrix_channel) return error.StreamChanges;
                    }
                    timing = restart.output_timing;
                    self.* = .{ .header = restart, .sample_rate = self.sample_rate, .seed = restart.dither_seed };
                    bits.position = restart.next_bit;
                }
                try self.parameters(&bits, au_samples);
            }
            const restart = self.header orelse return error.NeedRestart;
            const width = restart.outputChannels();
            if (restart.first_coded_channel != first_channel) return error.InvalidLayerRange;
            output_count = width;
            if (final and decoded == 0) {
                for (random[0..random_count]) |*value| {
                    const seed_index = self.seed >> 15;
                    value.* = dither[seed_index];
                    self.seed = (self.seed << 8) ^ seed_index ^ (seed_index << 5);
                }
            }
            if (self.block_size > au_samples - decoded) return error.BadBlockSize;
            const rows = out.rows[decoded..][0..self.block_size];
            var bypass: [max_samples]Row = undefined;
            const side = bypass[0..self.block_size];
            for (rows, side) |*row, *low| {
                if (first_channel == 0) row.* = @splat(0);
                low.* = @splat(0);
                for (self.matrices[0..self.matrix_count], 0..) |m, i| low[i] = @intCast(try bits.uniform(m.bypass));
                for (self.channels[first_channel..width], row[first_channel..width]) |*ch, *sample| {
                    if (ch.huff_lsbs > restart.max_lsbs) return error.BadHuffman;
                    sample.* = try decorrelate(ch, try residual(ch.*, &bits), restart.mode == .extended_matrix);
                }
            }
            if (final) try self.rematrix(rows, side, width, decoded, au_samples, random[0..random_count]);
            if (final) for (rows) |*row| {
                var presented: Row = @splat(0);
                for (row[0..width], 0..) |sample, i| {
                    const shift = self.channels[i].shift;
                    const value: i32 = if (shift < 0) sample >> @as(u5, @intCast(-@as(i5, shift))) else sample << @as(u5, @intCast(shift));
                    if (value < -8388608 or value > 8388607) return error.SampleOverflow;
                    self.lossless ^= (@as(u32, @bitCast(value)) & 0xffffff) << @as(u5, @truncate(i & 7));
                    presented[restart.matrix_to_output[i]] = value;
                }
                row.* = presented;
            };
            decoded += self.block_size;
            if (try bits.flag()) break;
        }
        if (decoded != au_samples) return error.BadBlockSize;
        self.next_timing = timing +% @as(u16, @intCast(au_samples));
        const needed_pad = (16 - bits.position % 16) % 16;
        if (try bits.uniform(@intCast(needed_pad)) != 0) return error.BadSegmentTail;
        var discard: usize = 0;
        if (bits.remaining() == 32) {
            if ((try bits.read(18)) != 0x348d3) return error.BadSegmentTail;
            const has_discard = try bits.flag();
            const tail = try bits.read(13);
            if (has_discard) {
                if (tail >= decoded) return error.BadSegmentTail;
                discard = tail;
            } else if (tail != 0x1234) return error.BadSegmentTail;
        }
        if (bits.remaining() != 0) return error.BadSegmentTail;
        out.channel_count = output_count;
        out.count = decoded - discard;
        out.sample_rate = unit.stream.sample_rate;
        out.codec_output_timing = timing;
    }

    fn parameters(self: *Layer, r: *au.Reader, au_samples: usize) Error!void {
        const width = (self.header orelse return error.NeedRestart).outputChannels();
        if (self.guards & 1 != 0 and try r.flag()) self.guards = try r.read(8);
        if (self.guards & 128 != 0 and try r.flag()) {
            self.block_size = try r.read(9);
            if (self.block_size < 8 or self.block_size > au_samples or self.block_size % 8 != 0) return error.BadBlockSize;
        }
        if (self.guards & 64 != 0 and try r.flag()) try self.matrixParameters(r, width);
        if (self.guards & 32 != 0 and try r.flag()) {
            for (self.channels[0..width]) |*ch| {
                ch.shift = @bitCast(try r.read(4));
                if (ch.shift > @as(i8, self.header.?.max_shift)) return error.SampleOverflow;
            }
        }
        if (self.guards & 16 != 0 and try r.flag()) {
            for (self.channels[0..width]) |*ch| ch.quant = try r.read(4);
        }
        for (self.channels[self.header.?.first_coded_channel..width]) |*ch| {
            if (!try r.flag()) continue;
            if (self.guards & 8 != 0 and try r.flag()) try readFilter(r, &ch.a, false);
            if (self.guards & 4 != 0 and try r.flag()) try readFilter(r, &ch.b, true);
            if (ch.a.order + ch.b.order > 8 or
                (ch.a.order != 0 and ch.b.order != 0 and ch.a.q != ch.b.q)) return error.BadFilter;
            if (self.guards & 2 != 0 and try r.flag()) ch.huff_offset = try r.signed(15);
            ch.huff_type = try r.read(2);
            ch.huff_lsbs = try r.read(5);
        }
    }

    fn matrixParameters(self: *Layer, r: *au.Reader, width: usize) Error!void {
        const mode = self.header.?.mode;
        if (mode != .extended_matrix) {
            // A lower presentation's own speaker matrix is not applied. Its
            // bypass bits still precede each row of coded residuals.
            self.matrix_count = try r.read(4);
            const terms = width + @as(usize, if (mode == .legacy_noise) 2 else 0);
            for (self.matrices[0..self.matrix_count]) |*m| {
                m.destination = try r.read(4);
                m.frac = try r.read(4);
                if (m.destination >= width or m.frac > 14) return error.BadMatrix;
                m.bypass = try r.read(1);
                for (0..terms) |_| {
                    if (try r.flag()) try r.skip(2 + @as(usize, m.frac));
                }
                if (mode == .layered_noise) try r.skip(4);
            }
            return;
        }
        if (try r.flag()) {
            if (try r.flag()) {
                self.matrix_count = 1 + @as(usize, try r.read(4));
                for (self.matrices[0..self.matrix_count]) |*m| {
                    m.destination = try r.read(4);
                    m.frac = try r.read(4);
                    m.shift = @as(i5, try r.read(3)) - 1;
                    m.bypass = try r.read(2);
                    m.scale = try r.read(4);
                    m.mask = @intCast(try r.uniform(@intCast(width)));
                    if (m.destination >= width or m.frac > 14) return error.BadMatrix;
                }
            }
            for (self.matrices[0..self.matrix_count]) |*m| {
                for (m.coefficient[0..width], 0..) |*c, i| {
                    c.* = if (m.mask & (@as(u16, 1) << @as(u4, @intCast(i))) == 0) 0 else (try r.signed(@as(u5, m.frac) + 2)) << @as(u5, @intCast(18 + @as(i8, m.shift) - @as(i8, m.frac)));
                }
            }
        }
        if (!try r.flag()) {
            for (self.matrices[0..self.matrix_count]) |*m| m.delta = @splat(0);
            return;
        }
        if (!(try r.flag())) return;
        if (try r.flag()) {
            for (self.matrices[0..self.matrix_count]) |*m| {
                m.delta_bits = try r.read(4);
                m.delta_precision = try r.read(2);
            }
        }
        for (self.matrices[0..self.matrix_count]) |*m| {
            const scale = 18 + @as(i8, m.shift) - @as(i8, m.frac) - @as(i8, m.delta_precision);
            for (m.delta[0..width], 0..) |*d, i| {
                d.* = if (m.delta_bits == 0 or m.mask & (@as(u16, 1) << @as(u4, @intCast(i))) == 0) 0 else (try r.signed(@as(u5, m.delta_bits) + 1)) << @as(u5, @intCast(scale));
            }
        }
    }

    fn rematrix(self: *Layer, rows: []Row, bypass: []const Row, width: usize, base: usize, au_samples: usize, random: []const i32) Error!void {
        for (self.matrices[0..self.matrix_count], 0..) |*m, i| {
            const step = self.matrix_count - i;
            const mask = ~((@as(i32, 1) << self.channels[m.destination].quant) - 1);
            for (rows, bypass, base..) |*row, low, frame| {
                var acc: i128 = 0;
                var slope: i128 = 0;
                for (row[0..width], m.coefficient[0..width], m.delta[0..width]) |sample, c, d| {
                    acc += @as(i128, sample) * c;
                    slope += @as(i128, sample) * d;
                }
                if (m.scale != 0) {
                    const noise_at = (step * (2 * frame + 1) + frame) & (random.len - 1);
                    acc += @as(i128, random[noise_at]) << @as(u7, 11 + @as(u7, m.scale));
                }
                acc += (slope >> 18) * frame * ((@as(usize, 1) << 16) / au_samples << 2);
                row[m.destination] = (@as(i32, @truncate(acc >> 18)) & mask) +% low[i];
            }
            if (base + rows.len == au_samples) {
                for (m.coefficient[0..width], m.delta[0..width]) |*c, d| {
                    c.* = std.math.add(i32, c.*, d) catch return error.BadMatrix;
                }
            }
        }
    }
};

fn readFilter(r: *au.Reader, f: *Filter, secondary: bool) Error!void {
    const n = try r.read(4);
    if (n > (if (secondary) @as(u4, 4) else 8)) return error.BadFilter;
    f.order = n;
    if (n == 0) return;
    f.q = try r.read(4);
    const bits = try r.read(5);
    const shift = try r.read(3);
    if (f.q < 8 or bits == 0 or @as(u6, bits) + shift > 16) return error.BadFilter;
    for (f.coeff[0..n]) |*c| {
        c.* = (try r.signed(bits)) << shift;
        if (c.* == -32768) return error.BadFilter;
    }
    if (try r.flag()) {
        if (!secondary) return error.BadFilter;
        const state_bits = try r.read(4);
        const state_shift = try r.read(4);
        for (f.state[0..n]) |*state| {
            state.* = (try r.signed(state_bits)) << state_shift;
            if (state.* < -8388608 or state.* > 8388607) return error.BadFilter;
        }
    }
}

fn residual(channel: Channel, r: *au.Reader) Error!i32 {
    if (channel.quant > channel.huff_lsbs) return error.BadHuffman;
    const n = channel.huff_lsbs - channel.quant;
    const h = channel.huff_type;
    var code: i64 = 0;
    var center: i64 = 0;
    if (h != 0) {
        if (try r.flag()) {
            code = try r.uniform(3 - @as(u5, h));
        } else {
            const positive = try r.flag();
            var zeros: i64 = 0;
            while (!(try r.flag())) {
                zeros += 1;
                if (zeros > 6) return error.BadHuffman;
            }
            code = if (positive) (@as(i64, 1) << @as(u6, 3 - @as(u6, h))) + zeros else -1 - zeros;
        }
        const shift: i8 = @as(i8, n) + 2 - @as(i8, h);
        if (shift >= 0) center = @as(i64, 1) << @as(u6, @intCast(shift));
    } else if (n != 0) {
        center = @as(i64, 1) << @as(u6, n - 1);
    }
    const tail: i64 = try r.uniform(n);
    return @truncate((tail + (code << n) + channel.huff_offset - center) << channel.quant);
}

fn decorrelate(ch: *Channel, value: i32, wide: bool) Error!i32 {
    var acc: i64 = 0;
    for (ch.a.coeff[0..ch.a.order], ch.a.state[0..ch.a.order]) |c, x| acc += @as(i64, c) * x;
    for (ch.b.coeff[0..ch.b.order], ch.b.state[0..ch.b.order]) |c, x| acc += @as(i64, c) * x;
    const predicted = acc >> ch.a.q;
    const mask: i64 = ~((@as(i64, 1) << ch.quant) - 1);
    const a = std.math.cast(i32, value + (predicted & mask)) orelse return error.SampleOverflow;
    const b = std.math.cast(i32, a - predicted) orelse return error.SampleOverflow;
    if (!wide and (a < -8388608 or a > 8388607 or b < -8388608 or b > 8388607)) return error.SampleOverflow;
    // State remains valid if subsequent blocks enable a longer filter.
    std.mem.copyBackwards(i32, ch.a.state[1..], ch.a.state[0..7]);
    std.mem.copyBackwards(i32, ch.b.state[1..], ch.b.state[0..7]);
    ch.a.state[0] = a;
    ch.b.state[0] = b;
    return a;
}

fn verifySegment(s: []const u8) Error!void {
    if (s.len < 2) return error.BadSegmentTail;
    var parity: u8 = 0xa9;
    var crc: u8 = 0xa2;
    for (s[0 .. s.len - 2]) |value| {
        parity ^= value;
        for (0..8) |_| crc = (crc << 1) ^ (if (crc & 0x80 != 0) @as(u8, 0x63) else 0);
        crc ^= value;
    }
    if (s[s.len - 2] != parity or s[s.len - 1] != crc) return error.SegmentIntegrity;
}
