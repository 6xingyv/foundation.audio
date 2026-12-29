// SPDX-License-Identifier: Apache-2.0
// Modified Zig adaptation for foundation.audio; see NOTICE for upstream sources.
const std = @import("std");
const au = @import("access_unit.zig");

/// Version-0 OAMD program and authored object block metadata.
/// Reference: truehdd/oamd 55d8679e, Apache-2.0; workflow/timing checked
/// against LibTrueHD 75d20900, MIT, and ETSI TS 103 420 clause 5.3.
/// This module parses data, not PCM or a mapping from PCM lanes to objects.
pub const max_objects = 159;
pub const max_blocks = 8;
const max_beds = 9;
const minus_inf: i8 = -128;

pub const Error = au.Error || error{
    UnsupportedOamdVersion,
    UnsupportedIsfIndex,
    UnsupportedObjectSize,
    ReservedOffset,
    ProgramCountMismatch,
    InvalidElementOrder,
    DuplicateObjectElement,
    DuplicateTrimElement,
};

pub const Program = struct {
    bed_distributed: bool = false,
    beds: [max_beds]u17 = @splat(0),
    beds_len: usize = 0,
    bed_count: usize = 0,
    isf_index: ?u3 = null,
    isf_count: usize = 0,
    dynamic_count: usize = 0,

    pub fn supportsIndependentMapping(self: *const Program) bool {
        // Reject ISF, multiple/distributed beds; an authored PCM provider
        // still must independently prove its lanes match these identities.
        return self.isf_index == null and self.beds_len <= 1 and !self.bed_distributed;
    }
};

pub const Update = struct {
    sample: u64,
    ramp_samples: u16,
};

pub const Element = struct {
    active: bool = false,
    gain_db: i8 = minus_inf,
    priority: f32 = 0,
    /// Authored OAMD room coordinates; not already listener-relative.
    position: [3]f32 = .{ 0.5, 0.5, 0 },
    size: [3]f32 = @splat(0),
    distance: ?f32 = null,
    zone: u3 = 0,
    elevation: bool = true,
    screen_factor: ?f32 = null,
    depth_factor: f32 = 0.25,
    snap: bool = false,

    pub fn gain(self: Element) f32 {
        if (self.gain_db == minus_inf) return 0;
        return std.math.pow(f32, 10, @as(f32, @floatFromInt(self.gain_db)) / 20);
    }

    /// Right-handed SOFA axes: +X front, +Y left, +Z up.
    /// Does not apply screen-distance, zones, priority, or listener pose.
    pub fn listenerAxes(self: Element) [3]f32 {
        return .{
            1 - 2 * self.position[1],
            1 - 2 * self.position[0],
            self.position[2],
        };
    }
};

/// The nine target configurations retain their authored order. Do not
/// conflate a missing control, renderer-default, explicit off or 0 dB.
pub const Trim = struct {
    warp_mode: u2,
    reserved: u2,
    global_mode: u2,
    configurations: [9]Configuration = @splat(.absent),
    per_object: bool = false,
    bypass: [max_objects]bool = @splat(false),

    pub const Configuration = union(enum) {
        absent,
        renderer_default,
        disabled,
        custom: struct {
            center_db: ?f32 = null,
            surround_db: ?f32 = null,
            height_db: ?f32 = null,
            top_bottom_balance: ?f32 = null,
            listener_balance: ?f32 = null,
        },
    };

    const gain_db = [_]f32{ 6, 3, 1.5, 0.75, -0.75, -1.5, -3, -4.5, -6, -7.5, -9, -10.5, -12, -13.5, -15, -36 };

    fn balance(r: *au.Reader) !f32 {
        const sign: f32 = if (try r.flag()) 1 else -1;
        return sign * @as(f32, @floatFromInt(@as(u5, try r.read(4)) + 1)) / 16;
    }

    fn read(r: *au.Reader, count: usize) Error!Trim {
        var trim: Trim = .{
            .warp_mode = try r.read(2),
            .reserved = try r.read(2),
            .global_mode = try r.read(2),
        };
        if (trim.global_mode == 2) {
            for (&trim.configurations) |*config| {
                if (try r.flag()) {
                    config.* = .renderer_default;
                } else if (try r.flag()) {
                    config.* = .disabled;
                } else {
                    const present = try r.read(5);
                    config.* = .{ .custom = .{
                        .center_db = if (present & 1 != 0) gain_db[try r.read(4)] else null,
                        .surround_db = if (present & 2 != 0) gain_db[try r.read(4)] else null,
                        .height_db = if (present & 4 != 0) gain_db[try r.read(4)] else null,
                        .top_bottom_balance = if (present & 8 != 0) try balance(r) else null,
                        .listener_balance = if (present & 16 != 0) try balance(r) else null,
                    } };
                }
            }
        }
        trim.per_object = try r.flag();
        if (trim.per_object) {
            for (trim.bypass[0..count]) |*bypass| bypass.* = try r.flag();
        }
        return trim;
    }
};

pub const Metadata = struct {
    program: Program = .{},
    object_count: usize = 0,
    update_count: usize = 0,
    /// Known/unknown element IDs are preserved in the original raw payload.
    seen_tags: u16 = 0,
    alternate: bool = false,
    trim: ?Trim = null,
    divergence_present: bool = false,
    updates: [max_blocks]Update = undefined,
    elements: [max_objects * max_blocks]Element = undefined,

    /// This identity is the authored OAMD element ordinal within a
    /// presentation/epoch. The mux supplies a stable stream/epoch identity.
    /// It does not grant a mapping to unverified decoded PCM channels.
    pub fn element(self: *const Metadata, ordinal: usize, block: usize) ?*const Element {
        if (ordinal >= self.object_count or block >= self.update_count) return null;
        return &self.elements[ordinal * max_blocks + block];
    }
};

const standard_bed_bits = [_]u17{
    0x00003, 0x00004, 0x00008, 0x00030, 0x000c0, 0x00300, 0x00c00, 0x03000, 0x0c000, 0x10000,
};
const isf_objects = [_]u8{ 4, 8, 10, 14, 15, 30 };
const ramp_table = [_]u16{ 32, 64, 128, 256, 320, 480, 1000, 1001, 1024, 1600, 1601, 1602, 1920, 2000, 2002, 2048 };
const distance_table = [_]f32{ 1.1, 1.3, 1.6, 2, 2.5, 3.2, 4, 5, 6.3, 7.9, 10, 12.6, 15.8, 20, 25.1, 50.1 };

fn extendedCount(r: *au.Reader) Error!usize {
    const base = try r.read(5);
    return @as(usize, base) + 1 + if (base == 31) @as(usize, try r.read(7)) else 0;
}

fn program(r: *au.Reader, count: usize) Error!Program {
    var result: Program = .{};
    if (try r.flag()) {
        if (try r.flag()) {
            result.beds[0] = 0x8;
            result.beds_len = 1;
            result.bed_count = 1;
        }
        result.dynamic_count = count - result.bed_count;
        return result;
    }

    const mask = try r.read(4);
    if (mask & 1 != 0) {
        result.bed_distributed = try r.flag();
        result.beds_len = if (try r.flag()) 2 + @as(usize, try r.read(3)) else 1;
        for (result.beds[0..result.beds_len]) |*bed| {
            if (try r.flag()) {
                bed.* = 0x8;
            } else if (try r.flag()) {
                const group = try r.read(10);
                for (standard_bed_bits, 0..) |bit, i| {
                    if ((group >> @as(u4, @intCast(i))) & 1 != 0) bed.* |= bit;
                }
            } else bed.* = try r.read(17);
            result.bed_count += @popCount(bed.*);
        }
    }
    if (mask & 2 != 0) {
        const index = try r.read(3);
        if (index >= isf_objects.len) return error.UnsupportedIsfIndex;
        result.isf_index = index;
        result.isf_count = isf_objects[index];
    }
    if (mask & 4 != 0) result.dynamic_count = try extendedCount(r);
    if (mask & 8 != 0) try r.skip((@as(usize, try r.read(4)) + 1) * 8);
    if (result.bed_count + result.isf_count + result.dynamic_count != count) return error.ProgramCountMismatch;
    return result;
}

/// Use the actual PCM presentation's first media sample. Do not pass the
/// packet's input_timing word. Source time base/rate conversion belongs to
/// the caller; returned times are on this stream's decoded sample axis.
/// Parse errors invalidate output; do not present partially filled metadata.
pub fn parse(payload: au.OamdPayload, access_unit_first_sample: u64, output: *Metadata) Error!void {
    var r: au.Reader = .{ .bytes = payload.bytes };
    if ((try r.read(2)) != 0) return error.UnsupportedOamdVersion;
    const count = try extendedCount(&r);
    output.object_count = count;
    output.program = try program(&r, count);
    output.update_count = 0;
    output.seen_tags = 0;
    output.trim = null;
    output.divergence_present = false;
    output.alternate = try r.flag();
    const raw_count = try r.read(4);
    const n = @as(usize, raw_count) + if (raw_count == 15) @as(usize, try r.read(5)) else 0;
    const base = std.math.add(u64, access_unit_first_sample, payload.sample_offset) catch return error.IntegerOverflow;
    for (0..n) |_| {
        const kind = try r.read(4);
        const length = (@as(usize, try r.variable(4, 4)) + 1) * 8;
        if (length > r.remaining()) return error.Truncated;
        const end = r.position + length;
        output.seen_tags |= @as(u16, 1) << kind;
        var element_reader = r;
        element_reader.limit = end;
        const alternative = if (output.alternate) try element_reader.read(4) else 0;
        _ = try element_reader.flag(); // discard_unknown_element
        // Non-primary alternate representations remain raw; don't mix
        // their updates into the primary authored object sequence.
        if (alternative == 0) switch (kind) {
            1 => {
                if (output.update_count != 0) return error.DuplicateObjectElement;
                try parseObjectElement(&element_reader, base, output);
            },
            2 => {
                if (output.trim != null) return error.DuplicateTrimElement;
                output.trim = try Trim.read(&element_reader, count);
            },
            5 => {
                if (output.update_count == 0) return error.InvalidElementOrder;
                try parsePrecision(&element_reader, output);
            },
            else => {},
        };
        r.position = end;
    }
}

fn parseObjectElement(r: *au.Reader, base: u64, output: *Metadata) Error!void {
    const sample_offset: u32 = switch (try r.read(2)) {
        0 => 0,
        1 => ([_]u32{ 8, 16, 18, 24 })[try r.read(2)],
        2 => try r.read(5),
        3 => return error.ReservedOffset,
    };
    const blocks = 1 + @as(usize, try r.read(3));
    output.update_count = blocks;
    for (output.updates[0..blocks]) |*update| {
        const block_offset: u64 = @as(u64, try r.read(6)) * 32;
        const due = std.math.add(u64, base, sample_offset + block_offset) catch return error.IntegerOverflow;
        const ramp: u16 = switch (try r.read(2)) {
            0 => 0,
            1 => 512,
            2 => 1536,
            3 => if (try r.flag()) ramp_table[try r.read(4)] else try r.read(11),
        };
        update.* = .{ .sample = due, .ramp_samples = ramp };
    }
    if (!try r.flag()) try r.skip(5);
    var prior_gain: [max_blocks]i8 = @splat(0);
    for (0..output.object_count) |ordinal| {
        var preceding: Element = .{};
        const positional = ordinal >= output.program.bed_count + output.program.isf_count;
        for (0..blocks) |b| {
            const active = !try r.flag();
            const basic_status: u2 = if (!active) 0 else if (b == 0) 1 else try r.read(2);
            const basic = try readBasic(r, basic_status, preceding, prior_gain[b]);
            prior_gain[b] = basic.gain_db;
            const render_status: u2 = if (!active or !positional) 0 else if (b == 0) 1 else try r.read(2);
            var element = try readRender(r, render_status, preceding, b);
            element.active = active;
            element.priority = basic.priority;
            element.gain_db = basic.gain_db;
            output.elements[ordinal * max_blocks + b] = element;
            preceding = element;
            if (try r.flag()) try r.skip((@as(usize, try r.read(4)) + 1) * 8);
        }
    }
}

fn readBasic(r: *au.Reader, status: u2, previous: Element, predictor: i8) Error!Element {
    if (status == 0) return .{};
    var out = previous;
    if (status == 2) return out;
    const bits = if (status == 1) @as(u2, 3) else try r.read(2);
    if (bits & 1 != 0) out.gain_db = switch (try r.read(2)) {
        0 => 0,
        1 => minus_inf,
        2 => g: {
            const index: i8 = try r.read(6);
            break :g if (index <= 14) 15 - index else 14 - index;
        },
        3 => predictor,
    };
    if (bits & 2 != 0) out.priority = if (try r.flag()) 1 else @as(f32, @floatFromInt(try r.read(5))) / 32;
    return out;
}

fn readRender(r: *au.Reader, status: u2, prior: Element, block: usize) Error!Element {
    if (status == 0) return .{};
    if (status == 2) return prior;
    var e = prior;
    const mask = if (status == 1) @as(u4, 15) else try r.read(4);
    if (mask & 1 != 0) {
        if (block != 0 and try r.flag()) {
            for (0..3) |i| {
                const delta: i3 = @bitCast(try r.read(3));
                e.position[i] += @as(f32, @floatFromInt(delta)) / (if (i == 2) @as(f32, 15) else 62);
            }
        } else {
            e.position[0] = @as(f32, @floatFromInt(try r.read(6))) / 62;
            e.position[1] = @as(f32, @floatFromInt(try r.read(6))) / 62;
            const sign: f32 = if (try r.flag()) 1 else -1;
            e.position[2] = @as(f32, @floatFromInt(try r.read(4))) / 15 * sign;
        }
        clampPosition(&e);
        e.distance = if (!try r.flag()) null else if (try r.flag()) std.math.inf(f32) else distance_table[try r.read(4)];
    }
    if (mask & 2 != 0) {
        const zone = try r.read(3);
        e.zone = if (zone == 7) 0 else zone;
        e.elevation = try r.flag();
    }
    if (mask & 4 != 0) e.size = switch (try r.read(2)) {
        0 => @splat(0),
        1 => @splat(@as(f32, @floatFromInt(try r.read(5))) / 31),
        2 => .{
            @as(f32, @floatFromInt(try r.read(5))) / 31,
            @as(f32, @floatFromInt(try r.read(5))) / 31,
            @as(f32, @floatFromInt(try r.read(5))) / 31,
        },
        3 => return error.UnsupportedObjectSize,
    };
    if (mask & 8 != 0) {
        if (try r.flag()) {
            e.screen_factor = @as(f32, @floatFromInt(@as(u4, try r.read(3)) + 1)) / 8;
            e.depth_factor = ([_]f32{ 0.25, 0.5, 1, 2 })[try r.read(2)];
        } else e.screen_factor = null;
    }
    e.snap = try r.flag();
    return e;
}

fn clampPosition(e: *Element) void {
    e.position[0] = std.math.clamp(e.position[0], 0, 1);
    e.position[1] = std.math.clamp(e.position[1], 0, 1);
    e.position[2] = std.math.clamp(e.position[2], -1, 1);
}

fn parsePrecision(r: *au.Reader, output: *Metadata) Error!void {
    const start = output.program.bed_count + output.program.isf_count;
    if (try r.flag()) {
        for (start..output.object_count) |ordinal| {
            for (0..output.update_count) |b| {
                if (!output.elements[ordinal * max_blocks + b].active or !try r.flag()) continue;
                output.divergence_present = true;
                const mode = try r.read(2);
                try r.skip(switch (mode) {
                    0 => 2,
                    1 => 0,
                    else => 6,
                });
            }
        }
    }
    if (!(try r.flag())) return;
    for (start..output.object_count) |ordinal| {
        for (0..output.update_count) |b| {
            const element = &output.elements[ordinal * max_blocks + b];
            if (!element.active or !try r.flag()) continue;
            const axes = try r.read(3);
            for (0..3) |i| {
                if (axes & (@as(u3, 1) << @as(u2, @intCast(i))) == 0) continue;
                const d = ([_]f32{ 1, 2, -1, -2 })[try r.read(2)];
                element.position[i] += d / (if (i == 2) @as(f32, 75) else 310);
            }
            clampPosition(element);
        }
    }
}

test "version and malformed metadata are rejected, not rendered" {
    var metadata: Metadata = .{};
    try std.testing.expectError(error.UnsupportedOamdVersion, parse(.{ .bytes = &.{0x40}, .sample_offset = 0, .duration = null, .group_id = null }, 0, &metadata));
    try std.testing.expectError(error.Truncated, parse(.{ .bytes = &.{}, .sample_offset = 0, .duration = null, .group_id = null }, 0, &metadata));
}

test "authored dynamic object gain position size and sample-level update from OAMD fields" {
    // One room object; 7-sample local offset, 3 x 32 block delay, 1024 ramp.
    // Gain +10 dB, position codes 31/62, 16/62, +9/15, size codes 31/31, 16/31, 2/31.
    const payload = [_]u8{ 0x01, 0x04, 0x68, 0x8e, 0x03, 0xf1, 0x42, 0xdf, 0x43, 0x31, 0xad, 0xf8, 0x0a, 0xe0 };
    var md: Metadata = .{};
    try parse(.{ .bytes = &payload, .sample_offset = 27, .duration = null, .group_id = null }, 1000, &md);
    try std.testing.expectEqual(@as(usize, 1), md.program.dynamic_count);
    try std.testing.expectEqual(Update{ .sample = 1130, .ramp_samples = 1024 }, md.updates[0]);
    const e = md.element(0, 0).?;
    try std.testing.expect(e.active);
    try std.testing.expectEqual(@as(i8, 10), e.gain_db);
    try std.testing.expectApproxEqAbs(@as(f32, 3.16227766), e.gain(), 1e-6);
    try std.testing.expectEqual([3]f32{ 0.5, 16.0 / 62.0, 9.0 / 15.0 }, e.position);
    try std.testing.expectEqual([3]f32{ 1, 16.0 / 31.0, 2.0 / 31.0 }, e.size);
    try std.testing.expectEqual(@as(?f32, 2.0), e.distance);
    try std.testing.expectEqual(@as(?f32, 0.5), e.screen_factor);
    try std.testing.expect(md.element(1, 0) == null);
}
