// SPDX-License-Identifier: LicenseRef-Mocha-1.0
//! IAMF v2.0 standalone objects with an optional single-layer bed. FFmpeg's IAMF demuxer
//! does not expose type 2. Keep container probing/AVIO and the actual codec
//! decoders in FFmpeg; parse only the standalone OBU syntax here.
//! https://aomediacodec.github.io/iamf/v2.0.0.html
const std = @import("std");
const c = @import("../../c.zig").api;
const Decoder = @import("decoder.zig").Decoder;
const obj = @import("../../spatial/objects.zig");
const contract = @import("../block.zig");
const format = @import("../../graph/format.zig");
const parameters = @import("parameters.zig");
const Cursor = parameters.Cursor;
const Parameter = parameters.Parameter;
const max_objects = 28;
const max_obu = 1 << 21;
const max_motion = 256;

const Obu = struct {
    kind: u8,
    front: usize = 0,
    back: usize = 0,
    data: Cursor,
};

const Element = struct {
    id: u32,
    first_lane: usize,
    bed: bool,
    channels: usize,
    offset: usize,
    position: ?usize = null,
    gain: ?usize = null,
};

const Substream = struct {
    id: u32,
    channels: usize,
    destination: usize,
};

/// IAMF places paired channels before C/LFE. The named graph layouts put
/// C/LFE after FL/FR. Validate the pairing as well as the total channel count.
fn bedLayout(code: u8) !format.Layout {
    return switch (code) {
        0 => .mono,
        1 => .stereo,
        2 => .five_one,
        3 => .{ .custom = try format.SpeakerLayout.init(&.{ .front_left, .front_right, .front_center, .lfe, .side_left, .side_right, .top_front_left, .top_front_right }) },
        4 => .five_one_four,
        5 => .seven_one,
        6 => .{ .custom = try format.SpeakerLayout.init(&.{ .front_left, .front_right, .front_center, .lfe, .side_left, .side_right, .back_left, .back_right, .top_front_left, .top_front_right }) },
        7 => .seven_one_four,
        8 => .{ .custom = try format.SpeakerLayout.init(&.{ .front_left, .front_right, .front_center, .lfe, .top_front_left, .top_front_right }) },
        else => error.UnsupportedIamfBed,
    };
}

fn bedDestination(i: usize, pairs: usize) usize {
    if (i == 0) return 0;
    return if (i < pairs) 2 + 2 * i else 2 + i - pairs;
}

pub const Raw = struct {
    bed: ?format.Layout = null,
    streams: std.ArrayList(Substream) = .empty,
    buffer: std.ArrayList(u8) = .empty,
    elements: std.ArrayList(Element) = .empty,
    parameters: std.ArrayList(Parameter) = .empty,
    output_gain: usize = undefined,
    codec_id: u32 = 0,
    codec: c.AVCodecID = undefined,
    bytes: usize = 0,
    frames: usize = 0,
    planes: [max_objects]obj.Plane = undefined,
    keys: [max_objects][max_motion]obj.Keyframe = undefined,
    first_unit: i64 = 0,
    next_media: u64 = 0,
    offset: usize = 0,
    end: usize = 0,
    animated: bool = false,

    // OBU octet, at most eight length octets, and six sequence bytes.
    pub const probe_capacity: usize = 15;

    pub fn incompleteProbe(bytes: []const u8) bool {
        if (bytes.len == 0 or bytes[0] != 0xf8 or bytes.len >= probe_capacity) return false;
        var cursor = Cursor{ .data = bytes[1..] };
        const size = cursor.leb() catch |err| return err == error.TruncatedIamfObu;
        if (size < 6) return false;
        const signature = "iamf";
        const n = @min(cursor.data.len, signature.len);
        if (!std.mem.eql(u8, cursor.data[0..n], signature[0..n])) return false;
        if (cursor.data.len >= 5 and (cursor.data[4] < 3 or cursor.data[4] > 5)) return false;
        return cursor.data.len < 6;
    }

    /// Peek only within AVIO's rewind window. The nonseekable callback
    /// coalesces a fragmented candidate prefix before this first buffered read.
    pub fn probe(io: *c.AVIOContext) !bool {
        var buf: [probe_capacity]u8 = undefined;
        const n = c.avio_read_partial(io, &buf, buf.len);
        if (n <= 0) return false;
        var len: usize = @intCast(n);
        if (buf[0] == 0xf8 and len < buf.len and io.seekable != 0) {
            const more = c.avio_read(io, buf[len..].ptr, @intCast(buf.len - len));
            if (more > 0) len += @intCast(more);
        }
        if (c.avio_seek(io, 0, c.SEEK_SET) != 0) return error.SeekFailed;
        if (buf[0] != 0xf8) return false;
        var cursor = Cursor{ .data = buf[1..len] };
        if ((cursor.leb() catch return false) < 6 or cursor.data.len < 6) return false;
        return std.mem.eql(u8, cursor.data[0..4], "iamf") and cursor.data[4] >= 3 and cursor.data[4] <= 5;
    }

    pub fn destroy(self: *Raw, a: std.mem.Allocator) void {
        for (self.parameters.items) |*p| p.deinit(a);
        self.parameters.deinit(a);
        self.elements.deinit(a);
        self.streams.deinit(a);
        self.buffer.deinit(a);
        a.destroy(self);
    }

    fn next(self: *Raw, d: *Decoder) !?Obu {
        const io = d.source.pb;
        var head: [9]u8 = undefined;
        const result = c.avio_read(io, &head, 1);
        if (result == c.AVERROR_EOF) return null;
        if (result != 1) return error.IamfReadFailed;
        const kind = head[0] >> 3;
        if (head[0] & 4 != 0) return error.UnsupportedIamfRedundantCopy;
        if (kind == 2 and head[0] & 2 != 0) return error.UnsupportedIamfPreferredRenderer;
        var n: usize = 1;
        while (n < head.len) {
            if (c.avio_read(io, head[n..].ptr, 1) != 1) return error.TruncatedIamfObu;
            n += 1;
            if (head[n - 1] & 128 == 0) break;
        }
        var header = Cursor{ .data = head[1..n] };
        const size = try header.leb();
        if (size > max_obu - n) return error.InvalidIamfObuSize;
        try self.buffer.resize(d.a, size);
        if (size != 0 and c.avio_read(io, self.buffer.items.ptr, @intCast(size)) != size) return error.TruncatedIamfObu;
        var obu: Obu = .{ .kind = kind, .data = .{ .data = self.buffer.items } };
        if (kind >= 5 and kind <= 23 and head[0] & 2 != 0) {
            obu.back = try obu.data.leb();
            obu.front = try obu.data.leb();
        }
        if (head[0] & 1 != 0) _ = try obu.data.take(try obu.data.leb());
        return obu;
    }

    fn descriptor(self: *Raw, d: *Decoder, cur: *Cursor) !void {
        self.codec_id = try cur.leb();
        if (!std.mem.eql(u8, try cur.take(4), "ipcm")) return error.UnsupportedIamfObjectCodec;
        self.frames = try cur.leb();
        if (self.frames == 0 or self.frames > 8192 or !std.mem.eql(u8, try cur.take(2), &.{ 0, 0 }))
            return error.UnsupportedIamfObjectFrame;
        const flags = try cur.byte();
        if (flags > 1) return error.UnsupportedIamfSampleFormat;
        const bits = try cur.byte();
        self.codec = switch (bits) {
            16 => if (flags == 1) c.AV_CODEC_ID_PCM_S16LE else c.AV_CODEC_ID_PCM_S16BE,
            24 => if (flags == 1) c.AV_CODEC_ID_PCM_S24LE else c.AV_CODEC_ID_PCM_S24BE,
            32 => if (flags == 1) c.AV_CODEC_ID_PCM_S32LE else c.AV_CODEC_ID_PCM_S32BE,
            else => return error.UnsupportedIamfSampleFormat,
        };
        self.bytes = bits / 8;
        d.rate = std.mem.readInt(u32, (try cur.take(4))[0..4], .big);
        if (d.rate < 8000 or d.rate > 384000) return error.InvalidIamfSampleRate;
        try cur.done();
    }

    fn element(self: *Raw, d: *Decoder, cur: *Cursor, profile: u8) !void {
        const id = try cur.leb();
        const kind = try cur.byte() >> 5;
        if (kind != 2 and (kind != 0 or self.bed != null)) return error.UnsupportedIamfMixedElementTypes;
        if (profile == 3 and ((kind == 0 and d.output_channels != 0) or (kind == 2 and self.bed != null)))
            return error.UnsupportedIamfMixedElementTypes;
        for (self.elements.items) |e| if (id == e.id) return error.DuplicateIamfElement;
        if (try cur.leb() != self.codec_id) return error.InvalidIamfObjectConfig;
        const count = try cur.leb();
        if (count == 0 or count > 7 or (kind == 2 and count != 1)) return error.InvalidIamfSubstreams;
        const start = self.streams.items.len;
        for (0..count) |_| {
            const substream = try cur.leb();
            for (self.streams.items) |stream| if (stream.id == substream) return error.DuplicateIamfSubstream;
            try self.streams.append(d.a, .{ .id = substream, .channels = 1, .destination = 0 });
        }
        if (try cur.leb() != 0) return error.UnsupportedIamfElementParameter;
        const offset = d.output_channels;
        var channels: usize = undefined;
        if (kind == 2) {
            // A dual object uses the high bit to distinguish its second channel.
            // No renumbering if the presentation changes element ordering.
            if (id >= 1 << 31) return error.UnsupportedIamfObjectIdentifier;
            var config = Cursor{ .data = try cur.take(try cur.leb()) };
            channels = try config.byte();
            if (channels == 0 or channels > 2) return error.InvalidIamfObjectCount;
            d.output_channels += channels;
            self.streams.items[start].channels = channels;
        } else {
            if (try cur.byte() >> 5 != 1) return error.UnsupportedIamfScalableLayers;
            const layer = try cur.byte();
            if (layer & 12 != 0 or try cur.byte() != count) return error.InvalidIamfBed;
            const pairs = try cur.byte();
            const layout = try bedLayout(layer >> 4);
            channels = layout.channels();
            if (pairs != (if (channels < 3) channels / 2 else (channels - 2) / 2) or count + pairs != channels)
                return error.InvalidIamfBed;
            self.bed = layout;
            for (self.streams.items[start..], 0..) |*stream, i| {
                stream.channels = if (i < pairs) 2 else 1;
                stream.destination = bedDestination(i, pairs);
            }
        }
        d.input_channels += channels;
        if (d.input_channels > (if (profile == 5) @as(usize, max_objects) else 18)) return error.InvalidIamfObjectCount;
        try cur.done();
        try self.elements.append(d.a, .{ .id = id, .first_lane = start, .bed = kind == 0, .channels = channels, .offset = offset });
    }

    fn parameter(self: *Raw, a: std.mem.Allocator, cur: *Cursor, count: usize) !usize {
        var p = try Parameter.parse(a, cur, count);
        errdefer p.deinit(a);
        // Repeated identical definitions assign a single curve to several
        // elements. Reject collisions rather than guessing which one applies.
        for (self.parameters.items, 0..) |*other, i| {
            if (other.id != p.id) continue;
            if (!other.sameDefinition(&p)) return error.ConflictingIamfParameter;
            p.deinit(a);
            return i;
        }
        try self.parameters.append(a, p);
        return self.parameters.items.len - 1;
    }

    fn mix(self: *Raw, d: *Decoder, cur: *Cursor) !void {
        _ = try cur.leb();
        const labels = try cur.leb();
        if (labels > 128) return error.UnsupportedIamfLabels;
        try cur.strings(labels * 2);
        if (try cur.leb() != 1) return error.UnsupportedIamfMultipleSubmixes;
        if (self.elements.items.len == 0 or try cur.leb() != self.elements.items.len) return error.UnsupportedIamfElementSelection;
        for (0..self.elements.items.len) |_| {
            const id = try cur.leb();
            const e = for (self.elements.items) |*entry| {
                if (entry.id == id) break entry;
            } else return error.InvalidIamfPresentation;
            if (e.gain != null) return error.DuplicateIamfElement;
            try cur.strings(labels);
            const rendering = try cur.byte();
            // Object modes 0 and 1 both mean world-locked binaural.
            if (rendering >> 6 == 3 or rendering & 0x38 != 0) return error.UnsupportedIamfRenderingConfig;
            const mode: @import("decoder.zig").HeadphonesMode = switch (rendering >> 6) {
                0 => if (e.bed) .stereo else .binaural,
                1 => .binaural,
                2 => .head_locked,
                else => return error.UnsupportedIamfRenderingConfig,
            };
            if (d.headphones_mode != null and d.headphones_mode.? != mode) return error.UnsupportedIamfMixedHeadLocks;
            d.headphones_mode = mode;
            var config = Cursor{ .data = try cur.take(try cur.leb()) };
            if (e.bed) {
                if (config.data.len != 0 and try config.leb() != 0) return error.UnsupportedIamfRenderingConfig;
            } else {
                if (try config.leb() != 1) return error.UnsupportedIamfPosition;
                e.position = try self.parameter(d.a, &config, e.channels);
            }
            try config.done();
            e.gain = try self.parameter(d.a, cur, 0);
        }
        self.output_gain = try self.parameter(d.a, cur, 0);
        const layouts = try cur.leb();
        if (layouts == 0 or layouts > 64) return error.InvalidIamfPresentation;
        for (0..layouts) |_| {
            if (try cur.byte() >> 6 < 2) return error.UnsupportedIamfLayout;
            const flags = try cur.byte();
            _ = try cur.take(4);
            if (flags & 1 != 0) _ = try cur.take(2);
            if (flags & 2 != 0) _ = try cur.take(3 * @as(usize, try cur.byte()));
            if (flags & 0xfc != 0) return error.UnsupportedIamfLoudnessExtension;
        }
        if (cur.data.len != 0) try cur.strings(2 * @as(usize, try cur.byte()));
        try cur.done();
    }

    pub fn open(self: *Raw, d: *Decoder) !void {
        var header = (try self.next(d)) orelse return error.TruncatedIamfObu;
        if (header.kind != 31 or !std.mem.eql(u8, try header.data.take(4), "iamf")) return error.InvalidIamfHeader;
        const profile = try header.data.byte();
        const additional = try header.data.byte();
        if (profile < 3 or profile > 5 or additional < 3 or additional > 5) return error.UnsupportedIamfProfile;
        try header.data.done();
        var codec = (try self.next(d)) orelse return error.TruncatedIamfObu;
        if (codec.kind != 0) return error.InvalidIamfCodec;
        try self.descriptor(d, &codec.data);
        while (true) {
            var obu = (try self.next(d)) orelse return error.TruncatedIamfObu;
            switch (obu.kind) {
                1 => try self.element(d, &obu.data, profile),
                2 => {
                    try self.mix(d, &obu.data);
                    break;
                },
                else => return error.UnsupportedIamfDescriptor,
            }
        }
        self.first_unit = c.avio_seek(d.source.pb, 0, c.SEEK_CUR);
        if (self.first_unit < 0) return error.IamfReadFailed;
        try d.lanes.ensureTotalCapacity(d.a, self.streams.items.len);
        for (self.streams.items) |e| {
            const stream = c.avformat_new_stream(d.source, null) orelse return error.OutOfMemory;
            stream.*.time_base = .{ .num = 1, .den = @intCast(d.rate) };
            const p = stream.*.codecpar;
            p.*.codec_type = c.AVMEDIA_TYPE_AUDIO;
            p.*.codec_id = self.codec;
            p.*.sample_rate = @intCast(d.rate);
            p.*.bits_per_coded_sample = @intCast(self.bytes * 8);
            c.av_channel_layout_default(&p.*.ch_layout, @intCast(e.channels));
            d.lanes.appendAssumeCapacity(.{ .stream = stream, .channels = e.channels });
            try d.lanes.items[d.lanes.items.len - 1].open();
        }
        d.packet = c.av_packet_alloc() orelse return error.OutOfMemory;
        try d.samples.resize(d.a, d.input_channels * self.frames);
    }

    pub fn seek(self: *Raw, d: *Decoder, frame: u64) !void {
        if (d.source.pb.*.seekable == 0 or c.avio_seek(d.source.pb, self.first_unit, c.SEEK_SET) != self.first_unit)
            return error.IamfSeekUnavailable;
        for (d.lanes.items) |*lane| {
            c.avcodec_flush_buffers(lane.context);
            lane.cached = null;
            lane.next_pts = null;
        }
        for (self.parameters.items) |*p| p.reset();
        self.offset = 0;
        self.end = 0;
        self.next_media = 0;
        d.skip_before = frame;
        d.next_frame = null;
    }

    fn unit(self: *Raw, d: *Decoder) !bool {
        self.animated = false;
        for (self.parameters.items) |*p| {
            p.begin(self.frames);
            if (p.spans.items.len > 0) self.animated = true;
        }
        for (d.lanes.items) |*lane| lane.cached = null;
        var count: usize = 0;
        var started = false;
        var front: usize = 0;
        var back: usize = 0;
        while (count < self.streams.items.len) {
            var obu = (try self.next(d)) orelse {
                if (started or self.animated) return error.IncompleteIamfTemporalUnit;
                return false;
            };
            switch (obu.kind) {
                4 => {
                    if (started) return error.IncompleteIamfTemporalUnit;
                    try obu.data.done();
                },
                3 => {
                    if (count != 0) return error.IncompleteIamfTemporalUnit;
                    const id = try obu.data.leb();
                    const parameter_ptr = for (self.parameters.items) |*p| {
                        if (p.id == id) break p;
                    } else return error.UnsupportedIamfParameter;
                    try parameter_ptr.block(d.a, &obu.data, d.rate, self.frames);
                    self.animated = true;
                },
                5...23 => {
                    const substream = if (obu.kind == 5) try obu.data.leb() else obu.kind - 6;
                    const index = for (self.streams.items, 0..) |e, i| {
                        if (e.id == substream) break i;
                    } else return error.InvalidIamfSubstream;
                    const lane = &d.lanes.items[index];
                    if (lane.cached != null) return error.DuplicateIamfAudioFrame;
                    if (obu.front > self.frames or obu.back > self.frames - obu.front or
                        obu.data.data.len != self.frames * lane.channels * self.bytes) return error.InvalidIamfObjectFrame;
                    if (count > 0 and (front != obu.front or back != obu.back)) return error.MisalignedIamfSubstreams;
                    front = obu.front;
                    back = obu.back;
                    const packet = d.packet.?;
                    if (c.av_new_packet(packet, @intCast(obu.data.data.len)) < 0) return error.OutOfMemory;
                    defer c.av_packet_unref(packet);
                    @memcpy(packet.data[0..obu.data.data.len], obu.data.data);
                    try lane.receive(d.a, packet, d.rate);
                    if (lane.cached.?.coded_frames != self.frames or lane.data.items.len != lane.channels * self.frames)
                        return error.InvalidIamfDecodedFrame;
                    count += 1;
                },
                else => return error.UnsupportedIamfTemporalObu,
            }
            started = true;
        }
        const valid = self.frames - front - back;
        const discard: usize = @intCast(@min(valid, d.skip_before -| self.next_media));
        self.next_media = try std.math.add(u64, self.next_media, discard);
        self.offset = front + discard;
        self.end = self.frames - back;
        return true;
    }

    pub fn read(self: *Raw, d: *Decoder) !?contract.Block {
        while (self.offset == self.end) if (!try self.unit(d)) return null;
        // Dense keys are deliberate: the graph's generic interpolator is not
        // IAMF SLERP. Bound the borrowed slice to the scene queue's key limit.
        const limit = if (self.animated) @as(usize, max_motion) else contract.max_pcm_scene_frames;
        const n = @min(self.end - self.offset, limit);
        const keys = if (self.animated) n else 1;
        const first = self.next_media;
        const next_frame = try std.math.add(u64, first, n);
        const bed_storage = d.samples.items[d.output_channels * self.frames ..];
        for (self.elements.items) |e| {
            if (e.bed) {
                var copied: usize = 0;
                for (self.streams.items[e.first_lane..], d.lanes.items[e.first_lane..]) |stream, lane| {
                    for (0..n) |i| {
                        const src = (self.offset + i) * stream.channels;
                        const dst = i * e.channels + stream.destination;
                        @memcpy(bed_storage[dst..][0..stream.channels], lane.data.items[src..][0..stream.channels]);
                    }
                    copied += stream.channels;
                    if (copied == e.channels) break;
                }
                continue;
            }
            const lane = d.lanes.items[e.first_lane];
            for (0..e.channels) |ch| {
                const index = e.offset + ch;
                const samples = d.samples.items[index * self.frames ..][0..n];
                for (samples, self.offset..) |*out, f| out.* = lane.data.items[f * e.channels + ch];
                self.planes[index] = .{
                    .id = e.id | (@as(u32, @intCast(ch)) << 31),
                    .samples = samples,
                    .keys = self.keys[index][0..keys],
                };
            }
        }
        for (0..keys) |i| {
            const sample = self.offset + i;
            const master = (try self.parameters.items[self.output_gain].at(sample)).gain;
            for (self.elements.items) |e| {
                const db = (try self.parameters.items[e.gain.?].at(sample)).gain + master;
                const gain: f32 = @floatCast(std.math.pow(f64, 10, db / 20));
                if (e.bed) {
                    const range = if (keys == 1) bed_storage[0 .. n * e.channels] else bed_storage[i * e.channels ..][0..e.channels];
                    for (range) |*v| v.* *= gain;
                    continue;
                }
                const positions = (try self.parameters.items[e.position.?].at(sample)).position;
                for (0..e.channels) |ch| self.keys[e.offset + ch][i] = .{ .frame = first + i, .position = positions[ch], .gain = gain };
            }
        }
        const block: contract.Block = .{
            .sample_rate = d.rate,
            .first_media_frame = first,
            .frames = n,
            .discontinuity = d.next_frame == null,
            .payload = if (d.output_channels == 0)
                .{ .pcm = .{ .layout = self.bed.?, .interleaved = bed_storage[0 .. n * d.input_channels] } }
            else
                .{ .objects = .{
                    .first_frame = first,
                    .frames = n,
                    .planes = self.planes[0..d.output_channels],
                    .bed = if (self.bed) |layout| .{ .layout = layout, .interleaved = bed_storage[0 .. n * layout.channels()] } else null,
                } },
        };
        try block.validate(d.signalFormat());
        self.offset += n;
        self.next_media = next_frame;
        d.next_frame = next_frame;
        return block;
    }
};

test "named IAMF bed destination order places C and LFE before sides, rear and height pairs" {
    const expected = [_]usize{ 0, 4, 6, 8, 10, 2, 3 };
    for (expected, 0..) |destination, i| try std.testing.expectEqual(destination, bedDestination(i, 5));
}
