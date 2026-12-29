// SPDX-License-Identifier: Apache-2.0
const std = @import("std");
const c = @import("../../c.zig").api;
const native = @import("backend.zig");
const labels = @import("../../graph/format.zig");
const decoded = @import("../block.zig");
const max_frames = 2048;
const max_channels = 8;

/// Admission buffer for raw streams that start before their first OAMD.
/// The first AVPacket stays on Demuxer. Keep the following AUs until the
/// caller actually selects native output, so an unsupported target or late
/// probe failure can still start conventional decode at exactly sample zero.
pub const Prefix = struct {
    packets: [63]?*c.AVPacket = @splat(null),
    len: usize = 0,
    next: usize = 0,
    count: usize = 0,
    emitted: usize = 0,
    layout: ?labels.Layout = null,
    lfe: usize = 0,
    samples: [max_frames * max_channels]f32 = undefined,
    mapped: [160 * max_channels]f32 = undefined,
    suffix: ?native.Lease = null,

    pub fn discardPackets(self: *Prefix) void {
        for (self.packets[0..self.len]) |*ref| c.av_packet_free(ref);
        self.len = 0;
        self.next = 0;
    }

    pub fn replay(self: *Prefix, packet: *c.AVPacket) bool {
        if (self.next == self.len) return false;
        const slot = &self.packets[self.next];
        c.av_packet_move_ref(packet, slot.*.?);
        c.av_packet_free(slot);
        self.next += 1;
        return true;
    }

    pub fn fetch(self: *Prefix, ctx: *c.AVFormatContext) !*c.AVPacket {
        if (self.len == self.packets.len or self.count >= max_frames) return error.MetadataNotReady;
        const slot = &self.packets[self.len];
        slot.* = c.av_packet_alloc() orelse return error.OutOfMemory;
        const rc = c.av_read_frame(ctx, slot.*.?);
        if (rc < 0) {
            c.av_packet_free(slot);
            return if (rc == c.AVERROR_EOF) error.MetadataNotReady else error.ReadFailed;
        }
        self.len += 1;
        return slot.*.?;
    }

    /// Only accept a verified one-AU-to-one-frame base decoder. Its channel
    /// labels must be known, stable and contain a slot for the authored LFE.
    pub fn append(self: *Prefix, frame: *const c.AVFrame, rate: u32, frames: usize, keep: usize) !void {
        if (frame.sample_rate != rate or frame.nb_samples != frames or frame.format != c.AV_SAMPLE_FMT_S32 or
            frame.data[0] == null or frame.ch_layout.nb_channels < 1 or frame.ch_layout.nb_channels > max_channels or
            keep > max_frames - self.count or keep > frames) return error.MetadataNotReady;
        const channels: usize = @intCast(frame.ch_layout.nb_channels);
        var order: [max_channels]labels.Speaker = undefined;
        for (order[0..channels], 0..) |*role, i| {
            role.* = switch (c.av_channel_layout_channel_from_index(&frame.ch_layout, @intCast(i))) {
                c.AV_CHAN_FRONT_LEFT => .front_left,
                c.AV_CHAN_FRONT_RIGHT => .front_right,
                c.AV_CHAN_FRONT_CENTER => .front_center,
                c.AV_CHAN_LOW_FREQUENCY => .lfe,
                c.AV_CHAN_SIDE_LEFT => .side_left,
                c.AV_CHAN_SIDE_RIGHT => .side_right,
                c.AV_CHAN_BACK_LEFT => .back_left,
                c.AV_CHAN_BACK_RIGHT => .back_right,
                else => return error.UnsupportedPresentation,
            };
        }
        const actual: labels.Layout = .{ .custom = try labels.SpeakerLayout.init(order[0..channels]) };
        if (self.layout) |prior| {
            if (!prior.eql(&actual)) return error.UnsupportedPresentation;
        } else {
            self.lfe = std.mem.indexOfScalar(labels.Speaker, actual.speakers(), .lfe) orelse return error.UnsupportedPresentation;
            self.layout = actual;
        }
        const source: [*]const i32 = @ptrCast(@alignCast(frame.data[0]));
        for (self.samples[self.count * channels ..][0 .. keep * channels], 0..) |*dst, i|
            dst.* = @as(f32, @floatFromInt(source[i])) / 2147483648.0;
        self.count += keep;
    }

    /// The graph keeps one fixed bed layout. From the exact activation
    /// sample onward the bed contains only the real fourth-presentation LFE.
    /// Conventional downmix samples are not mixed into the object program.
    pub fn mapAuthored(self: *Prefix, lease: native.Lease) !native.Lease {
        const layout = self.layout orelse return error.UnsupportedPresentation;
        var result = lease;
        if (result.block.payload != .objects) return error.UnsupportedPresentation;
        const scene = &result.block.payload.objects;
        const bed = scene.bed orelse return error.UnsupportedPresentation;
        if (bed.layout.channels() != 1 or bed.layout.speakers()[0] != .lfe) return error.UnsupportedPresentation;
        const width = layout.channels();
        const dest = self.mapped[0 .. result.block.frames * width];
        @memset(dest, 0);
        for (bed.interleaved, 0..) |v, i| dest[i * width + self.lfe] = v;
        scene.bed = .{ .layout = layout, .interleaved = dest };
        return result;
    }

    pub fn begin(self: *Prefix, suffix: native.Lease, first_bytes: usize) !native.Lease {
        if (suffix.block.frames == 0 or suffix.block.first_media_frame != self.count or self.count == 0)
            return error.MetadataNotReady;
        var tail = try self.mapAuthored(suffix);
        tail.consumed = 0; // already staged while scanning for the first update
        tail.block.discontinuity = false;
        self.suffix = tail;
        var head = self.takeStaged().?;
        head.consumed = first_bytes;
        return head;
    }

    /// Keep the scene queue sized to the maximum TrueHD AU, not the
    /// potentially longer metadata lookahead. Only the first slice owns
    /// the original compressed packet, the rest are already staged here.
    pub fn takeStaged(self: *Prefix) ?native.Lease {
        const tail = self.suffix orelse return null;
        if (self.emitted == self.count) {
            self.suffix = null;
            return tail;
        }
        const layout = self.layout.?;
        const start = self.emitted;
        const end = @min(start + 160, self.count);
        self.emitted = end;
        return .{
            .consumed = 0,
            .block = .{
                .sample_rate = tail.block.sample_rate,
                .first_media_frame = start,
                .frames = end - start,
                .discontinuity = start == 0,
                .payload = .{ .objects = .{
                    .first_frame = start,
                    .frames = end - start,
                    .bed = .{ .layout = layout, .interleaved = self.samples[start * layout.channels() .. end * layout.channels()] },
                    .planes = &.{},
                } },
            },
        };
    }
};
