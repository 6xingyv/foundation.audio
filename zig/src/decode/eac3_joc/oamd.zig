//! Narrow OAMD ordinary dynamic-only metadata path (ETSI TS 103 420 §5).
//! Retains the source room coordinates and per-block timing. Unsupported
//! rendering semantics are rejected, not translated to guessed coordinates.
const std = @import("std");
const wire = @import("carrier.zig");
const Bits = wire.Bits;

const max_total = 16;
const max_blocks = 8;
const sample_offsets = [_]u16{ 8, 16, 18, 24 };
const ramp_durations = [_]u16{ 32, 64, 128, 256, 320, 480, 1000, 1001, 1024, 1600, 1601, 1602, 1920, 2000, 2002, 2048 };

pub const Timing = struct {
    sample_offset: u16 = 0,
    ramp_samples: u16 = 0,
};

pub const Update = struct {
    active: bool = false,
    /// Null encodes the specified negative-infinity gain, not absent data.
    gain_db: ?i16 = null,
    priority: f32 = 0,
    /// OAMD source room coordinates before listener/renderer conversion.
    /// Raw standard codes: unsigned x/y over [0, 62], signed z over [-15, 15].
    room_codes: [3]i16 = .{ 31, 31, 0 },
    /// Width, depth, and height over [0, 31].
    size_codes: [3]u5 = @splat(0),

    pub fn room(self: Update) [3]f32 {
        return .{
            @as(f32, @floatFromInt(@min(self.room_codes[0], 62))) / 62,
            @as(f32, @floatFromInt(@min(self.room_codes[1], 62))) / 62,
            @as(f32, @floatFromInt(self.room_codes[2])) / 15,
        };
    }
};

pub const Metadata = struct {
    has_base_lfe: bool = false,
    total_count: usize = 0,
    block_count: usize = 0,
    timing: [max_blocks]Timing = @splat(.{}),
    updates: [max_total][max_blocks]Update = @splat(@splat(.{})),

    /// OAMD syntax version 0 with one ordinary object-element body only.
    /// Refuses additional trim/extended/alternative metadata, screen anchors,
    /// distances outside the room, custom zones, and channel locks.
    pub fn parse(bytes: []const u8, into: *Metadata) !void {
        try parseElements(bytes, into, null);
    }

    /// Parse the ordinary object element of the deployed variant without
    /// interpreting vendor trim. Its exact bits remain inspectable. This is
    /// an inspection result, not a scene suitable for production playback.
    pub fn inspectObserved(bytes: []const u8, into: *Metadata, trim: *?Bits) !void {
        trim.* = null;
        try parseElements(bytes, into, trim);
    }

    fn parseElements(bytes: []const u8, into: *Metadata, trim: ?*?Bits) !void {
        if (bytes.len > std.math.maxInt(usize) / 8) return error.PayloadTooLarge;
        var bits: Bits = .{ .bytes = bytes, .end = bytes.len * 8 };
        if (try bits.read(2) != 0) return error.UnsupportedVersion;
        const total = (try bits.read(5)) + 1;
        if (total > max_total) return error.UnsupportedPopulation;
        if (!try bits.flag()) return error.UnsupportedBedOrIsf;
        const lfe = try bits.flag();
        if (try bits.flag()) return error.UnsupportedElements;
        const n: usize = @intCast(try bits.read(4));
        if (n < 1 or n > @as(usize, if (trim == null) 1 else 2)) return error.UnsupportedElements;
        var object_body: ?Bits = null;
        for (0..n) |_| {
            const id = try bits.read(4);
            const body_len: usize = @intCast(try bits.variable(4, 4) + 1);
            const body: Bits = .{ .bytes = bytes, .offset = bits.offset, .end = bits.offset + body_len * 8 };
            try bits.skip(body_len * 8);
            switch (id) {
                1 => {
                    if (object_body != null) return error.UnsupportedElements;
                    object_body = body;
                },
                2 => {
                    const opaque_body = trim orelse return error.UnsupportedElements;
                    if (opaque_body.* != null) return error.UnsupportedElements;
                    opaque_body.* = body;
                },
                else => return error.UnsupportedElements,
            }
        }
        try finishPadding(&bits);
        var object = object_body orelse return error.UnsupportedElements;
        _ = try object.flag(); // discard_unknown
        const offset: u16 = switch (try object.read(2)) {
            0 => 0,
            1 => sample_offsets[@intCast(try object.read(2))],
            2 => @intCast(try object.read(5)),
            else => return error.ReservedField,
        };
        const blocks: usize = @intCast((try object.read(3)) + 1);
        into.* = .{
            .has_base_lfe = lfe,
            .total_count = @intCast(total),
            .block_count = blocks,
        };
        for (into.timing[0..blocks], 0..) |*time, block| {
            const factor: u16 = @intCast(try object.read(6));
            const ramp: u16 = switch (try object.read(2)) {
                0 => 0,
                1 => 512,
                2 => 1536,
                3 => if (try object.flag()) ramp_durations[@intCast(try object.read(4))] else @intCast(try object.read(11)),
                else => unreachable,
            };
            time.* = .{ .sample_offset = offset + 32 * factor, .ramp_samples = ramp };
            if (block != 0 and time.sample_offset < into.timing[block - 1].sample_offset)
                return error.UnorderedTiming;
        }
        if (!try object.flag() and try object.read(5) != 0) return error.ReservedField;
        for (into.updates[0..into.total_count], 0..) |*updates, index| {
            const is_lfe = lfe and index == 0;
            for (updates[0..blocks], 0..) |*record, block| {
                const last: Update = if (block == 0) .{} else updates[block - 1];
                const previous_object_gain: ?i16 = if (index == 0) 0 else into.updates[index - 1][block].gain_db;
                record.active = !try object.flag();
                const basic_status: u2 = if (!record.active) 0 else if (block == 0) 1 else @intCast(try object.read(2));
                switch (basic_status) {
                    0 => {},
                    2 => {
                        record.gain_db = last.gain_db;
                        record.priority = last.priority;
                    },
                    1, 3 => {
                        const mask = if (basic_status == 1) @as(u64, 3) else try object.read(2);
                        record.gain_db = if (mask & 2 == 0) last.gain_db else switch (try object.read(2)) {
                            0 => 0,
                            1 => null,
                            2 => gainCode(@intCast(try object.read(6))),
                            3 => previous_object_gain,
                            else => unreachable,
                        };
                        record.priority = if (mask & 1 == 0) last.priority else if (try object.flag()) 1 else @as(f32, @floatFromInt(try object.read(5))) / 32;
                    },
                }
                const render_status: u2 = if (!record.active or is_lfe) 0 else if (block == 0) 1 else @intCast(try object.read(2));
                switch (render_status) {
                    0 => {},
                    2 => {
                        record.room_codes = last.room_codes;
                        record.size_codes = last.size_codes;
                    },
                    1, 3 => {
                        const mask = if (render_status == 1) @as(u64, 15) else try object.read(4);
                        record.room_codes = last.room_codes;
                        record.size_codes = last.size_codes;
                        if (mask & 8 != 0) {
                            if (block != 0 and try object.flag()) {
                                for (&record.room_codes, 0..) |*axis, j| {
                                    const delta: i3 = @bitCast(@as(u3, @intCast(try object.read(3))));
                                    axis.* = if (j == 2) std.math.clamp(axis.* + delta, -15, 15) else std.math.clamp(axis.* + delta, 0, 62);
                                }
                            } else {
                                const x: i16 = @intCast(try object.read(6));
                                const y: i16 = @intCast(try object.read(6));
                                const positive = try object.flag();
                                const z: i16 = @intCast(try object.read(4));
                                record.room_codes = .{ x, y, if (positive) z else -z };
                            }
                            if (try object.flag()) return error.UnsupportedDistance;
                        }
                        if (mask & 4 != 0) {
                            const horizontal = try object.read(3);
                            const elevation = try object.flag();
                            if (horizontal != 0 or !elevation) return error.UnsupportedZones;
                        }
                        if (mask & 2 != 0) switch (try object.read(2)) {
                            0 => record.size_codes = @splat(0),
                            1 => record.size_codes = @splat(@as(u5, @intCast(try object.read(5)))),
                            2 => for (&record.size_codes) |*axis| {
                                axis.* = @intCast(try object.read(5));
                            },
                            else => return error.ReservedField,
                        };
                        if (mask & 1 != 0 and try object.flag()) return error.UnsupportedScreenAnchor;
                        if (try object.flag()) return error.UnsupportedChannelLock;
                    },
                }
                if (try object.flag()) return error.UnsupportedAdditionalObjectData;
            }
        }
        try finishPadding(&object);
    }
};

fn gainCode(code: u6) i16 {
    return if (code <= 14) 15 - @as(i16, code) else 14 - @as(i16, code);
}

fn finishPadding(bits: *Bits) !void {
    while (bits.offset < bits.end) {
        if (try bits.flag()) return error.InvalidPadding;
    }
}

pub const Dynamic = struct {
    /// Carrier-local decoded identity. It is not recovered authored identity.
    basis_row: usize,
    oamd_total_index: usize,
    updates: []const Update,
};

/// Binds only the ordinary normative case: exact same carrier, single first
/// Base LFE plus all-dynamic entries, and validated matching populations. The
/// caller is responsible for establishing same access unit of basis + metadata,
/// having parsed addbsi complexity and retaining the matching Base LFE PCM.
/// Positional coordinates remain source-room data, not renderer directions.
pub fn bindOrdinary(pair: wire.Pair, scratch: []u8, oamd: *Metadata, complexity_index: u8, has_matching_base_lfe: bool, rows: usize, into: []Dynamic) !void {
    if (pair.classification != .normative or !has_matching_base_lfe)
        return error.UnprovenBinding;
    try Metadata.parse(try pair.oamd.copy(scratch), oamd);
    if (!oamd.has_base_lfe) return error.UnprovenBinding;
    if (rows == 0 or rows >= max_total or rows + 1 != oamd.total_count or oamd.total_count != complexity_index or into.len != rows or oamd.block_count == 0)
        return error.PopulationMismatch;
    for (into, 0..) |*entry, row| {
        entry.* = .{
            .basis_row = row,
            .oamd_total_index = row + 1,
            .updates = oamd.updates[row + 1][0..oamd.block_count],
        };
    }
}

test "ordinary dynamic-only header/metadata retains position and only admits proved Base LFE shape" {
    const bytes = [_]u8{ 0x3, 0x84, 0x58, 0x0, 0x4, 0x42, 0xf8, 0x10, 0x8, 0x0 };
    var metadata: Metadata = undefined;
    try Metadata.parse(&bytes, &metadata);
    try std.testing.expect(metadata.has_base_lfe);
    try std.testing.expectEqual(@as(usize, 2), metadata.total_count);
    try std.testing.expectEqual(@as(usize, 1), metadata.block_count);
    try std.testing.expect(metadata.updates[1][0].active);
    try std.testing.expectEqual(@as(?i16, 0), metadata.updates[1][0].gain_db);
    const payload: wire.Payload = .{ .bytes = &bytes, .bit_offset = 0, .len = bytes.len };
    const pair: wire.Pair = .{ .oamd = payload, .joc = payload, .group_id = 1, .classification = .normative };
    var rows: [1]Dynamic = undefined;
    var scratch: [bytes.len]u8 = undefined;
    try std.testing.expectError(error.UnprovenBinding, bindOrdinary(pair, &scratch, &metadata, 2, false, 1, &rows));
    try std.testing.expectError(error.PopulationMismatch, bindOrdinary(pair, &scratch, &metadata, 1, true, 1, &rows));
    try bindOrdinary(pair, &scratch, &metadata, 2, true, 1, &rows);
    try std.testing.expectEqual(@as(usize, 1), rows[0].oamd_total_index);
    try std.testing.expectEqual(@as(usize, 0), rows[0].basis_row);
}
