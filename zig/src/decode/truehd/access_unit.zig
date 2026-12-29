// SPDX-License-Identifier: Apache-2.0
// Modified Zig adaptation for foundation.audio; see NOTICE for upstream sources.
const std = @import("std");

/// TrueHD (FBA) packet inspection only. This code neither synthesizes PCM
/// nor promotes a channel-based FFmpeg fallback to an Atmos presentation.
/// Syntax references: ETSI TS 103 420, FFmpeg mlp_parse/mlpdec,
/// truehdd/truehd access_unit, sync, extra_data, evolution.
pub const Error = error{
    Truncated,
    MalformedAccessUnit,
    MissingMajorSync,
    UnsupportedMlpSyntax,
    UnsupportedSampleRate,
    MajorSyncIntegrity,
    DirectoryIntegrity,
    EvolutionParity,
    InvalidVariableLength,
    ScratchTooSmall,
    TooManyPayloads,
    IntegerOverflow,
    UnsupportedEvolutionVersion,
};

fn word(s: []const u8) u16 {
    return std.mem.readInt(u16, s[0..2], .big);
}

fn nibbleFold(s: []const u8) u4 {
    var folded: u8 = 0;
    for (s) |b| folded ^= b;
    return @truncate(folded ^ (folded >> 4));
}

fn syncCrc(s: []const u8) u16 {
    var crc: u16 = 0;
    for (s) |b| {
        crc ^= @as(u16, b) << 8;
        for (0..8) |_| crc = (crc << 1) ^ (if ((crc & 0x8000) != 0) @as(u16, 0x002d) else 0);
    }
    return crc;
}

pub const Reader = struct {
    bytes: []const u8,
    position: usize = 0,
    limit: ?usize = null,

    pub fn remaining(self: Reader) usize {
        return (self.limit orelse self.bytes.len * 8) - self.position;
    }

    pub fn read(self: *Reader, comptime n: u6) Error!@Int(.unsigned, n) {
        if (self.remaining() < n) return error.Truncated;
        const T = @Int(.unsigned, n);
        var value: u64 = 0;
        for (0..n) |_| {
            const byte = self.bytes[self.position >> 3];
            const bit: u3 = @truncate(7 - (self.position & 7));
            value = (value << 1) | ((byte >> bit) & 1);
            self.position += 1;
        }
        return @as(T, @truncate(value));
    }

    pub fn uniform(self: *Reader, n: u5) Error!u32 {
        if (self.remaining() < n) return error.Truncated;
        var value: u32 = 0;
        for (0..n) |_| value = (value << 1) | (try self.read(1));
        return value;
    }

    pub fn signed(self: *Reader, n: u5) Error!i32 {
        if (n == 0) return 0;
        const shift: u5 = @intCast(@as(u6, 32) - n);
        const word_bits = try self.uniform(n);
        return @as(i32, @bitCast(word_bits << shift)) >> shift;
    }

    pub fn skip(self: *Reader, n: usize) Error!void {
        if (self.remaining() < n) return error.Truncated;
        self.position += n;
    }

    pub fn flag(self: *Reader) Error!bool {
        return (try self.read(1)) != 0;
    }

    /// EMDF's offset-base variable-width integer, with a hard group bound.
    pub fn variable(self: *Reader, comptime width: u5, max_groups: u8) Error!u32 {
        var acc: u32 = 0;
        for (0..max_groups) |_| {
            acc = std.math.add(u32, acc, try self.read(width)) catch return error.IntegerOverflow;
            if (!try self.flag()) return acc;
            if (acc >= (std.math.maxInt(u32) >> width)) return error.IntegerOverflow;
            acc = (acc + 1) << width;
        }
        return error.InvalidVariableLength;
    }
};

pub const FourthMeaning = struct {
    total: usize,
    bed_mask: u17,
    dynamic: usize,
    distribute: bool,
    isf: ?u3,
};

const surround_group = [_]u17{ 0x3, 0x4, 0x8, 0x30, 0xc0, 0x300, 0xc00, 0x3000, 0xc000, 0x10000 };

pub const StreamInfo = struct {
    sample_rate: u32,
    substreams: u8,
    flags: u16,
    extended_substream_info: u2,
    substream_info: u8,
    fourth: ?FourthMeaning = null,

    /// A coded fourth presentation is not proof of discrete authored
    /// objects. Some streams use it only for channel-based immersive PCM.
    pub fn hasFourthPresentation(self: StreamInfo) bool {
        return self.substreams == 4 and (self.substream_info & 0x80) != 0;
    }
};

pub const OamdPayload = struct {
    bytes: []const u8,
    sample_offset: u32,
    duration: ?u32,
    group_id: ?u32,
};

pub const max_oamd_payloads = 8;
pub const Unit = struct {
    consumed: usize,
    input_timing: u16,
    major_sync: bool,
    stream: StreamInfo,
    end_offsets: [4]usize,
    substream_bytes: []const u8,
    segment_crc_mask: u4,
    oamd_storage: [max_oamd_payloads]OamdPayload = undefined,
    count: usize = 0,

    pub fn segment(self: *const Unit, index: usize) ?[]const u8 {
        if (index >= self.stream.substreams) return null;
        return self.substream_bytes[if (index == 0) 0 else self.end_offsets[index - 1]..self.end_offsets[index]];
    }

    pub fn oamd(self: *const Unit) []const OamdPayload {
        return self.oamd_storage[0..self.count];
    }
};

pub const Parser = struct {
    stream: ?StreamInfo = null,

    /// Drop synchronization explicitly after seeks or discontinuities.
    pub fn reset(self: *Parser) void {
        self.stream = null;
    }

    /// Parse exactly the leading access unit. Payload views borrow scratch
    /// until the next use of that storage. Do not use input_timing as a
    /// media PTS: it is a raw 16-bit decoder FIFO timing value.
    pub fn inspect(self: *Parser, bytes: []const u8, scratch: []u8) Error!Unit {
        if (bytes.len < 4) return error.Truncated;
        const total: usize = @as(usize, word(bytes) & 0x0fff) * 2;
        if (total < 8) return error.MalformedAccessUnit;
        if (bytes.len < total) return error.Truncated;
        const packet = bytes[0..total];
        const sync = std.mem.readInt(u32, packet[4..8], .big);
        if (sync == 0xf8726fbb) return error.UnsupportedMlpSyntax;
        const major = sync == 0xf8726fba;
        var at: usize = 4;
        const stream = if (major) try majorSync(packet, &at) else self.stream orelse return error.MissingMajorSync;
        const directory_start = at;

        var ends: [4]usize = @splat(0);
        var previous: usize = 0;
        var crc_mask: u4 = 0;
        for (0..stream.substreams) |i| {
            if (packet.len - at < 2) return error.Truncated;
            const descriptor = word(packet[at..]);
            const nonrestart = descriptor & 0x4000 != 0;
            if (descriptor & 0x2000 != 0) crc_mask |= @as(u4, 1) << @as(u2, @intCast(i));
            if (nonrestart == major) return error.MalformedAccessUnit;
            const end = @as(usize, descriptor & 0x0fff) * 2;
            if (end < previous) return error.MalformedAccessUnit;
            ends[i] = end;
            previous = end;
            const descriptor_size: usize = if (descriptor & 0x8000 != 0) 4 else 2;
            if (packet.len - at < descriptor_size) return error.Truncated;
            at += descriptor_size;
        }
        if ((nibbleFold(packet[0..4]) ^ nibbleFold(packet[directory_start..at])) != 0xf) return error.DirectoryIntegrity;
        if (previous > packet.len - at) return error.MalformedAccessUnit;
        var unit: Unit = .{
            .consumed = total,
            .input_timing = word(packet[2..]),
            .major_sync = major,
            .stream = stream,
            .end_offsets = ends,
            .substream_bytes = packet[at..][0..previous],
            .segment_crc_mask = crc_mask,
        };
        if (stream.flags & 0x1000 != 0)
            try inspectExtra(packet[at + previous ..], scratch, &unit);
        self.stream = stream;
        return unit;
    }
};

fn majorSync(packet: []const u8, at: *usize) Error!StreamInfo {
    const sync = packet[at.*..];
    if (sync.len < 28) return error.Truncated;
    const ext: usize = if (sync[25] & 1 != 0) 2 + 2 * @as(usize, sync[26] >> 4) else 0;
    const n = 28 + ext;
    if (sync.len < n) return error.Truncated;
    if (word(sync[8..]) != 0xb752 or word(sync[10..]) & 0x4000 != 0) return error.MalformedAccessUnit;
    if ((syncCrc(sync[0 .. n - 4]) ^ word(sync[n - 4 ..])) != word(sync[n - 2 ..])) return error.MajorSyncIntegrity;
    const codes: [16]u32 = .{ 48000, 96000, 192000, 0, 0, 0, 0, 0, 44100, 88200, 176400, 0, 0, 0, 0, 0 };
    const rate = codes[sync[4] >> 4];
    if (rate == 0) return error.UnsupportedSampleRate;
    const number = sync[16] >> 4;
    if (number == 0 or number > 4) return error.MalformedAccessUnit;
    at.* += n;
    return .{
        .sample_rate = rate,
        .substreams = number,
        .flags = word(sync[10..]),
        .extended_substream_info = @truncate(sync[16]),
        .substream_info = sync[17],
        .fourth = if (ext > 0 and number == 4 and sync[17] & 0x80 != 0)
            try fourthMeaning(sync[26 .. n - 2])
        else
            null,
    };
}

fn fourthMeaning(bytes: []const u8) Error!FourthMeaning {
    var r: Reader = .{ .bytes = bytes };
    const words = @as(usize, try r.read(4)) + 1;
    r.limit = words * 16;
    if (bytes.len != words * 2) return error.MalformedAccessUnit;
    try r.skip(11); // dialnorm and mix level
    const total = 1 + @as(usize, try r.read(5));
    if (total > 16) return error.MalformedAccessUnit;
    if (try r.flag()) {
        const lfe = try r.flag();
        const bed: usize = @intFromBool(lfe);
        return .{ .total = total, .bed_mask = if (lfe) 0x8 else 0, .dynamic = total - bed, .distribute = false, .isf = null };
    }
    const content = try r.read(4);
    var bed_mask: u17 = 0;
    var distribute = false;
    if (content & 1 != 0) {
        distribute = try r.flag();
        try r.skip(1);
        if (try r.flag()) {
            bed_mask = 0x8;
        } else {
            try r.skip(1);
            const groups = try r.read(10);
            for (surround_group, 0..) |group, i| {
                if (groups & (@as(u10, 1) << @as(u4, @intCast(i))) != 0) bed_mask |= group;
            }
        }
    }
    const isf: ?u3 = if (content & 2 != 0) try r.read(3) else null;
    const dynamic = if (content & 4 != 0) 1 + @as(usize, try r.read(5)) else 0;
    return .{ .total = total, .bed_mask = bed_mask, .dynamic = dynamic, .distribute = distribute, .isf = isf };
}

fn inspectExtra(extra: []const u8, scratch: []u8, result: *Unit) Error!void {
    if (extra.len == 0) return;
    if (extra.len < 2) return error.Truncated;
    const header = word(extra);
    if (header == 0) {
        for (extra[2..]) |v| if (v != 0) return error.MalformedAccessUnit;
        return;
    }
    if (nibbleFold(extra[0..2]) != 0xf) return error.EvolutionParity;
    const len: usize = @as(usize, header & 0xfff) * 2;
    if (len < 3 or extra.len - 2 < len) return error.Truncated;
    for (extra[2 + len ..]) |v| if (v != 0) return error.MalformedAccessUnit;
    const data = extra[2..][0..len];
    const frame_len = word(data) & 0xfff;
    if (frame_len > data.len - 3) return error.Truncated;
    const reserved = data[0] >> 4;
    var parity: u8 = 0xa9 ^ (reserved << 4) ^ reserved;
    for (data[0 .. data.len - 1]) |b| parity ^= b;
    if (parity != data[data.len - 1]) return error.EvolutionParity;

    const frame_end: usize = 2 + @as(usize, frame_len);
    for (data[frame_end .. data.len - 1]) |v| if (v != 0) return error.MalformedAccessUnit;
    if (frame_len != 0) try inspectEvolution(data[2..frame_end], scratch, result);
}

fn inspectEvolution(data: []const u8, scratch: []u8, result: *Unit) Error!void {
    var r: Reader = .{ .bytes = data };
    // ETSI EMDF version 0 is the supported syntax.
    if ((try r.read(2)) != 0) return error.UnsupportedEvolutionVersion;
    if ((try r.read(3)) == 7) _ = try r.variable(3, 10);
    var used: usize = 0;
    while (true) {
        const kind = try r.read(5);
        if (kind == 0) break;
        const offset = if (try r.flag()) try r.variable(11, 2) else null;
        const duration = if (try r.flag()) try r.variable(11, 2) else null;
        const group = if (try r.flag()) try r.variable(2, 16) else null;
        if (try r.flag()) try r.skip(8);
        if (!try r.flag()) {
            const aligned = if (offset == null) try r.flag() else false;
            if (aligned) try r.skip(2);
            if (aligned or offset != null) try r.skip(7);
        }
        const length = try r.variable(8, 4);
        if (length > r.remaining() / 8) return error.Truncated;
        if (kind == 11) {
            if (result.count == max_oamd_payloads) return error.TooManyPayloads;
            if (length > scratch.len - used) return error.ScratchTooSmall;
            const payload = scratch[used..][0..length];
            for (payload) |*b| b.* = try r.read(8);
            result.oamd_storage[result.count] = .{
                .bytes = payload,
                .sample_offset = offset orelse 0,
                .duration = duration,
                .group_id = group,
            };
            result.count += 1;
            used += length;
        } else try r.skip(@as(usize, length) * 8);
    }
    const integrity_bytes = [_]usize{ 0, 1, 4, 16 };
    const primary = integrity_bytes[try r.read(2)];
    const secondary = integrity_bytes[try r.read(2)];
    // Structural only: no proprietary HMAC key is assumed.
    try r.skip((primary + secondary) * 8);
    while (r.remaining() > 0) if (try r.flag()) return error.MalformedAccessUnit;
}

test "reject a minor frame before a sync and malformed lengths" {
    var parser: Parser = .{};
    try std.testing.expectError(error.MissingMajorSync, parser.inspect(&.{ 0, 4, 0, 0, 0, 0, 0, 0 }, &.{}));
    try std.testing.expectError(error.Truncated, parser.inspect(&.{ 0, 8, 0, 0, 0, 0, 0, 0 }, &.{}));
    try std.testing.expectError(error.UnsupportedMlpSyntax, parser.inspect(&.{ 0, 4, 0, 0, 0xf8, 0x72, 0x6f, 0xbb }, &.{}));
}
