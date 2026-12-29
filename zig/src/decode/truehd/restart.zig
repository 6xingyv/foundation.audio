// SPDX-License-Identifier: Apache-2.0
// Modified Zig adaptation for foundation.audio; see NOTICE for upstream sources.
const std = @import("std");
const au = @import("access_unit.zig");

pub const Error = au.Error || error{ UnknownRestartWord, RestartIntegrity, InvalidChannelRange, InvalidChannelPermutation, RestartSyntax };

pub const Mode = enum(u14) {
    legacy_noise = 0x31ea,
    layered_noise = 0x31eb,
    extended_matrix = 0x31ec,
};

/// Decoded initialization state at the first block of a coded substream.
/// This does not return residuals or a claim about authored PCM lanes.
pub const Restart = struct {
    mode: Mode,
    output_timing: u16,
    first_coded_channel: u4,
    last_coded_channel: u4,
    last_matrix_channel: u4,
    dither_shift: u4,
    dither_seed: u23,
    max_shift: u4,
    max_lsbs: u5,
    max_bits: u5,
    error_protect: bool,
    prior_lossless_check: u8,
    hires_output_timing_bit: bool,
    drc_gain: ?i9 = null,
    drc_time: ?u3 = null,
    matrix_to_output: [16]u4,
    next_bit: usize,

    pub fn outputChannels(self: Restart) usize {
        return 1 + @as(usize, self.last_matrix_channel);
    }
};

/// Reads the restart header when present in the first block. Provide the
/// segment bytes from the validated access-unit directory; the packet stays
/// borrowed. Timing uses its wrapping codec clock, not the container PTS.
pub fn firstBlock(segment: []const u8, stream: au.StreamInfo) Error!?Restart {
    var r: au.Reader = .{ .bytes = segment };
    if (!try r.flag() or !try r.flag()) return null;
    const start = r.position;
    const tag = try r.read(14);
    const mode: Mode = switch (tag) {
        0x31ea => .legacy_noise,
        0x31eb => .layered_noise,
        0x31ec => .extended_matrix,
        else => return error.UnknownRestartWord,
    };
    var out: Restart = .{
        .mode = mode,
        .output_timing = try r.read(16),
        .first_coded_channel = try r.read(4),
        .last_coded_channel = try r.read(4),
        .last_matrix_channel = try r.read(4),
        .dither_shift = try r.read(4),
        .dither_seed = try r.read(23),
        .max_shift = try r.read(4),
        .max_lsbs = try r.read(5),
        .max_bits = try r.read(5),
        .error_protect = false,
        .prior_lossless_check = 0,
        .hires_output_timing_bit = false,
        .matrix_to_output = @splat(0),
        .next_bit = 0,
    };
    if (out.first_coded_channel > 1 + @as(usize, out.last_coded_channel) or
        out.last_coded_channel > out.last_matrix_channel or
        (out.mode == .legacy_noise and out.last_matrix_channel > 13)) return error.InvalidChannelRange;
    if ((try r.read(5)) != out.max_bits) return error.RestartSyntax;
    out.error_protect = try r.flag();
    out.prior_lossless_check = try r.read(8);
    out.hires_output_timing_bit = try r.flag();
    try r.skip(2);
    const heavy = try r.flag();
    if (heavy and stream.flags & 0x2000 != 0) {
        out.drc_gain = @bitCast(try r.read(9));
        out.drc_time = try r.read(3);
    } else try r.skip(12);
    var seen: u16 = 0;
    for (out.matrix_to_output[0..out.outputChannels()]) |*position| {
        const destination = try r.read(6);
        if (destination > out.last_matrix_channel) return error.InvalidChannelPermutation;
        const bit = @as(u16, 1) << @as(u4, @intCast(destination));
        if (seen & bit != 0) return error.InvalidChannelPermutation;
        seen |= bit;
        position.* = @intCast(destination);
    }

    const last = r.position;
    const expected_crc = try r.read(8);
    var bits: au.Reader = .{ .bytes = segment, .position = start, .limit = last };
    var crc: u8 = 0;
    while (bits.remaining() != 0) {
        const bit = try bits.read(1);
        crc = ((crc << 1) ^ (if (crc & 0x80 != 0) @as(u8, 0x1d) else 0)) ^ bit;
    }
    if (crc != expected_crc) return error.RestartIntegrity;
    out.next_bit = r.position;
    return out;
}

test "first block truthfully distinguishes absent and truncated restart header" {
    const info = au.StreamInfo{ .sample_rate = 48000, .substreams = 4, .flags = 0, .extended_substream_info = 0, .substream_info = 0x80 };
    try std.testing.expectEqual(@as(?Restart, null), try firstBlock(&.{0x80}, info));
    try std.testing.expectError(error.Truncated, firstBlock(&.{0xc0}, info));
}
