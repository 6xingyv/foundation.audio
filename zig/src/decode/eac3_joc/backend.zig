//! Opt-in ordinary TS 103 420 receiver. This object is pinned on the decoder
//! worker. The loaded Annex asset must outlive it. The ordinary FFmpeg
//! fallback has its own (unmodified) codec and can replay the probe packet.
const std = @import("std");
const c = @import("../../c.zig").api;
const decoded = @import("../block.zig");
const objects = @import("../../spatial/objects.zig");
const basis = @import("basis.zig");
const matrix = @import("matrix.zig");
const oamd = @import("oamd.zig");
pub const Asset = @import("tables.zig").Asset;
const Bridge = @import("ffmpeg_bridge.zig").Bridge(c);
const frames = basis.samples_per_unit;
const latency = basis.basis_latency_samples;
const max_rows = 15;
const bed_channels = 6;

/// Each slot holds one media AU, NOT one causal output AU. The first 959
/// samples come from its own QMF output and 577 from the next AU (or drain).
/// Base LFE and all events stay at their original media sample positions.
const Slot = struct {
    first: u64,
    discontinuity: bool,
    count: usize,
    bed: [frames * bed_channels]f32,
    audio: [max_rows][frames]f32,
    keys: [max_rows][2]objects.Keyframe,
    ramp: bool,
    planes: [max_rows]objects.Plane,

    fn complete(self: *Slot, rows: []const basis.Plane) void {
        for (self.audio[0..self.count], rows) |*dst, *src| {
            for (dst[frames - latency ..], src[0..latency]) |*sample, value| sample.* = @floatCast(value);
        }
    }

    fn lease(self: *Slot, skip: usize, reset: bool) !decoded.Block {
        for (self.planes[0..self.count], 0..) |*plane, i| {
            plane.* = .{
                // Carrier-local OAMD identity, never a recovered authoring ID.
                .id = @intCast(i + 1),
                .samples = self.audio[i][skip..],
                .keys = self.keys[i][0..if (self.ramp) 2 else 1],
            };
        }
        const block: decoded.Block = .{
            .sample_rate = basis.sample_rate,
            .first_media_frame = self.first + skip,
            .frames = frames - skip,
            .discontinuity = self.discontinuity or reset,
            .payload = .{ .objects = .{
                .first_frame = self.first + skip,
                .frames = frames - skip,
                .bed = .{ .layout = .five_one, .interleaved = self.bed[skip * bed_channels ..] },
                .planes = self.planes[0..self.count],
            } },
        };
        try block.validate(Backend.spatialFormat());
        return block;
    }
};

pub const Backend = struct {
    context: ?*c.AVCodecContext,
    frame: ?*c.AVFrame,
    trees: matrix.Tables,
    bridge: Bridge,
    rows: [max_rows]basis.Plane,
    slots: [2]Slot,
    pending: ?u1,
    target: ?u64,
    next_media: ?u64,
    exhausted: bool,

    pub fn create(allocator: std.mem.Allocator, asset: *const Asset, params: *const c.AVCodecParameters) !*Backend {
        const self = try allocator.create(Backend);
        self.context = null;
        self.frame = null;
        errdefer self.destroy(allocator);
        const codec = c.avcodec_find_decoder(c.AV_CODEC_ID_EAC3) orelse return error.MissingCodec;
        self.context = c.avcodec_alloc_context3(codec) orelse return error.OutOfMemory;
        if (c.avcodec_parameters_to_context(self.context, params) < 0) return error.CodecParameters;
        try Bridge.configureBaseCodec(self.context.?);
        if (c.avcodec_open2(self.context, codec, null) < 0) return error.CodecOpenFailed;
        self.frame = c.av_frame_alloc() orelse return error.OutOfMemory;
        self.trees = asset.tables();
        self.bridge = Bridge.init(&asset.bank, &self.trees);
        self.pending = null;
        self.next_media = null;
        self.target = null;
        self.exhausted = false;
        return self;
    }

    pub fn destroy(self: *Backend, allocator: std.mem.Allocator) void {
        c.av_frame_free(&self.frame);
        c.avcodec_free_context(&self.context);
        allocator.destroy(self);
    }

    pub fn spatialFormat() decoded.Format {
        return .{ .objects = .{ .maximum_objects = max_rows, .bed_layout = .five_one } };
    }

    pub fn reset(self: *Backend, target_frame: u64) void {
        c.avcodec_flush_buffers(self.context);
        self.bridge.decoder.reset();
        self.target = target_frame;
        self.pending = null;
        self.next_media = null;
        self.exhausted = false;
    }

    fn clock(self: *Backend, packet: *const c.AVPacket, stream: *const c.AVStream) !u64 {
        const time_base = stream.time_base;
        if (time_base.num <= 0 or time_base.den <= 0 or packet.pts == c.AV_NOPTS_VALUE) return error.JocTimeline;
        const origin = if (stream.start_time == c.AV_NOPTS_VALUE) 0 else stream.start_time;
        const pts = try std.math.sub(i64, packet.pts, origin);
        if (pts < 0) return error.JocTimeline;
        const units: c.AVRational = .{ .num = 1, .den = basis.sample_rate };
        const sample = c.av_rescale_q(pts, time_base, units);
        if (sample < 0) return error.JocTimeline;
        const actual: u64 = @intCast(sample);
        const expected = self.next_media orelse return actual;
        const tick = c.av_rescale_q(1, time_base, units);
        if (tick < 0 or tick > 48 or @max(expected, actual) - @min(expected, actual) > @as(u64, @intCast(tick))) return error.JocTimeline;
        return expected;
    }

    fn complete(self: *Backend, previous: u1) !?decoded.Block {
        const slot = &self.slots[previous];
        const skip = if (self.target) |target| target -| slot.first else 0;
        if (skip >= frames) return null;
        const reset_history = self.target != null;
        self.target = null;
        return try slot.lease(@intCast(skip), reset_history);
    }

    fn drainInto(self: *Backend, slot: *Slot) !void {
        if (slot.count == 0) return;
        const rows = self.rows[0..slot.count];
        if (try self.bridge.decoder.drain(rows) != latency) return error.JocMissingTail;
        slot.complete(rows);
    }

    /// At EOF submit null exactly once. A null result for a real packet
    /// means priming or pre-roll, not EOF. No packet or frame pointers escape.
    pub fn push(self: *Backend, maybe_packet: ?*const c.AVPacket, stream: *const c.AVStream) !?decoded.Block {
        if (self.exhausted) return null;
        const packet = maybe_packet orelse {
            self.exhausted = true;
            const previous = self.pending orelse return null;
            self.pending = null;
            try self.drainInto(&self.slots[previous]);
            return self.complete(previous);
        };
        if (packet.data == null or packet.size <= 0 or packet.size > 4096 or packet.flags & c.AV_PKT_FLAG_CORRUPT != 0 or
            c.av_packet_get_side_data(packet, c.AV_PKT_DATA_SKIP_SAMPLES, null) != null) return error.UnsupportedJocProfile;
        const data = packet.data[0..@intCast(packet.size)];
        const bsi = try basis.carrier.independent51(data);
        const media = try self.clock(packet, stream);
        const previous = self.pending;
        const idx: u1 = if (previous) |i| i ^ 1 else 0;
        const slot = &self.slots[idx];
        if (c.avcodec_send_packet(self.context, packet) < 0 or c.avcodec_receive_frame(self.context, self.frame) < 0)
            return error.JocBaseDecode;
        const av_frame = self.frame.?;
        defer c.av_frame_unref(av_frame);
        if (av_frame.pts != packet.pts) return error.JocTimeline;
        try self.bridge.copyBase(av_frame, 0, 5);
        const lfe = if (self.bridge.pcm.base_lfe) |*samples| samples else return error.UnprovenBinding;
        slot.first = media;
        slot.ramp = false;
        var parsed: matrix.Frame = undefined;
        // An unsupported first packet must still be replayable by the original
        // decoder. After native commitment the real 5.1 downmix can continue
        // in the same named bed, with no object identities or positions.
        const already_bed = if (previous) |i| self.slots[i].count == 0 else false;
        if (already_bed) {
            slot.count = 0;
        } else {
            self.parseScene(bsi, av_frame, media, slot, &parsed) catch |err| {
                if (previous == null and self.target == null) return err;
                slot.count = 0;
            };
        }
        if (slot.count == 0) {
            if (previous) |i| try self.drainInto(&self.slots[i]);
            slot.discontinuity = previous == null;
            for (0..frames) |i| {
                const pcm = &self.bridge.pcm.full_band;
                // TS 103 420 Table 47 order omits LFE and puts FC after FR.
                slot.bed[i * bed_channels ..][0..bed_channels].* = .{
                    @floatCast(pcm[0][i]), @floatCast(pcm[1][i]), @floatCast(pcm[2][i]),
                    @floatCast(lfe[i]),    @floatCast(pcm[3][i]), @floatCast(pcm[4][i]),
                };
            }
        } else {
            const reset_filter = if (previous) |i| self.slots[i].count != parsed.row_count or self.slots[i].ramp != slot.ramp or
                !basis.nextSequence(self.bridge.decoder.sequence.?, parsed.sequence) else true;
            if (reset_filter and previous != null) try self.drainInto(&self.slots[previous.?]);
            if (slot.ramp) {
                for (slot.keys[0..slot.count], 0..) |*keys, i| {
                    const target = keys[1];
                    keys[0] = if (!reset_filter and self.slots[previous.?].ramp)
                        self.slots[previous.?].keys[i][1]
                    else
                        target;
                    keys[0].frame = media;
                }
            }
            const rows = self.rows[0..slot.count];
            const result = try self.bridge.decoder.decodeFrame(&parsed, .{
                .planes = self.bridge.pcm.full_band[0..5],
                .sample_rate_hz = basis.sample_rate,
                .downmix_index = parsed.downmix_index,
                .first_media_frame = media,
                .discontinuity = reset_filter,
                .observed_matrix_timing = slot.ramp,
            }, rows);
            slot.discontinuity = result.reset_history;
            @memset(&slot.bed, 0);
            for (lfe, 0..) |sample, i| slot.bed[i * bed_channels + 3] = @floatCast(sample);
            for (slot.audio[0..slot.count], rows) |*dst, *src| {
                for (dst[0 .. frames - latency], src[latency..]) |*sample, value| sample.* = @floatCast(value);
            }
            if (!reset_filter) self.slots[previous.?].complete(rows);
        }
        self.next_media = try std.math.add(u64, media, frames);
        self.pending = idx;
        if (previous) |i| return self.complete(i);
        return null;
    }

    fn parseScene(self: *Backend, bsi: basis.carrier.Bits, av_frame: *const c.AVFrame, media: u64, slot: *Slot, parsed: *matrix.Frame) !void {
        if (c.av_dict_get(av_frame.metadata, "mocharealm.eac3.skip.v1", null, 0)) |entry| {
            var carrier_storage: [3066]u8 = undefined;
            if (try basis.carrier.skipPair(bsi, std.mem.span(entry.*.value), &carrier_storage)) |observed|
                return self.parseObservedScene(observed, media, slot, parsed);
        }
        // Standard FFmpeg has no skip-field metadata and follows the old
        // ordinary AUX path and its existing compatibility fallback.
        const ordinary = try basis.carrier.ordinaryBsi(bsi);
        var scratch: [4096]u8 = undefined;
        try matrix.Frame.parse(try ordinary.pair.joc.copy(&scratch), &self.trees, parsed);
        if (!parsed.supportsOrdinaryScene()) return error.UnsupportedJocProfile;
        var metadata: oamd.Metadata = undefined;
        var binding: [max_rows]oamd.Dynamic = undefined;
        try oamd.bindOrdinary(ordinary.pair, &scratch, &metadata, ordinary.complexity, true, parsed.row_count, binding[0..parsed.row_count]);
        if (metadata.block_count != 1 or metadata.timing[0].sample_offset != 0 or metadata.timing[0].ramp_samples != 0 or
            !metadata.updates[0][0].active or metadata.updates[0][0].gain_db != 0) return error.UnsupportedJocProfile;
        slot.count = parsed.row_count;

        for (binding[0..slot.count]) |entry| {
            slot.keys[entry.basis_row][0] = try keyFor(entry.updates[0], media);
        }
    }

    fn parseObservedScene(self: *Backend, observed: basis.carrier.Ordinary, media: u64, slot: *Slot, parsed: *matrix.Frame) !void {
        var payload_storage: [3066]u8 = undefined;
        try matrix.Frame.parse(try observed.pair.joc.copy(&payload_storage), &self.trees, parsed);
        var metadata: oamd.Metadata = undefined;
        var trim: ?basis.carrier.Bits = null;
        try oamd.Metadata.inspectObserved(try observed.pair.oamd.copy(&payload_storage), &metadata, &trim);
        try checkSceneTrim(trim orelse return error.UnsupportedJocProfile);
        if (observed.pair.classification != .observed_vendor or parsed.downmix_index != 3 or
            parsed.row_count != 15 or !metadata.has_base_lfe or metadata.total_count != observed.complexity or
            parsed.row_count + 1 != metadata.total_count or metadata.block_count != 1 or
            metadata.timing[0].sample_offset != 0 or metadata.timing[0].ramp_samples != frames or
            !metadata.updates[0][0].active or metadata.updates[0][0].gain_db != 0)
            return error.UnsupportedJocProfile;
        slot.count = parsed.row_count;
        slot.ramp = true;
        const target_frame = try std.math.add(u64, media, frames);
        // The matching OAMD programme is Base LFE followed by its ordinary
        // dynamic entries, in JOC reconstruction order.
        for (metadata.updates[1..metadata.total_count], 0..) |object, i|
            slot.keys[i][1] = try keyFor(object[0], target_frame);
    }

    fn keyFor(update: oamd.Update, media: u64) !objects.Keyframe {
        const size = update.size_codes;
        if (!update.active or size[0] != size[1] or size[1] != size[2]) return error.UnsupportedJocProfile;
        const room = update.room();
        const position: objects.Direction = .{ 1 - 2 * room[1], 1 - 2 * room[0], room[2] };
        // The room centre is a valid OAMD point but has no azimuth. Use a
        // symmetric front reference at radius zero instead of losing the scene.
        const radius = @sqrt(objects.dot(position, position));
        return .{
            .frame = media,
            .position = if (radius > 1e-6) position else .{ 1, 0, 0 },
            .room_radius = radius,
            .gain = if (update.gain_db) |gain| std.math.pow(f32, 10, @as(f32, @floatFromInt(gain)) / 20) else 0,
            .size = @as(f32, @floatFromInt(size[0])) / 31,
        };
    }
};

// This direct object renderer does not apply speaker-layout trims. Accept
// only the observed metadata without explicit balance/gain adjustments.
// Keep the legacy vendor warp marker opaque. Unknown shapes still fall back.
fn checkSceneTrim(body: basis.carrier.Bits) !void {
    var bits = body;
    const length = bits.end - bits.offset;
    _ = try bits.flag(); // discard_unknown
    const warp = try bits.read(2);
    if (length == 8 and warp == 3) return;
    if (warp != 0 or try bits.read(2) != 0) return error.UnsupportedJocProfile;
    const mode = try bits.read(2);
    if (mode == 2 and length == 24) {
        // Nine configuration flags, each either default or disabled.
        for (0..9) |_| {
            if (!try bits.flag() and !try bits.flag()) return error.UnsupportedJocProfile;
        }
    } else if (mode > 1 or length != 8) return error.UnsupportedJocProfile;
    if (try bits.flag()) return error.UnsupportedJocProfile;
    while (bits.offset < bits.end) if (try bits.flag()) return error.UnsupportedJocProfile;
}

test "observed metadata accepts default and disabled layouts without custom mix values" {
    for ([_][]const u8{ &.{0}, &.{0x60}, &.{ 0x05, 0x5b, 0xe0 } }) |v| try checkSceneTrim(.{ .bytes = v, .end = v.len * 8 });
    try std.testing.expectError(error.UnsupportedJocProfile, checkSceneTrim(.{ .bytes = &.{ 0x05, 0x1b, 0xe0 }, .end = 24 }));
    try std.testing.expectError(error.UnsupportedJocProfile, checkSceneTrim(.{ .bytes = &.{0x20}, .end = 8 }));
    const key = try Backend.keyFor(.{ .active = true, .gain_db = 0 }, 1);
    try std.testing.expect(key.room_radius == 0 and key.position[0] == 1 and key.gain == 1);
}
