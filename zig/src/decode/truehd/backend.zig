// SPDX-License-Identifier: Apache-2.0
const std = @import("std");
const au = @import("access_unit.zig");
const native = @import("independent_pcm.zig");
const oamd = @import("oamd.zig");
const decoded = @import("../block.zig");
const format_api = @import("../../graph/format.zig");
const object_api = @import("../../spatial/objects.zig");

pub const Error = native.Error || oamd.Error || error{
    NoComposition,
    UnsupportedPresentation,
    UnsupportedIsfPresentation,
    MismatchedMetadata,
    MetadataNotReady,
    MetadataOverflow,
    UnsupportedRenderingIntent,
    UnorderedUpdates,
    InvalidOutputLayout,
};

const roles = [_]format_api.Speaker{
    .front_left,    .front_right,    .front_center,   .lfe,             .side_left,     .side_right,
    .back_left,     .back_right,     .top_front_left, .top_front_right, .top_side_left, .top_side_right,
    .top_back_left, .top_back_right, .wide_left,      .wide_right,      .lfe2,
};
const capacity = native.max_channels;
const pending_max = 32;
const frame_max = native.max_samples;

const Parameters = struct {
    position: object_api.Direction = .{ 1, 0, 0 },
    gain: f32 = 0,
    size: f32 = 0,
    snap: bool = false,
};

const State = struct {
    valid: bool = false,
    source: Parameters = .{},
    destination: Parameters = .{},
    anchor: u64 = 0,
    duration: u16 = 0,

    fn sample(self: State, frame: u64) Parameters {
        if (self.duration == 0 or (frame -| self.anchor) >= self.duration) return self.destination;
        const blend = @as(f32, @floatFromInt(frame -| self.anchor)) / @as(f32, @floatFromInt(self.duration));
        return .{
            .position = if (self.destination.snap) self.destination.position else self.source.position + (self.destination.position - self.source.position) * @as(object_api.Direction, @splat(blend)),
            .gain = self.source.gain + (self.destination.gain - self.source.gain) * blend,
            .size = self.source.size + (self.destination.size - self.source.size) * blend,
        };
    }

    fn set(self: *State, at: u64, duration: u16, value: Parameters) void {
        self.source = if (self.valid) self.sample(at) else value;
        self.destination = value;
        self.anchor = at;
        self.duration = if (self.valid) duration else 0;
        self.valid = true;
    }
};

const Update = struct {
    sample: u64,
    ramp: u16,
    parameters: [capacity]Parameters,
};

pub const Lease = struct { consumed: usize, block: decoded.Block };

/// Built-in bounded TrueHD fourth-presentation backend. The caller owns this object
/// (large; store on the decode worker's heap). No allocation in decode/read.
/// Borrowed PCM, planes and metadata live until the next decode/reset.
pub const Backend = struct {
    parser: au.Parser = .{},
    decoder: native.Decoder = .{},
    scratch: [8192]u8 = undefined,
    pcm: native.Pcm = undefined,
    meta: oamd.Metadata = .{},
    scene: ?au.FourthMeaning = null,
    queued: [pending_max]Update = undefined,
    pending: usize = 0,
    states: [capacity]State = @splat(.{}),
    bed: [capacity * frame_max]f32 = undefined,
    audio: [capacity][frame_max]f32 = undefined,
    keys: [capacity][frame_max]object_api.Keyframe = undefined,
    planes: [capacity]object_api.Plane = undefined,
    lease_format: ?decoded.Format = null,
    media_expected: ?u64 = null,

    pub fn reset(self: *Backend) void {
        self.parser.reset();
        self.decoder.reset();
        self.scene = null;
        self.pending = 0;
        self.states = @splat(.{});
        self.lease_format = null;
        self.media_expected = null;
    }

    pub fn spatialFormat(self: *const Backend) ?decoded.Format {
        return self.lease_format;
    }

    pub fn decode(self: *Backend, packet: []const u8, media_frame: u64) Error!Lease {
        const result = try self.decodeWindow(packet, media_frame);
        if (result.block.first_media_frame != media_frame) {
            self.reset();
            return error.MetadataNotReady;
        }
        return result;
    }

    /// For bounded admission only: return only the suffix with real metadata.
    /// An empty suffix must never be published. The caller must separately
    /// supply genuine conventional PCM for every preceding frame.
    pub fn decodeWindow(self: *Backend, packet: []const u8, media_frame: u64) Error!Lease {
        errdefer self.reset();
        if (self.media_expected) |expected| {
            if (expected != media_frame) return error.OutputDiscontinuity;
        }
        const u = try self.parser.inspect(packet, &self.scratch);
        const meaning = u.stream.fourth orelse return error.NoComposition;
        if (meaning.isf != null) return error.UnsupportedIsfPresentation;
        if (!u.stream.hasFourthPresentation() or meaning.distribute or
            @as(usize, @popCount(meaning.bed_mask)) + meaning.dynamic != meaning.total) return error.UnsupportedPresentation;
        if (self.scene) |old| {
            if (old.bed_mask != meaning.bed_mask or old.dynamic != meaning.dynamic or old.total != meaning.total)
                return error.UnsupportedPresentation;
        } else self.scene = meaning;
        try self.decoder.decode(&u, &self.pcm);
        if (self.pcm.channel_count != meaning.total) return error.MismatchedMetadata;
        const frames = self.pcm.count;
        if (frames == 0) return error.BadBlockSize;
        const end = std.math.add(u64, media_frame, frames) catch return error.IntegerOverflow;
        const beds: usize = @popCount(meaning.bed_mask);
        const layout: ?format_api.Layout = if (beds != 0) try speakerLayout(meaning.bed_mask) else null;
        const discontinuity = self.media_expected == null;
        if (meaning.dynamic == 0) {
            if (u.count != 0 or layout == null) return error.MismatchedMetadata;
            for (self.pcm.rows[0..frames], 0..) |row, i| {
                for (row[0..beds], self.bed[i * beds ..][0..beds]) |sample, *dst| dst.* = scaled(sample);
            }
            self.lease_format = .{ .pcm = layout.? };
            self.media_expected = end;
            return .{
                .consumed = u.consumed,
                .block = .{
                    .sample_rate = self.pcm.sample_rate,
                    .first_media_frame = media_frame,
                    .frames = frames,
                    .discontinuity = discontinuity,
                    .payload = .{ .pcm = .{ .layout = layout.?, .interleaved = self.bed[0 .. frames * beds] } },
                },
            };
        }
        for (u.oamd()) |raw| {
            try oamd.parse(raw, media_frame, &self.meta);
            try self.ingest(meaning, media_frame);
        }
        const prefix: usize = if (self.states[0].valid) 0 else if (self.pending == 0) frames else @intCast(@min(end, self.queued[0].sample) - media_frame);
        var used: usize = 0;
        for (prefix..frames) |i| {
            const t = media_frame + i;
            while (used < self.pending and self.queued[used].sample <= t) : (used += 1) {
                const update = &self.queued[used];
                for (self.states[0..meaning.total], update.parameters[0..meaning.total]) |*state, value|
                    state.set(update.sample, update.ramp, value);
            }
            if (!self.states[0].valid) return error.MetadataNotReady;
            for (0..beds) |j| {
                self.bed[i * beds + j] = scaled(self.pcm.rows[i][j]) * self.states[j].sample(t).gain;
            }
            for (0..meaning.dynamic) |j| {
                const channel = j + beds;
                const value = self.states[channel].sample(t);
                // Crossing the room center leaves direction undefined; do not
                // manufacture an audible default orientation.
                if (value.gain > 0 and object_api.dot(value.position, value.position) <= 1e-12) return error.UnsupportedRenderingIntent;
                self.audio[j][i] = scaled(self.pcm.rows[i][channel]);
                self.keys[j][i] = .{
                    .frame = t,
                    .position = if (value.gain == 0 and object_api.dot(value.position, value.position) <= 1e-12)
                        .{ 1, 0, 0 }
                    else
                        value.position,
                    .gain = value.gain,
                    .size = value.size,
                };
            }
        }
        if (used != 0) {
            std.mem.copyForwards(Update, self.queued[0 .. self.pending - used], self.queued[used..self.pending]);
            self.pending -= used;
        }
        for (self.planes[0..meaning.dynamic], 0..) |*plane, j| {
            plane.* = .{
                .id = @intCast(j + beds), // authored OAMD ordinal, within one decode epoch
                .samples = self.audio[j][prefix..frames],
                .keys = self.keys[j][prefix..frames],
            };
        }
        self.lease_format = .{ .objects = .{ .bed_layout = layout, .maximum_objects = meaning.dynamic } };
        self.media_expected = end;
        return .{
            .consumed = u.consumed,
            .block = .{
                .sample_rate = self.pcm.sample_rate,
                .first_media_frame = media_frame + prefix,
                .frames = frames - prefix,
                .discontinuity = discontinuity,
                .payload = .{ .objects = .{
                    .first_frame = media_frame + prefix,
                    .frames = frames - prefix,
                    .bed = if (layout) |bed_layout| .{ .layout = bed_layout, .interleaved = self.bed[prefix * beds .. frames * beds] } else null,
                    .planes = self.planes[0..meaning.dynamic],
                } },
            },
        };
    }

    /// The PCM decoder and the OAMD ramp state have both advanced to the
    /// end of this AU. Trim only the borrowed views, never the predictor or
    /// renderer states; the next AU must remain bit-identical to normal play.
    pub fn afterPreroll(self: *Backend, lease: decoded.Block, target: u64) Error!decoded.Block {
        if (target < lease.first_media_frame or target - lease.first_media_frame >= lease.frames)
            return error.OutputDiscontinuity;
        var block = lease;
        const skip: usize = @intCast(target - lease.first_media_frame);
        block.discontinuity = true;
        block.first_media_frame = target;
        block.frames -= skip;
        switch (block.payload) {
            .pcm => |*pcm| pcm.interleaved = pcm.interleaved[skip * pcm.layout.channels() ..],
            .objects => |*scene| {
                scene.first_frame = target;
                scene.frames -= skip;
                if (scene.bed) |*bed| bed.interleaved = bed.interleaved[skip * bed.layout.channels() ..];
                for (self.planes[0..scene.planes.len]) |*plane| {
                    plane.samples = plane.samples[skip..];
                    plane.keys = plane.keys[skip..];
                }
            },
            .ambisonics => return error.UnsupportedPresentation,
        }
        return block;
    }

    fn ingest(self: *Backend, meaning: au.FourthMeaning, media: u64) Error!void {
        const m = &self.meta;
        if (m.program.isf_index != null) return error.UnsupportedIsfPresentation;
        if (m.object_count != meaning.total or m.program.dynamic_count != meaning.dynamic or !m.program.supportsIndependentMapping() or
            m.program.bed_count != @popCount(meaning.bed_mask) or m.program.beds[0] != meaning.bed_mask) return error.MismatchedMetadata;
        // The generic renderer has no authored trim, alternate scene, spatial
        // extent axes, screen/zone mapping, divergence or distance intent.
        // Such a program fails this route instead of passing as faithful.
        if (m.trim) |trim| {
            // A normal warp and default trim with no per-object override
            // carries no additional transform. Never discard a manual trim.
            if (trim.warp_mode != 0 or trim.reserved != 0 or trim.global_mode != 0 or trim.per_object)
                return error.UnsupportedRenderingIntent;
        }
        const known_tags: u16 = (1 << 1) | (1 << 2) | (1 << 5);
        if (m.alternate or m.divergence_present or m.seen_tags & ~known_tags != 0) return error.UnsupportedRenderingIntent;
        for (m.updates[0..m.update_count], 0..) |update, b| {
            if (update.sample < media or (self.pending > 0 and update.sample <= self.queued[self.pending - 1].sample))
                return error.UnorderedUpdates;
            if (self.pending == self.queued.len) return error.MetadataOverflow;
            const queued = &self.queued[self.pending];
            queued.sample = update.sample;
            queued.ramp = update.ramp_samples;
            for (queued.parameters[0..meaning.total], 0..) |*value, i| {
                const e = m.element(i, b).?;
                if (e.distance != null or e.zone != 0 or !e.elevation or e.screen_factor != null or
                    e.size[0] != e.size[1] or e.size[1] != e.size[2]) return error.UnsupportedRenderingIntent;
                value.* = .{
                    .position = if (i < m.program.bed_count) .{ 1, 0, 0 } else e.listenerAxes(),
                    .gain = if (e.active) e.gain() else 0,
                    .size = e.size[0],
                    .snap = e.snap,
                };
            }
            self.pending += 1;
        }
    }
};

fn scaled(value: i32) f32 {
    return @as(f32, @floatFromInt(value)) / 8388608.0;
}

fn speakerLayout(mask: u17) Error!format_api.Layout {
    var order: [roles.len]format_api.Speaker = undefined;
    var count: usize = 0;
    for (roles, 0..) |speaker, i| {
        if (mask & (@as(u17, 1) << @as(u5, @intCast(i))) == 0) continue;
        order[count] = speaker;
        count += 1;
    }
    const speakers = format_api.SpeakerLayout.init(order[0..count]) catch return error.InvalidOutputLayout;
    return .{ .custom = speakers };
}

test "signed24 normalization and typed speaker identities do not guess order" {
    try std.testing.expectEqual(@as(f32, -1), scaled(-8388608));
    try std.testing.expectEqual(@as(f32, 0.5), scaled(4194304));
    const layout = try speakerLayout(0xc9);
    try std.testing.expectEqualSlices(format_api.Speaker, &.{ .front_left, .lfe, .back_left, .back_right }, layout.speakers());
}
