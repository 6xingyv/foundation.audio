//! E-AC-3 frame-end auxiliary EMDF parsing (ETSI TS 102 366 Annex H,
//! TS 103 420 Tables 55/56). This is a transport probe, not a JOC decoder.
//! ordinarySingleFrame adds independent 5.1 BSI and CRC checks. Neither API
//! reads skip fields, decodes audio, or assigns basis rows to objects.
//! Interoperability reference: OpenJOC at 366fc10a744cb4244b66611d295758832ec3fa19
//! (`openjoc-eac3`, `openjoc-emdf`). See README.md for validated scope.

const std = @import("std");

pub const Bits = struct {
    bytes: []const u8,
    offset: usize = 0,
    end: usize,

    pub fn read(self: *Bits, width: u7) error{Truncated}!u64 {
        if (width > 64 or width > self.end - self.offset) return error.Truncated;
        var value: u64 = 0;
        for (0..width) |_| {
            value = (value << 1) | @as(u64, (self.bytes[self.offset / 8] >> @as(u3, @intCast(7 - self.offset % 8))) & 1);
            self.offset += 1;
        }
        return value;
    }

    pub fn flag(self: *Bits) !bool {
        return (try self.read(1)) != 0;
    }

    pub fn skip(self: *Bits, n: usize) error{Truncated}!void {
        if (n > self.end - self.offset) return error.Truncated;
        self.offset += n;
    }

    pub fn variable(self: *Bits, width: u6, max_groups: u8) !u64 {
        var value: u64 = 0;
        const radix = @as(u64, 1) << width;
        for (0..max_groups) |_| {
            value = try std.math.add(u64, value, try self.read(width));
            if (!try self.flag()) return value;
            value = try std.math.mul(u64, try std.math.add(u64, value, 1), radix);
        }
        return error.UnterminatedVariableField;
    }

    fn extended(self: *Bits, width: u6) !u64 {
        const base = try self.read(width);
        return if (base == (@as(u64, 1) << width) - 1)
            try std.math.add(u64, base, try self.variable(width, 31))
        else
            base;
    }
};

/// A compressed, octet-length payload, possibly not byte-aligned in the packet.
/// The caller owns `bytes` and must keep them while using either payload view.
pub const Payload = struct {
    bytes: []const u8,
    bit_offset: usize,
    len: usize,

    pub fn copy(self: Payload, into: []u8) ![]u8 {
        if (into.len < self.len) return error.BufferTooSmall;
        var cursor: Bits = .{
            .bytes = self.bytes,
            .offset = self.bit_offset,
            .end = self.bit_offset + self.len * 8,
        };
        for (into[0..self.len]) |*byte| byte.* = @intCast(try cursor.read(8));
        return into[0..self.len];
    }
};

pub const Pair = struct {
    oamd: Payload,
    joc: Payload,
    group_id: u64,
    classification: enum { normative, observed_vendor },
};

pub const Policy = enum { strict, observed_vendor };
pub const Carrier = struct {
    pair: Pair,
    /// Syncframe numbering within the submitted packet, not an authored ID.
    frame_index: usize,
};

const Config = struct {
    sample_offset: bool,
    duration: bool,
    group_id: ?u64,
    codec_data: bool,
    discard_unknown: bool,
    aligned: ?bool = null,
    create_duplicate: ?bool = null,
    remove_duplicate: ?bool = null,
    priority: ?u8 = null,
    processing: ?u8 = null,

    fn parse(bits: *Bits) !Config {
        const sample_offset = try bits.flag();
        if (sample_offset) {
            _ = try bits.read(11);
            if (try bits.flag()) return error.ReservedField;
        }
        const duration = try bits.flag();
        if (duration) _ = try bits.variable(11, 2);
        const group_id = if (try bits.flag()) try bits.variable(2, 31) else null;
        const codec_data = try bits.flag();
        if (codec_data and try bits.read(8) != 0) return error.ReservedField;
        var result: Config = .{
            .sample_offset = sample_offset,
            .duration = duration,
            .group_id = group_id,
            .codec_data = codec_data,
            .discard_unknown = try bits.flag(),
        };
        if (!result.discard_unknown) {
            if (!sample_offset) {
                result.aligned = try bits.flag();
                if (result.aligned.?) {
                    result.create_duplicate = try bits.flag();
                    result.remove_duplicate = try bits.flag();
                }
            }
            if (sample_offset or result.aligned == true) {
                result.priority = @intCast(try bits.read(5));
                result.processing = @intCast(try bits.read(2));
            }
        }
        return result;
    }

    fn validate(self: Config, id: u64, policy: Policy) !bool {
        if (self.sample_offset or self.duration or self.group_id == null or self.discard_unknown)
            return error.ProfileConfiguration;
        if (self.aligned == true and self.create_duplicate == false and self.remove_duplicate == false and
            self.priority == 0 and self.processing == 0)
        {
            if (!self.codec_data and policy == .strict) return error.ProfileConfiguration;
            return !self.codec_data;
        }
        // The observed-vendor exception permits only OAMD with alignment
        // explicitly false (then the four alignment-dependent fields do not
        // exist), and omitted zero codec-data octets for either payload.
        if (policy == .observed_vendor and id == 11 and self.aligned == false and
            self.create_duplicate == null and self.remove_duplicate == null and
            self.priority == null and self.processing == null) return true;
        return error.ProfileConfiguration;
    }
};

fn parseEmdf(cursor: Bits, policy: Policy) !?Pair {
    var bits = cursor;
    if (bits.end - bits.offset < 16) return null;
    if (try bits.read(16) != 0x5838) return null;
    const declared: usize = @intCast(try bits.read(16));
    if (declared * 8 != bits.end - bits.offset) return error.ContainerLength;
    if (try bits.extended(2) != 0) return error.UnsupportedVersion;
    _ = try bits.extended(3); // key id
    const Candidate = struct { config: Config, payload: Payload };
    var oamd: ?Candidate = null;
    var joc: ?Candidate = null;
    while (true) {
        const id = try bits.extended(5);
        if (id == 0) break;
        const config = try Config.parse(&bits);
        const n: usize = @intCast(try bits.variable(8, 2));
        const payload: Payload = .{ .bytes = bits.bytes, .bit_offset = bits.offset, .len = n };
        try bits.skip(n * 8);
        if (id == 11 or id == 14) {
            const target = if (id == 11) &oamd else &joc;
            if (target.* != null) return error.DuplicatePayload;
            target.* = .{ .config = config, .payload = payload };
        }
    }
    const protection_lengths = [_]usize{ 0, 1, 4, 16 };
    const primary = protection_lengths[@intCast(try bits.read(2))];
    const secondary = protection_lengths[@intCast(try bits.read(2))];
    if (primary == 0) return error.ReservedField;
    try bits.skip((primary + secondary) * 8);
    const padding = bits.end - bits.offset;
    if (padding > 7 or try bits.read(@intCast(padding)) != 0) return error.InvalidPadding;
    if (oamd == null and joc == null) return null;
    if (oamd == null or joc == null) return error.MissingPayload;
    const first = oamd.?;
    const second = joc.?;
    const compatible_oamd = try first.config.validate(11, policy);
    const compatible_joc = try second.config.validate(14, policy);
    if (first.config.group_id != second.config.group_id or first.payload.len == 0 or second.payload.len == 0)
        return error.ProfileConfiguration;
    return .{
        .oamd = first.payload,
        .joc = second.payload,
        .group_id = first.config.group_id.?,
        .classification = if (compatible_oamd or compatible_joc) .observed_vendor else .normative,
    };
}

/// Reads only the declared auxiliary field at the end of consecutive E-AC-3
/// syncframes. A result identifies a same-carrier *metadata pair*, not a
/// supported access unit or a promise of decoded spatial audio. The packet
/// must not contain legacy AC-3 frames or inter-frame padding. Ordinary E-AC-3
/// without this carrier returns null and is unaffected by this opt-in reader.
pub fn probePacket(packet: []const u8, policy: Policy) !?Carrier {
    var at: usize = 0;
    var frame_index: usize = 0;
    var last_dependent: ?usize = null;
    var result: ?Carrier = null;
    while (at < packet.len) : (frame_index += 1) {
        if (packet.len - at < 7) return error.Truncated;
        const next = packet[at..];
        if (std.mem.readInt(u16, next[0..2], .big) != 0x0b77) return error.InvalidSyncword;
        const header = std.mem.readInt(u16, next[2..4], .big);
        if (next[5] >> 3 != 16) return error.UnsupportedBitstream;
        const stream_type = header >> 14;
        if (stream_type == 3) return error.UnsupportedBitstream;
        if (stream_type == 1) last_dependent = frame_index;
        const len = (@as(usize, header & 0x07ff) + 1) * 2;
        if (len < 7 or len > next.len) return error.Truncated;
        const frame = next[0..len];
        at += len;
        var trailer: Bits = .{ .bytes = frame, .offset = len * 8 - 32, .end = len * 8 - 17 };
        const aux_bits: usize = @intCast(try trailer.read(14));
        if (!try trailer.flag()) continue;
        const available = len * 8 - 32;
        if (aux_bits > available) return error.AuxLength;
        const start = available - aux_bits;
        var aux: Bits = .{ .bytes = frame, .offset = start, .end = available };
        if (aux_bits < 16 or try aux.read(16) != 0x5838) continue;
        if (aux_bits % 8 != 0) return error.AuxAlignment;
        aux.offset = start;
        const pair = try parseEmdf(aux, policy) orelse continue;
        if (result != null) return error.MultipleCarriers;
        result = .{ .pair = pair, .frame_index = frame_index };
    }
    if (result) |found| if (last_dependent) |dependent| {
        if (found.frame_index != dependent) return error.CarrierPlacement;
    };
    return result;
}

/// Check independent 48 kHz, 6-block 5.1 compatibility PCM carrier before
/// permitting either scene reconstruction or full-band bed fallback.
pub fn independent51(packet: []const u8) !Bits {
    if (packet.len < 16 or std.mem.readInt(u16, packet[0..2], .big) != 0x0b77)
        return error.UnsupportedBasePcm;
    const header = std.mem.readInt(u16, packet[2..4], .big);
    if (header >> 11 != 0 or (@as(usize, header & 0x7ff) + 1) * 2 != packet.len)
        return error.UnsupportedBasePcm;
    if (crc16(packet[2..]) != 0) return error.BadFrameCrc;
    var bits: Bits = .{ .bytes = packet, .offset = 32, .end = packet.len * 8 - 32 };
    if (try bits.read(2) != 0 or try bits.read(2) != 3 or try bits.read(3) != 7 or
        !try bits.flag() or try bits.read(5) != 16)
        return error.UnsupportedBasePcm;
    return bits;
}

/// Verified carrier profile for a single independent 48 kHz 5.1 AU. Until
/// more BSI forms are covered, optional mix/info, compression, and dependent
/// substreams are rejected rather than guessed. Used only by the opt-in bridge.
pub const Ordinary = struct { pair: Pair, complexity: u8 };

pub fn ordinarySingleFrame(packet: []const u8) !Ordinary {
    const bits = try independent51(packet);
    return ordinaryBsi(bits);
}

pub fn ordinaryBsi(input: Bits) !Ordinary {
    var bits = input;
    const packet = bits.bytes;
    try bits.skip(5); // dialnorm
    if (try bits.flag() or try bits.flag() or try bits.flag()) // compre, mixmdate, infomdate
        return error.UnsupportedBasePcm;
    if (!try bits.flag() or try bits.read(6) != 1 or try bits.read(8) != 1)
        return error.UnsupportedJocBsi;
    const complexity: u8 = @intCast(try bits.read(8));
    if (complexity < 2 or complexity > 16) return error.UnsupportedJocBsi;
    const found = (try probePacket(packet, .strict)) orelse return error.MissingPayload;
    if (found.pair.oamd.bit_offset < bits.offset or found.pair.joc.bit_offset < bits.offset)
        return error.CarrierPlacement;
    return .{ .pair = found.pair, .complexity = complexity };
}

/// Bounded decoder-provided audio-block skip fields, never a full-frame scan.
pub fn skipPair(original: Bits, descriptor: []const u8, storage: *[3066]u8) !?Ordinary {
    const packet = original.bytes;
    // Both transports carrying JOC in one access unit are ambiguous.
    const aux = try probePacket(packet, .observed_vendor);
    var parts = std.mem.splitScalar(u8, descriptor, ':');
    const bsi_hex = parts.next() orelse return error.InvalidSkipDescriptor;
    const bsi_end = try descriptorWord(bsi_hex);
    if (bsi_end < original.offset + 23 or bsi_end > original.end) return error.InvalidSkipDescriptor;
    var extra: Bits = .{ .bytes = packet, .offset = bsi_end - 23, .end = bsi_end };
    if (!try extra.flag() or try extra.read(6) != 1 or try extra.read(8) != 1)
        return error.UnsupportedJocBsi;
    const complexity: u8 = @intCast(try extra.read(8));
    if (complexity < 2 or complexity > 16) return error.UnsupportedJocBsi;
    var end: usize = bsi_end;
    var previous_len: usize = 0;
    var used: usize = 0;
    var target: usize = 0;
    var found: ?Pair = null;
    for (0..6) |_| {
        const part = parts.next() orelse return error.InvalidSkipDescriptor;
        const encoded = try descriptorWord(part);
        if (encoded == 0) {
            if (target > used) return error.MissingSkipContinuation;
            continue;
        }
        const len: usize = encoded & 511;
        const start: usize = encoded >> 9;
        if (len == 0 or start < 10 or start - 10 < end or start + len * 8 > original.end)
            return error.InvalidSkipDescriptor;
        var span: Bits = .{ .bytes = packet, .offset = start - 10, .end = start + len * 8 };
        if (!try span.flag() or try span.read(9) != len) return error.InvalidSkipDescriptor;
        end = span.end;
        const incomplete = target > used;
        var peek = span;
        const has_magic = len >= 2 and try peek.read(16) == 0x5838;
        if (!incomplete and !has_magic) continue;
        if (incomplete and (has_magic or previous_len != 511 or used + len > target))
            return error.InvalidSkipContinuation;
        if (!incomplete) {
            if (found != null or aux != null) return error.MultipleCarriers;
            if (len < 4) return error.ContainerLength;
            target = 4 + @as(usize, @intCast(try peek.read(16)));
            if (target > storage.len or target < len) return error.ContainerLength;
            used = 0;
        }
        if (used + len > storage.len) return error.ContainerLength;
        for (storage[used..][0..len]) |*byte| byte.* = @intCast(try span.read(8));
        used += len;
        previous_len = len;
        if (used == target) {
            found = try parseEmdf(.{ .bytes = storage[0..used], .end = used * 8 }, .observed_vendor);
            if (found == null) return error.MissingPayload;
        }
    }
    if (parts.next() != null) return error.InvalidSkipDescriptor;
    if (target > used) return error.MissingSkipContinuation;
    return if (found) |pair| .{ .pair = pair, .complexity = complexity } else null;
}

fn descriptorWord(part: []const u8) !u32 {
    if (part.len == 0 or part.len > 6) return error.InvalidSkipDescriptor;
    for (part) |ch| if (!std.ascii.isHex(ch)) return error.InvalidSkipDescriptor;
    return std.fmt.parseInt(u32, part, 16);
}

/// ETSI TS 102 366 CRC2: zero remainder over bytes following the sync word.
fn crc16(bytes: []const u8) u16 {
    var value: u16 = 0;
    for (bytes) |byte| {
        value ^= @as(u16, byte) << 8;
        for (0..8) |_| value = (value << 1) ^ @as(u16, if (value & 0x8000 != 0) 0x8005 else 0);
    }
    return value;
}

const TestFrame = struct {
    bytes: [64]u8 = @splat(0),
    cursor: usize = 128,

    fn put(self: *TestFrame, value: u64, width: usize) void {
        for (0..width) |i| {
            self.bytes[self.cursor / 8] |= @as(u8, @intCast((value >> @as(u6, @intCast(width - 1 - i))) & 1)) <<
                @as(u3, @intCast(7 - self.cursor % 8));
            self.cursor += 1;
        }
    }

    fn append(self: *TestFrame, id: usize, group: u2, vendor: bool) void {
        self.put(id, 5);
        self.put(0, 1); // sample offset
        self.put(0, 1); // duration
        self.put(1, 1); // group id
        self.put(group, 2);
        self.put(0, 1); // group id terminator
        self.put(@intFromBool(!vendor), 1); // codec data present
        if (!vendor) self.put(0, 8);
        self.put(0, 1); // preserve unknown
        const aligned = !vendor or id != 11;
        self.put(@intFromBool(aligned), 1);
        if (aligned) self.put(0, 9); // duplication, priority, processing fields
        self.put(1, 8); // payload size
        self.put(0, 1); // size extension terminator
        self.put(id + 0xa0, 8);
    }

    fn make(vendor: bool, mismatch: bool) TestFrame {
        var work: TestFrame = .{};
        const origin = work.cursor;
        work.put(0x5838, 16);
        work.put(0, 16);
        work.put(0, 2); // version
        work.put(0, 3); // key id
        work.append(11, 2, vendor);
        work.append(14, if (mismatch) 1 else 2, vendor);
        work.put(0, 5); // payload list terminator
        work.put(1, 2); // one byte primary protection
        work.put(0, 2); // zero bytes secondary protection
        work.put(0x55, 8);
        const span = (work.cursor - origin + 7) / 8;
        std.mem.writeInt(u16, work.bytes[18..20], @intCast(span - 4), .big);
        var out: TestFrame = .{};
        out.bytes[0..6].* = .{ 0x0b, 0x77, 0, 31, 0, 16 << 3 };
        const start = out.bytes.len - 4 - span;
        @memcpy(out.bytes[start..][0..span], work.bytes[16..][0..span]);
        out.cursor = (out.bytes.len - 4) * 8;
        out.put(span * 8, 14);
        out.put(1, 1);
        return out;
    }
};

test "bounded frame-end EMDF retains unaligned OAMD and JOC octet payloads" {
    const frame = TestFrame.make(false, false);
    const found = (try probePacket(&frame.bytes, .strict)).?;
    try std.testing.expectEqual(@as(usize, 0), found.frame_index);
    try std.testing.expect(found.pair.classification == .normative);
    try std.testing.expectEqual(@as(u64, 2), found.pair.group_id);
    try std.testing.expect(found.pair.oamd.bit_offset % 8 != 0);
    var output: [1]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{0xab}, try found.pair.oamd.copy(&output));
    try std.testing.expectEqualSlices(u8, &.{0xae}, try found.pair.joc.copy(&output));
    try std.testing.expectError(error.BufferTooSmall, found.pair.joc.copy(&.{}));
}

test "only defined observed producer deviations are accepted, never mismatched group IDs" {
    const compatible = TestFrame.make(true, false);
    try std.testing.expectError(error.ProfileConfiguration, probePacket(&compatible.bytes, .strict));
    try std.testing.expect((try probePacket(&compatible.bytes, .observed_vendor)).?.pair.classification == .observed_vendor);
    const mismatch = TestFrame.make(false, true);
    try std.testing.expectError(error.ProfileConfiguration, probePacket(&mismatch.bytes, .observed_vendor));
}

test "no scan of codec payload, and frame/carrier boundaries are enforced" {
    var frame = TestFrame.make(false, false);
    try std.testing.expectError(error.Truncated, probePacket(frame.bytes[0..62], .strict));
    var two = frame.bytes ++ frame.bytes;
    try std.testing.expectError(error.MultipleCarriers, probePacket(&two, .strict));
    two[64 + 2] = 0x40; // dependent, but it carries no EMDF
    two[64 + 61] &= ~@as(u8, 2);
    try std.testing.expectError(error.CarrierPlacement, probePacket(&two, .strict));
    frame.bytes[61] &= ~@as(u8, 2);
    try std.testing.expectEqual(@as(?Carrier, null), try probePacket(&frame.bytes, .strict));
}

test "strict 5.1 BSI extracts JOC complexity and rejects bad CRC, missing addbsi and trailing frames" {
    var frame = TestFrame.make(false, false);
    frame.cursor = 32;
    frame.bytes[4..10].* = @splat(0);
    frame.put(0x3f, 8); // 48 kHz, 6 blocks, 3/2 + LFE
    frame.put(16, 5);
    frame.put(31, 5);
    frame.put(0, 3);
    frame.put(1, 1);
    frame.put(1, 6);
    frame.put(0x0110, 16);
    std.mem.writeInt(u16, frame.bytes[62..64], crc16(frame.bytes[2..62]), .big);
    const result = try ordinarySingleFrame(&frame.bytes);
    try std.testing.expectEqual(@as(u8, 16), result.complexity);
    try std.testing.expectError(error.UnsupportedBasePcm, ordinarySingleFrame(&(frame.bytes ++ frame.bytes)));
    frame.bytes[16] ^= 0x01;
    try std.testing.expectError(error.BadFrameCrc, ordinarySingleFrame(&frame.bytes));
    frame.bytes[6] &= ~@as(u8, 4);
    std.mem.writeInt(u16, frame.bytes[62..64], crc16(frame.bytes[2..62]), .big);
    try std.testing.expectError(error.UnsupportedJocBsi, ordinarySingleFrame(&frame.bytes));
}

test "skip descriptors bind only exact block fields and reject secondary AUX and partial payload" {
    const aux = TestFrame.make(false, false);
    var trailer: Bits = .{ .bytes = &aux.bytes, .offset = 480, .end = 494 };
    const len: usize = @intCast((try trailer.read(14)) / 8);
    const carrier = aux.bytes[60 - len .. 60];
    var block: TestFrame = .{};
    block.bytes[0..6].* = aux.bytes[0..6].*;
    block.cursor = 53;
    block.put(1, 1);
    block.put(1, 6);
    block.put(1, 8);
    block.put(2, 8);

    block.cursor = 118;
    block.put(1, 1);
    block.put(len, 9);
    @memcpy(block.bytes[16..][0..len], carrier);
    var descriptor_buffer: [64]u8 = undefined;
    const descriptor = try std.fmt.bufPrint(&descriptor_buffer, "4c:0:0:{x}:0:0:0", .{128 * 512 + len});
    var storage: [3066]u8 = undefined;
    const input: Bits = .{ .bytes = &block.bytes, .offset = 45, .end = 480 };
    const matched = (try skipPair(input, descriptor, &storage)).?;
    try std.testing.expectEqual(@as(u8, 2), matched.complexity);
    try std.testing.expectEqual(@as(u64, 2), matched.pair.group_id);
    try std.testing.expectError(error.InvalidSkipDescriptor, skipPair(input, "4c:0:0:ffff:0:0:0", &storage));
    try std.testing.expectError(error.InvalidSkipDescriptor, skipPair(input, "4c:0:0:0:0:0:0:0", &storage));
    block.bytes[19] += 1;
    try std.testing.expectError(error.MissingSkipContinuation, skipPair(input, descriptor, &storage));
    block.bytes[19] -= 1;
    @memcpy(block.bytes[60 - len ..], aux.bytes[60 - len ..]);
    try std.testing.expectError(error.MultipleCarriers, skipPair(input, descriptor, &storage));
}
