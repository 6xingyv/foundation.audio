// SPDX-License-Identifier: LicenseRef-Mocha-1.0
const std = @import("std");
const c = @import("../../c.zig").api;
const contract = @import("../block.zig");
const format = @import("../../graph/format.zig");
const hoa = @import("../../spatial/ambisonics.zig");
const Gain = @import("gain.zig").Gain;
const Raw = @import("raw.zig").Raw;

pub const probe_capacity = Raw.probe_capacity;
pub const incompleteStandaloneProbe = Raw.incompleteProbe;

const max_lanes = 32;
const max_frames = 65536;

const Timeline = struct {
    pts: i64,
    coded_frames: usize,
    front: usize,
    back: usize,

    fn eql(a: Timeline, b: Timeline) bool {
        return a.pts == b.pts and a.coded_frames == b.coded_frames and a.front == b.front and a.back == b.back;
    }
};

const Lane = struct {
    stream: *const c.AVStream,
    context: ?*c.AVCodecContext = null,
    frame: ?*c.AVFrame = null,
    data: std.ArrayList(f32) = .empty,
    channels: usize,
    cached: ?Timeline = null,
    next_pts: ?i64 = null,

    pub fn open(self: *Lane) !void {
        const p = self.stream.codecpar;
        switch (p.*.codec_id) {
            c.AV_CODEC_ID_OPUS,
            c.AV_CODEC_ID_AAC,
            c.AV_CODEC_ID_FLAC,
            c.AV_CODEC_ID_PCM_S16LE,
            c.AV_CODEC_ID_PCM_S16BE,
            c.AV_CODEC_ID_PCM_S24LE,
            c.AV_CODEC_ID_PCM_S24BE,
            c.AV_CODEC_ID_PCM_S32LE,
            c.AV_CODEC_ID_PCM_S32BE,
            => {},
            else => return error.UnsupportedIamfCodec,
        }
        const codec = c.avcodec_find_decoder(p.*.codec_id) orelse return error.UnsupportedIamfCodec;
        self.context = c.avcodec_alloc_context3(codec) orelse return error.OutOfMemory;
        if (c.avcodec_parameters_to_context(self.context, p) < 0) return error.InvalidIamfCodec;
        self.context.?.pkt_timebase = self.stream.time_base;
        self.context.?.flags2 |= c.AV_CODEC_FLAG2_SKIP_MANUAL;
        if (c.avcodec_open2(self.context, codec, null) < 0) return error.InvalidIamfCodec;
        self.frame = c.av_frame_alloc() orelse return error.OutOfMemory;
    }

    fn close(self: *Lane, a: std.mem.Allocator) void {
        self.data.deinit(a);
        c.av_frame_free(&self.frame);
        c.avcodec_free_context(&self.context);
    }

    pub fn receive(self: *Lane, a: std.mem.Allocator, p: *const c.AVPacket, rate: u32) !void {
        if (self.cached != null) return error.UnsupportedIamfPacketInterleave;
        if (c.avcodec_send_packet(self.context, p) < 0) return error.IamfDecodeFailed;
        const result = c.avcodec_receive_frame(self.context, self.frame);
        // IAMF codec configurations have one fixed-duration audio frame per
        // OBU. Do not guess which packet's timing a delayed decoder used.
        if (result < 0) return error.UnsupportedIamfCodecPacketization;
        defer c.av_frame_unref(self.frame);
        const frame = self.frame.?;
        if (frame.sample_rate != rate or frame.ch_layout.nb_channels != self.channels or
            frame.nb_samples <= 0 or frame.nb_samples > max_frames or frame.extended_data == null)
            return error.InvalidIamfDecodedFrame;
        const frames: usize = @intCast(frame.nb_samples);
        var front: usize = 0;
        var back: usize = 0;
        const trim = c.av_frame_get_side_data(frame, c.AV_FRAME_DATA_SKIP_SAMPLES);
        if (trim != null) {
            if (trim.*.size < 10 or trim.*.data == null) return error.InvalidIamfTrim;
            front = std.mem.readInt(u32, trim.*.data[0..4], .little);
            back = std.mem.readInt(u32, trim.*.data[4..8], .little);
        } else {
            var bytes: usize = 0;
            const skip = c.av_packet_get_side_data(p, c.AV_PKT_DATA_SKIP_SAMPLES, &bytes);
            if (skip != null) {
                if (bytes < 10) return error.InvalidIamfTrim;
                front = std.mem.readInt(u32, skip[0..4], .little);
                back = std.mem.readInt(u32, skip[4..8], .little);
            }
        }
        if (front > frames or back > frames - front) return error.InvalidIamfTrim;
        const sample_tb: c.AVRational = .{ .num = 1, .den = @intCast(rate) };
        const pts = if (p.pts == std.math.minInt(i64)) (self.next_pts orelse 0) else c.av_rescale_q(p.pts, self.stream.time_base, sample_tb);
        self.next_pts = try std.math.add(i64, pts, @intCast(frames));
        self.cached = .{ .pts = pts, .coded_frames = frames, .front = front, .back = back };
        const valid = frames - front - back;
        try self.data.resize(a, valid * self.channels);
        const planar = c.av_sample_fmt_is_planar(frame.format) != 0;
        const kind = c.av_get_packed_sample_fmt(frame.format);
        for (0..self.channels) |channel| {
            const raw = frame.extended_data[if (planar) channel else 0];
            if (raw == null) return error.InvalidIamfDecodedFrame;
            for (0..valid) |i| {
                const at = if (planar) i + front else (i + front) * self.channels + channel;
                self.data.items[i * self.channels + channel] = try sample(raw, kind, at);
            }
        }
    }
};

fn sample(raw: [*c]const u8, kind: c.AVSampleFormat, at: usize) !f32 {
    // AVFrame sample formats are native-endian. No rematrix, resample, or
    // channel-dependent gain is performed by the codec adapter.
    const endian = @import("builtin").cpu.arch.endian();
    return switch (kind) {
        c.AV_SAMPLE_FMT_FLT => @bitCast(std.mem.readInt(u32, raw[at * 4 ..][0..4], endian)),
        c.AV_SAMPLE_FMT_DBL => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, raw[at * 8 ..][0..8], endian)))),
        c.AV_SAMPLE_FMT_S16 => @as(f32, @floatFromInt(std.mem.readInt(i16, raw[at * 2 ..][0..2], endian))) / 32768,
        c.AV_SAMPLE_FMT_S32 => @as(f32, @floatFromInt(std.mem.readInt(i32, raw[at * 4 ..][0..4], endian))) / 2147483648,
        c.AV_SAMPLE_FMT_U8 => @as(f32, @floatFromInt(@as(i16, raw[at]) - 128)) / 128,
        else => error.UnsupportedIamfSampleFormat,
    };
}

pub fn hasAudioElements(source: *const c.AVFormatContext) bool {
    if (source.nb_stream_groups == 0 or source.stream_groups == null) return false;
    for (source.stream_groups[0..source.nb_stream_groups]) |g| {
        if (g.*.type == c.AV_STREAM_GROUP_PARAMS_IAMF_AUDIO_ELEMENT) return true;
    }
    return false;
}

const Mapping = union(enum) {
    pcm: format.Layout,
    acn: struct { order: u8, channels: [hoa.max_coefficients]?u8 },
    projection: struct { order: u8, weights: [max_lanes * hoa.max_coefficients]f32 },
};

pub const HeadphonesMode = enum { stereo, binaural, head_locked };

const Window = struct {
    first: u64,
    frames: usize,
    offset: usize = 0,
    discontinuity: bool,
};

pub const Decoder = struct {
    a: std.mem.Allocator,
    /// The container/demux owner outlives Decoder. Packet consumption is
    /// exclusive while an IAMF decoder is attached to it.
    source: *c.AVFormatContext,
    packet: ?*c.AVPacket = null,
    lanes: std.ArrayList(Lane) = .empty,
    mapping: Mapping = undefined,
    rate: u32 = 0,
    input_channels: usize = 0,
    output_channels: usize = 0,
    samples: std.ArrayList(f32) = .empty,
    planes: [hoa.max_coefficients][]const f32 = @splat(&.{}),
    window: ?Window = null,
    gain: Gain = .{},
    raw: ?*Raw = null,
    headphones_mode: ?HeadphonesMode = null,
    coded_origin: ?i64 = null,
    origin: ?i64 = null,
    next_frame: ?u64 = null,
    skip_before: u64 = 0,
    validate_seek: bool = false,

    pub fn openStandaloneV2(a: std.mem.Allocator, source: *c.AVFormatContext) !?Decoder {
        if (!try Raw.probe(source.pb)) return null;
        var self: Decoder = .{ .a = a, .source = source };
        errdefer self.close();
        self.raw = try a.create(Raw);
        self.raw.?.* = .{};
        try self.raw.?.open(&self);
        return self;
    }

    pub fn open(a: std.mem.Allocator, source: *c.AVFormatContext) !?Decoder {
        if (!hasAudioElements(source)) return null;
        var audio: ?*const c.AVStreamGroup = null;
        var mix: ?*const c.AVIAMFMixPresentation = null;
        for (source.stream_groups[0..source.nb_stream_groups]) |g| {
            switch (g.*.type) {
                c.AV_STREAM_GROUP_PARAMS_IAMF_AUDIO_ELEMENT => {
                    if (audio != null) return error.UnsupportedIamfMultipleElements;
                    audio = g;
                },
                c.AV_STREAM_GROUP_PARAMS_IAMF_MIX_PRESENTATION => {
                    if (mix != null) return error.UnsupportedIamfMultiplePresentations;
                    mix = g.*.params.iamf_mix_presentation orelse return error.InvalidIamfPresentation;
                },
                else => {},
            }
        }
        const group = audio orelse return null;
        const element = group.params.iamf_audio_element orelse return error.InvalidIamfElement;
        if (element.*.nb_layers != 1 or element.*.demixing_info != null or element.*.recon_gain_info != null)
            return error.UnsupportedIamfScalableLayers;
        if (group.nb_streams == 0 or group.nb_streams > max_lanes) return error.InvalidIamfSubstreams;
        const layer = element.*.layers[0] orelse return error.InvalidIamfElement;
        if (layer.*.flags != 0 or layer.*.output_gain_flags != 0) return error.UnsupportedIamfLayerGain;
        var self: Decoder = .{ .a = a, .source = source };
        errdefer self.close();
        self.gain = try Gain.configure(mix orelse return error.InvalidIamfPresentation, group.id);
        try self.lanes.ensureTotalCapacity(a, group.nb_streams);
        for (group.streams[0..group.nb_streams]) |stream| {
            const p = stream.*.codecpar;
            if (p == null or p.*.codec_type != c.AVMEDIA_TYPE_AUDIO or p.*.sample_rate < 8000 or p.*.sample_rate > 384000 or
                stream.*.time_base.num <= 0 or stream.*.time_base.den <= 0) return error.InvalidIamfSubstream;
            const rate: u32 = @intCast(p.*.sample_rate);
            if (self.rate != 0 and self.rate != rate) return error.UnsupportedIamfRateMismatch;
            self.rate = rate;
            if (p.*.ch_layout.nb_channels != 1 and p.*.ch_layout.nb_channels != 2) return error.InvalidIamfSubstream;
            const count: usize = @intCast(p.*.ch_layout.nb_channels);
            self.input_channels += count;
            if (self.input_channels > max_lanes) return error.UnsupportedIamfSubstreamCount;
            self.lanes.appendAssumeCapacity(.{ .stream = stream, .channels = count });
            try self.lanes.items[self.lanes.items.len - 1].open();
        }
        if (layer.*.ch_layout.nb_channels <= 0 or layer.*.ch_layout.nb_channels > format.max_channels)
            return error.InvalidIamfOutput;
        self.output_channels = @intCast(layer.*.ch_layout.nb_channels);
        switch (element.*.audio_element_type) {
            c.AV_IAMF_AUDIO_ELEMENT_TYPE_CHANNEL => {
                if (self.output_channels != self.input_channels) return error.UnsupportedIamfScalableLayers;
                self.mapping = .{ .pcm = try speakerLayout(&layer.*.ch_layout) };
                // Gain.configure has checked the single referenced element.
                // avutil defines this field only on channel-based elements.
                self.headphones_mode = switch (mix.?.submixes[0].*.elements[0].*.headphones_rendering_mode) {
                    c.AV_IAMF_HEADPHONES_MODE_STEREO => .stereo,
                    c.AV_IAMF_HEADPHONES_MODE_BINAURAL => .binaural,
                    else => return error.UnsupportedIamfHeadphonesMode,
                };
            },
            c.AV_IAMF_AUDIO_ELEMENT_TYPE_SCENE => {
                const order = try hoaOrder(self.output_channels);
                switch (layer.*.ambisonics_mode) {
                    c.AV_IAMF_AMBISONICS_MODE_MONO => {
                        if (self.input_channels != self.lanes.items.len) return error.InvalidIamfAmbisonics;
                        var channels: [hoa.max_coefficients]?u8 = @splat(null);
                        var seen: usize = 0;
                        for (channels[0..self.output_channels], 0..) |*entry, i| {
                            const av_channel = c.av_channel_layout_channel_from_index(&layer.*.ch_layout, @intCast(i));
                            if (av_channel == c.AV_CHAN_AMBISONIC_BASE + 255 or av_channel == c.AV_CHAN_UNUSED) continue;
                            if (av_channel < c.AV_CHAN_AMBISONIC_BASE) return error.InvalidIamfAmbisonics;
                            const lane: usize = @intCast(av_channel - c.AV_CHAN_AMBISONIC_BASE);
                            if (lane >= self.input_channels) return error.InvalidIamfAmbisonics;
                            seen |= @as(usize, 1) << @intCast(lane);
                            entry.* = @intCast(lane);
                        }
                        if (@popCount(seen) != self.input_channels) return error.InvalidIamfAmbisonics;
                        self.mapping = .{ .acn = .{ .order = order, .channels = channels } };
                    },
                    c.AV_IAMF_AMBISONICS_MODE_PROJECTION => {
                        if (layer.*.nb_demixing_matrix != self.input_channels * self.output_channels or layer.*.demixing_matrix == null)
                            return error.InvalidIamfAmbisonics;
                        var weights: [max_lanes * hoa.max_coefficients]f32 = @splat(0);
                        for (0..layer.*.nb_demixing_matrix) |i| {
                            const q = layer.*.demixing_matrix[i];
                            if (q.den <= 0) return error.InvalidIamfAmbisonics;
                            weights[i] = @as(f32, @floatFromInt(q.num)) / @as(f32, @floatFromInt(q.den));
                        }
                        self.mapping = .{ .projection = .{ .order = order, .weights = weights } };
                    },
                    else => return error.UnsupportedIamfAmbisonics,
                }
            },
            else => return error.UnsupportedIamfObjectElement,
        }
        self.packet = c.av_packet_alloc() orelse return error.OutOfMemory;
        return self;
    }

    pub fn signalFormat(self: *const Decoder) contract.Format {
        if (self.raw) |raw| {
            if (self.output_channels == 0) return .{ .pcm = raw.bed.? };
            return .{ .objects = .{ .maximum_objects = self.output_channels, .bed_layout = raw.bed } };
        }
        return switch (self.mapping) {
            .pcm => |layout| .{ .pcm = layout },
            .acn => |m| .{ .ambisonics = .{ .order = m.order } },
            .projection => |m| .{ .ambisonics = .{ .order = m.order } },
        };
    }

    pub fn close(self: *Decoder) void {
        if (self.raw) |raw| raw.destroy(self.a);
        for (self.lanes.items) |*lane| lane.close(self.a);
        self.lanes.deinit(self.a);
        self.samples.deinit(self.a);
        self.gain.close(self.a);
        c.av_packet_free(&self.packet);
    }

    pub fn read(self: *Decoder) !?contract.Block {
        if (self.raw) |raw| return raw.read(self);
        if (self.window != null) return try self.readWindow();
        while (true) {
            const result = c.av_read_frame(self.source, self.packet);
            if (result == c.AVERROR_EOF) {
                for (self.lanes.items) |lane| if (lane.cached != null) return error.IncompleteIamfTemporalUnit;
                return null;
            }
            if (result < 0) return error.IamfReadFailed;
            defer c.av_packet_unref(self.packet);
            const packet = self.packet.?;
            if (packet.flags & c.AV_PKT_FLAG_DISCARD != 0) continue;
            const lane = for (self.lanes.items) |*candidate| {
                if (candidate.stream.index == packet.stream_index) break candidate;
            } else continue;
            try lane.receive(self.a, packet, self.rate);
            try self.gain.readPacket(self.a, packet);
            for (self.lanes.items) |candidate| {
                if (candidate.cached == null) break;
            } else {
                const block = try self.assemble();
                for (self.lanes.items) |*candidate| candidate.cached = null;
                self.gain.finishUnit();
                if (block) |window| {
                    self.window = window;
                    return try self.readWindow();
                }
            }
        }
    }

    fn readWindow(self: *Decoder) !contract.Block {
        var window = self.window.?;
        const frames = @min(window.frames - window.offset, contract.max_pcm_scene_frames);
        const first = try std.math.add(u64, window.first, window.offset);
        const payload: contract.Payload = switch (self.mapping) {
            .pcm => |layout| .{ .pcm = .{
                .layout = layout,
                .interleaved = self.samples.items[window.offset * self.output_channels ..][0 .. frames * self.output_channels],
            } },
            .acn, .projection => ambisonics: {
                const order = switch (self.mapping) {
                    .acn => |m| m.order,
                    .projection => |m| m.order,
                    else => unreachable,
                };
                for (self.planes[0..self.output_channels], 0..) |*out, i| {
                    out.* = self.samples.items[i * window.frames + window.offset ..][0..frames];
                }
                break :ambisonics .{ .ambisonics = .{ .format = .{ .order = order }, .planes = self.planes[0..self.output_channels] } };
            },
        };
        const discontinuity = window.discontinuity and window.offset == 0;
        window.offset += frames;
        self.window = if (window.offset < window.frames) window else null;
        return .{ .sample_rate = self.rate, .first_media_frame = first, .frames = frames, .discontinuity = discontinuity, .payload = payload };
    }

    fn assemble(self: *Decoder) !?Window {
        const time = self.lanes.items[0].cached.?;
        for (self.lanes.items[1..]) |lane| {
            if (!time.eql(lane.cached.?)) return error.MisalignedIamfSubstreams;
        }
        if (self.coded_origin == null) self.coded_origin = time.pts;
        const valid = time.coded_frames - time.front - time.back;
        if (valid == 0) return null;
        const audible = try std.math.add(i64, time.pts, @intCast(time.front));
        if (self.origin == null) self.origin = audible;
        const position = try std.math.sub(i64, audible, self.origin.?);
        if (position < 0) return error.InvalidIamfTimestamp;
        const start: u64 = @intCast(position);
        if (self.validate_seek) {
            if (start > self.skip_before) return error.IamfSeekLandedPastTarget;
            self.validate_seek = false;
        }
        const discard: usize = @intCast(@min(valid, self.skip_before -| start));
        const frames = valid - discard;
        if (frames == 0) return null;
        const first = try std.math.add(u64, start, discard);
        const discontinuity = self.next_frame == null or self.next_frame.? != first;
        self.next_frame = try std.math.add(u64, first, frames);
        try self.samples.resize(self.a, frames * self.output_channels);
        const gain = try self.gain.unit(self.a, self.rate, time.coded_frames, time.front + discard, frames);
        switch (self.mapping) {
            .pcm => {
                for (0..frames) |f| {
                    var channel: usize = 0;
                    for (self.lanes.items) |lane| {
                        for (0..lane.channels) |i| {
                            self.samples.items[f * self.output_channels + channel] = lane.data.items[(f + discard) * lane.channels + i] * gain[f];
                            channel += 1;
                        }
                    }
                }
            },
            .acn => |m| {
                for (m.channels[0..self.output_channels], 0..) |entry, j| {
                    const plane = self.samples.items[j * frames ..][0..frames];
                    if (entry) |i| {
                        for (plane, self.lanes.items[i].data.items[discard..][0..frames], gain) |*out, input, g| out.* = input * g;
                    } else @memset(plane, 0);
                }
            },
            .projection => |m| {
                // IAMF §3.6.3 uses a row per coded channel (coupled lanes
                // first), one column per ACN output coefficient.
                for (0..self.output_channels) |j| {
                    const plane = self.samples.items[j * frames ..][0..frames];
                    @memset(plane, 0);
                    var channel: usize = 0;
                    for (self.lanes.items) |lane| {
                        for (0..lane.channels) |i| {
                            const w = m.weights[channel * self.output_channels + j];
                            for (plane, 0..) |*out, f| out.* += w * lane.data.items[(f + discard) * lane.channels + i];
                            channel += 1;
                        }
                    }
                    for (plane, gain) |*out, g| out.* *= g;
                }
            },
        }
        return .{ .first = first, .frames = frames, .discontinuity = discontinuity };
    }

    /// Decode from a known temporal boundary and trim all lanes to the same
    /// sample. av_seek_frame on raw IAMF can land inside a substream OBU.
    pub fn seek(self: *Decoder, frame: u64) !void {
        if (self.raw) |raw| return raw.seek(self, frame);
        if (self.source.iformat == c.av_find_input_format("iamf")) {
            // A fresh raw source is positioned on the first temporal unit.
            // Only the demux owner can safely discard FFmpeg's cached gain
            // parameters after previous packet consumption.
            if (self.coded_origin != null) return error.IamfReopenRequired;
            self.skip_before = frame;
            self.validate_seek = true;
            return;
        }
        if (self.origin == null) _ = try self.read();
        const origin = self.origin orelse return error.IamfSeekUnavailable;
        if (frame > std.math.maxInt(i64)) return error.InvalidIamfTimestamp;
        const pts = try std.math.add(i64, origin, @intCast(frame));
        const stream = self.lanes.items[0].stream;
        var preroll: i64 = 0;
        for (self.lanes.items) |lane| preroll = @max(preroll, lane.stream.codecpar.*.seek_preroll);
        const decode_from = @max(self.coded_origin orelse origin, pts -| preroll);
        const timestamp = c.av_rescale_q(decode_from, .{ .num = 1, .den = @intCast(self.rate) }, stream.time_base);
        if (c.av_seek_frame(self.source, stream.index, timestamp, c.AVSEEK_FLAG_BACKWARD) < 0) return error.IamfSeekUnavailable;
        self.flushLanes();
        self.skip_before = frame;
        self.validate_seek = true;
    }

    fn flushLanes(self: *Decoder) void {
        for (self.lanes.items) |*lane| {
            c.avcodec_flush_buffers(lane.context);
            lane.cached = null;
            lane.next_pts = null;
        }
        c.av_packet_unref(self.packet);
        self.gain.finishUnit();
        self.window = null;
        self.next_frame = null;
    }
};

fn hoaOrder(channels: usize) !u8 {
    var order: u8 = 0;
    while (order <= hoa.max_order) : (order += 1) {
        if (try hoa.coefficientCount(order) == channels) return order;
    }
    return error.UnsupportedIamfAmbisonicsOrder;
}

fn speakerLayout(layout: *const c.AVChannelLayout) !format.Layout {
    if (layout.nb_channels == 1) {
        if (c.av_channel_layout_channel_from_index(layout, 0) != c.AV_CHAN_FRONT_CENTER)
            return error.UnsupportedIamfSpeaker;
        return .mono;
    }
    var order: [format.max_channels]format.Speaker = undefined;
    for (order[0..@intCast(layout.nb_channels)], 0..) |*speaker, i| {
        speaker.* = switch (c.av_channel_layout_channel_from_index(layout, @intCast(i))) {
            c.AV_CHAN_FRONT_LEFT => .front_left,
            c.AV_CHAN_FRONT_RIGHT => .front_right,
            c.AV_CHAN_FRONT_CENTER => .front_center,
            c.AV_CHAN_LOW_FREQUENCY => .lfe,
            c.AV_CHAN_LOW_FREQUENCY_2 => .lfe2,
            c.AV_CHAN_BACK_LEFT => .back_left,
            c.AV_CHAN_BACK_RIGHT => .back_right,
            c.AV_CHAN_BACK_CENTER => .back_center,
            c.AV_CHAN_SIDE_LEFT => .side_left,
            c.AV_CHAN_SIDE_RIGHT => .side_right,
            c.AV_CHAN_TOP_CENTER => .top_center,
            c.AV_CHAN_TOP_FRONT_LEFT => .top_front_left,
            c.AV_CHAN_TOP_FRONT_RIGHT => .top_front_right,
            c.AV_CHAN_TOP_FRONT_CENTER => .top_front_center,
            c.AV_CHAN_TOP_BACK_LEFT => .top_back_left,
            c.AV_CHAN_TOP_BACK_RIGHT => .top_back_right,
            c.AV_CHAN_TOP_BACK_CENTER => .top_back_center,
            c.AV_CHAN_TOP_SIDE_LEFT => .top_side_left,
            c.AV_CHAN_TOP_SIDE_RIGHT => .top_side_right,
            c.AV_CHAN_FRONT_LEFT_OF_CENTER => .front_left_of_center,
            c.AV_CHAN_FRONT_RIGHT_OF_CENTER => .front_right_of_center,
            c.AV_CHAN_BOTTOM_FRONT_LEFT => .bottom_front_left,
            c.AV_CHAN_BOTTOM_FRONT_RIGHT => .bottom_front_right,
            c.AV_CHAN_BOTTOM_FRONT_CENTER => .bottom_front_center,
            c.AV_CHAN_WIDE_LEFT => .wide_left,
            c.AV_CHAN_WIDE_RIGHT => .wide_right,
            else => return error.UnsupportedIamfSpeaker,
        };
    }
    return .{ .custom = try format.SpeakerLayout.init(order[0..@intCast(layout.nb_channels)]) };
}

extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;

fn referenceSamples(path: [:0]const u8, a: std.mem.Allocator) ![]i16 {
    const f = c.fopen(path.ptr, "rb") orelse return error.FixtureNotFound;
    defer _ = c.fclose(f);
    var header: [12]u8 = undefined;
    if (c.fread(&header, 1, header.len, f) != header.len or !std.mem.eql(u8, header[0..4], "RIFF") or
        !std.mem.eql(u8, header[8..12], "WAVE")) return error.InvalidReferenceWav;
    while (true) {
        var chunk: [8]u8 = undefined;
        if (c.fread(&chunk, 1, chunk.len, f) != chunk.len) return error.InvalidReferenceWav;
        const bytes = std.mem.readInt(u32, chunk[4..8], .little);
        if (std.mem.eql(u8, chunk[0..4], "data")) {
            if (bytes % 2 != 0 or bytes > 16 * 1024 * 1024) return error.InvalidReferenceWav;
            const samples = try a.alloc(i16, bytes / 2);
            errdefer a.free(samples);
            const audio = std.mem.sliceAsBytes(samples);
            if (c.fread(audio.ptr, 1, bytes, f) != bytes) return error.InvalidReferenceWav;
            for (samples, 0..) |*v, i| v.* = std.mem.readInt(i16, audio[i * 2 ..][0..2], .little);
            return samples;
        }
        if (c.fseek(f, @intCast(@as(u64, bytes) + bytes % 2), c.SEEK_CUR) != 0)
            return error.InvalidReferenceWav;
    }
}

const TestInput = struct {
    const FixtureError = error{ FixtureNotFound, IamfFixtureOpenFailed, OutOfMemory };
    file: *c.FILE,
    io: ?*c.AVIOContext = null,
    source: ?*c.AVFormatContext = null,

    fn open(path: [:0]const u8) FixtureError!TestInput {
        var self: TestInput = .{ .file = c.fopen(path.ptr, "rb") orelse return error.FixtureNotFound };
        errdefer self.close();
        const buffer: [*c]u8 = @ptrCast(c.av_malloc(32768) orelse return error.OutOfMemory);
        self.io = c.avio_alloc_context(buffer, 32768, 0, self.file, read, null, seek);
        if (self.io == null) {
            c.av_free(buffer);
            return error.OutOfMemory;
        }
        self.source = c.avformat_alloc_context() orelse return error.OutOfMemory;
        self.source.?.pb = self.io;
        self.source.?.flags |= c.AVFMT_FLAG_CUSTOM_IO;
        const kind = c.av_find_input_format("iamf");
        if (kind == null or c.avformat_open_input(&self.source, null, kind, null) < 0) return error.IamfFixtureOpenFailed;
        return self;
    }

    fn read(ctx: ?*anyopaque, data: [*c]u8, n: c_int) callconv(.c) c_int {
        const file: *c.FILE = @ptrCast(@alignCast(ctx.?));
        const result = c.fread(data, 1, @intCast(n), file);
        return if (result != 0) @intCast(result) else c.AVERROR_EOF;
    }

    fn seek(ctx: ?*anyopaque, offset: i64, whence: c_int) callconv(.c) i64 {
        const file: *c.FILE = @ptrCast(@alignCast(ctx.?));
        if (whence == c.AVSEEK_SIZE) {
            const from = c.ftell(file);
            if (from < 0 or c.fseek(file, 0, c.SEEK_END) != 0) return -1;
            const length = c.ftell(file);
            if (c.fseek(file, from, c.SEEK_SET) != 0) return -1;
            return @intCast(length);
        }
        if (offset < std.math.minInt(c_long) or offset > std.math.maxInt(c_long)) return -1;
        if (c.fseek(file, @intCast(offset), whence & ~@as(c_int, c.AVSEEK_FORCE)) != 0) return -1;
        return @intCast(c.ftell(file));
    }

    fn close(self: *TestInput) void {
        c.avformat_close_input(&self.source);
        if (self.io) |handle| {
            c.av_free(handle.buffer);
            c.avio_context_free(&self.io);
        }
        _ = c.fclose(self.file);
    }
};

fn exerciseOfficialStereo(comptime name: []const u8, rate: u32, tolerance: f32) !void {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const input = try std.fmt.allocPrintSentinel(a, "{s}/{s}.iamf", .{ std.mem.span(directory), name }, 0);
    defer a.free(input);
    const reference = try std.fmt.allocPrintSentinel(a, "{s}/{s}_rendered_id_42_sub_mix_0_layout_0.wav", .{ std.mem.span(directory), name }, 0);
    defer a.free(reference);
    const expected = try referenceSamples(reference, a);
    defer a.free(expected);
    var fixture = try TestInput.open(input);
    defer fixture.close();
    var d = (try Decoder.open(a, fixture.source.?)) orelse return error.NoIamfInFixture;
    defer d.close();
    try std.testing.expect(hasAudioElements(fixture.source.?));
    const stereo: format.Layout = .stereo;
    try std.testing.expect(d.signalFormat().pcm.eql(&stereo));
    var read: usize = 0;
    var error2: f64 = 0;
    var signal2: f64 = 0;
    while (try d.read()) |block| {
        try block.validate(d.signalFormat());
        try std.testing.expectEqual(rate, block.sample_rate);
        try std.testing.expectEqual(read / 2, block.first_media_frame);
        for (block.payload.pcm.interleaved) |value| {
            if (read >= expected.len) return error.LongerThanOfficialReference;
            const actual: f64 = value;
            const correct = @as(f64, @floatFromInt(expected[read])) / 32768;
            error2 += (actual - correct) * (actual - correct);
            signal2 += correct * correct;
            read += 1;
        }
    }
    try std.testing.expectEqual(expected.len, read);
    try std.testing.expect(signal2 > 0);
    const ratio = @sqrt(error2 / signal2);
    try std.testing.expectApproxEqAbs(@as(f64, 0), ratio, tolerance);
}

test "official IAMF LPCM conformance sample matches reference stereo WAV" {
    try exerciseOfficialStereo("test_000003", 16000, 0.0001);
}

test "official IAMF Opus conformance sample trims exactly and matches reference WAV" {
    // The supplied vector compares decoded lossy Opus against the original
    // waveform. FFmpeg's standalone Opus decoder measures 0.20169 here;
    // demand matching frame/trim length and comparable waveform error.
    try exerciseOfficialStereo("test_000032", 48000, 0.203);
}

test "official IAMF AAC and FLAC stereo vectors match reference WAV" {
    try exerciseOfficialStereo("test_000072", 48000, 0.0001);
    try exerciseOfficialStereo("test_000076", 48000, 0.0025);
}

fn exerciseOfficialHoa(comptime name: []const u8, order: u8, scale: f32) !void {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const input = try std.fmt.allocPrintSentinel(a, "{s}/{s}.iamf", .{ std.mem.span(directory), name }, 0);
    defer a.free(input);
    const reference = try std.fmt.allocPrintSentinel(a, "{s}/sawtooth_10000_foa_48khz.wav", .{std.mem.span(directory)}, 0);
    defer a.free(reference);
    const expected = try referenceSamples(reference, a);
    defer a.free(expected);
    var fixture = try TestInput.open(input);
    defer fixture.close();
    var d = (try Decoder.open(a, fixture.source.?)) orelse return error.NoIamfInFixture;
    defer d.close();
    try std.testing.expect(d.headphones_mode == null);
    try std.testing.expectEqual(order, d.signalFormat().ambisonics.order);
    var read: usize = 0;
    while (try d.read()) |block| {
        try block.validate(d.signalFormat());
        try std.testing.expectEqual(@as(u32, 48000), block.sample_rate);
        try std.testing.expectEqual(read, block.first_media_frame);
        try std.testing.expect(read + block.frames <= expected.len / 4);
        for (block.payload.ambisonics.planes, 0..) |plane, channel| {
            for (plane, read..) |value, f| {
                const reference_sample: f32 = if (channel < 4) @floatFromInt(expected[f * 4 + channel]) else 0;
                try std.testing.expectApproxEqAbs(reference_sample * scale / 32768, value, 0.000031);
            }
        }
        read += block.frames;
    }
    try std.testing.expectEqual(expected.len / 4, read);
}

test "official IAMF mono maps native ACN planes and decodes lossless FLAC substreams" {
    try exerciseOfficialHoa("test_000038", 1, 1);
    try exerciseOfficialHoa("test_000074", 1, 1);
}

test "official IAMF projection reconstructs both full and mixed-order ACN streams" {
    try exerciseOfficialHoa("test_000042", 1, 32767.0 / 32768.0);
    try exerciseOfficialHoa("test_000044", 3, 32767.0 / 32768.0);
}

test "production audio decoder dispatch reads IAMF native leases and explicit legacy PCM" {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const input = try std.fmt.allocPrintSentinel(a, "{s}/test_000003.iamf", .{std.mem.span(directory)}, 0);
    defer a.free(input);
    const Outer = @import("../../nodes/decoder.zig").Decoder;
    var native = try Outer.openPath(a, input, 48000, 2);
    defer native.deinit();
    try std.testing.expect(!native.canRemuxSingleStream());
    try std.testing.expectEqual(HeadphonesMode.stereo, native.iamfHeadphonesMode().?);
    const block = (try native.readBlock()) orelse return error.NoDecodedIamfBlock;
    try std.testing.expectEqual(@as(u32, 16000), block.sample_rate);
    try std.testing.expectEqual(@as(u64, 0), block.first_media_frame);
    try block.validate(native.spatialFormat().?);
    try std.testing.expectError(error.IamfReadModeConflict, native.read());

    var legacy = try Outer.openPathLayout(a, input, 48000, .stereo);
    defer legacy.deinit();
    try std.testing.expectEqual(@as(u32, 48000), legacy.rate);
    var frames: usize = 0;
    while (true) {
        const pcm = try legacy.read();
        if (pcm.len == 0) break;
        frames += pcm.len / 2;
    }
    try std.testing.expectEqual(@as(usize, 24000), frames);
}

test "production IAMF MP4 seek trims to the exact requested LPCM sample" {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const input = try std.fmt.allocPrintSentinel(a, "{s}/test_000003_s.mp4", .{std.mem.span(directory)}, 0);
    defer a.free(input);
    const reference = try std.fmt.allocPrintSentinel(a, "{s}/test_000003_rendered_id_42_sub_mix_0_layout_0.wav", .{std.mem.span(directory)}, 0);
    defer a.free(reference);
    const expected = try referenceSamples(reference, a);
    defer a.free(expected);
    const Outer = @import("../../nodes/decoder.zig").Decoder;
    var native = try Outer.openPath(a, input, 48000, 2);
    defer native.deinit();
    try native.seek(217);
    const block = (try native.readBlock()) orelse return error.NoDecodedIamfBlock;
    try std.testing.expectEqual(@as(u64, 3472), block.first_media_frame);
    try std.testing.expect(block.discontinuity);
    for (block.payload.pcm.interleaved, 3472 * 2..) |got, index| {
        const want = @as(f32, @floatFromInt(expected[index])) / 32768;
        try std.testing.expectEqual(want, got);
    }
}

test "official IAMF 5.1 PCM preserves ordered channel identity and independent LFE" {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const input = try std.fmt.allocPrintSentinel(a, "{s}/test_000203.iamf", .{std.mem.span(directory)}, 0);
    defer a.free(input);
    const reference = try std.fmt.allocPrintSentinel(a, "{s}/test_000203_rendered_id_42_sub_mix_0_layout_1.wav", .{std.mem.span(directory)}, 0);
    defer a.free(reference);
    const expected = try referenceSamples(reference, a);
    defer a.free(expected);
    var fixture = try TestInput.open(input);
    defer fixture.close();
    var d = (try Decoder.open(a, fixture.source.?)) orelse return error.NoIamfInFixture;
    defer d.close();
    const wave_order = [_]format.Speaker{ .front_left, .front_right, .front_center, .lfe, .side_left, .side_right };
    // IAMF substream order commonly puts front and surround pairs first.
    // The WAV speaker mask gives canonical FL,FR,FC,LFE,SL,SR order.
    var cursor: usize = 0;
    var err: f64 = 0;
    var energy: f64 = 0;
    while (try d.read()) |block| {
        const pcm = block.payload.pcm;
        try std.testing.expectEqual(@as(usize, 6), pcm.layout.channels());
        if (cursor + block.frames > expected.len / 6) return error.LongerThanOfficialReference;
        for (0..block.frames) |f| {
            for (pcm.layout.speakers(), 0..) |speaker, ch| {
                const index = std.mem.indexOfScalar(format.Speaker, &wave_order, speaker) orelse return error.InvalidIamfSpeaker;
                const observed = pcm.interleaved[f * 6 + ch];
                const reference_sample = @as(f64, @floatFromInt(expected[(cursor + f) * 6 + index])) / 32768;
                err += (observed - reference_sample) * (observed - reference_sample);
                energy += reference_sample * reference_sample;
            }
        }
        cursor += block.frames;
    }
    try std.testing.expectEqual(expected.len / 6, cursor);
    try std.testing.expect(energy > 0);
    try std.testing.expectApproxEqAbs(@as(f64, 0), @sqrt(err / energy), 0.002);
}

test "official v2 object LPCM dispatch retains authored identities, dual channels, mix gain, trims and metadata" {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const wav = try std.fmt.allocPrintSentinel(a, "{s}/dialog_clip_stereo.wav", .{std.mem.span(directory)}, 0);
    defer a.free(wav);
    const expected = try referenceSamples(wav, a);
    defer a.free(expected);
    const Outer = @import("../../nodes/decoder.zig").Decoder;
    for ([_]u16{ 800, 801, 802, 806, 807, 808, 812, 815 }) |fixture| {
        const path = try std.fmt.allocPrintSentinel(a, "{s}/test_000{d}.iamf", .{ std.mem.span(directory), fixture }, 0);
        defer a.free(path);
        var native = try Outer.openPath(a, path, 48000, 2);
        defer native.deinit();
        try std.testing.expect(!native.canRemuxSingleStream());
        try std.testing.expectEqual(HeadphonesMode.binaural, native.iamfHeadphonesMode().?);
        const dual = fixture >= 806 and fixture != 812;
        const channels: usize = if (dual) 2 else 1;
        const elements: usize = if (fixture >= 812) 2 else 1;
        const signal = native.spatialFormat().?;
        try std.testing.expectEqual(channels * elements, signal.objects.maximum_objects);
        var total: usize = 0;
        while (try native.readBlock()) |block| {
            try block.validate(signal);
            try std.testing.expectEqual(@as(u32, 48000), block.sample_rate);
            try std.testing.expectEqual(total, block.first_media_frame);
            try std.testing.expectEqual(total == 0, block.discontinuity);
            try std.testing.expectEqual(channels * elements, block.payload.objects.planes.len);
            for (block.payload.objects.planes, 0..) |plane, index| {
                const elem: u32 = @intCast(index / channels);
                const side: u32 = @intCast(index % channels);
                try std.testing.expectEqual((300 + elem) | (side << 31), plane.id);
                for (plane.samples, total..) |sample_value, frame| {
                    const expected_sample = @as(f32, @floatFromInt(expected[frame * 2 + index % 2])) / 32768;
                    try std.testing.expectEqual(expected_sample, sample_value);
                }
                for (plane.keys, total..) |key, frame| {
                    try std.testing.expectEqual(frame, key.frame);
                    try std.testing.expectApproxEqAbs(@as(f32, 0.7079458), key.gain, 0.000001);
                    const xyz = key.position;
                    if (fixture <= 802) {
                        // STEP front, then INTER_LINEAR to left, back, right.
                        // Omitted parameter blocks return to authored front.
                        if (frame < 1024 or frame >= 4096) {
                            try std.testing.expectApproxEqAbs(@as(f32, 1), xyz[0], 0.000001);
                            try std.testing.expectApproxEqAbs(@as(f32, 0), xyz[1], 0.000001);
                        } else if (fixture == 800) {
                            const angle = @as(f32, @floatFromInt(frame - 1024)) * (std.math.pi / 2048.0);
                            try std.testing.expectApproxEqAbs(@cos(angle), xyz[0], 0.000001);
                            try std.testing.expectApproxEqAbs(@sin(angle), xyz[1], 0.000001);
                        } else {
                            const t = @as(f32, @floatFromInt(frame % 1024)) / 1024;
                            const x: f32 = switch (frame / 1024) {
                                1 => 1 - t,
                                2 => -t,
                                else => t - 1,
                            };
                            const y: f32 = switch (frame / 1024) {
                                1 => t,
                                2 => 1 - t,
                                else => -t,
                            };
                            try std.testing.expectApproxEqAbs(x, xyz[0], 0.000001);
                            try std.testing.expectApproxEqAbs(y, xyz[1], 0.000001);
                        }
                    } else if (fixture == 807 or fixture == 808 or (fixture == 815 and elem == 1)) {
                        const scale: f32 = if (fixture == 808) 32767 else 127;
                        const base = @as(f32, @floatFromInt(3 * side));
                        try std.testing.expectEqual((base + 2) / scale, xyz[0]);
                        try std.testing.expectEqual(-(base + 1) / scale, xyz[1]);
                        try std.testing.expectEqual((base + 3) / scale, xyz[2]);
                    } else if (fixture == 806 or fixture == 815) {
                        const distance: f32 = @as(f32, @floatFromInt(3 + 3 * side)) / 127;
                        try std.testing.expectApproxEqAbs(distance, @sqrt(@reduce(.Add, xyz * xyz)), 0.000001);
                    } else if (index == 1) {
                        try std.testing.expectEqual(@as(f32, -1), xyz[1]);
                    } else try std.testing.expectApproxEqAbs(@as(f32, 0.70710678), xyz[2], 0.000001);
                }
            }
            total += block.frames;
        }
        try std.testing.expectEqual(expected.len / 2, total);
        if (fixture == 800) {
            try native.seek(32);
            const block = (try native.readBlock()) orelse return error.MissingSeekBlock;
            try std.testing.expect(block.discontinuity);
            try std.testing.expectEqual(@as(u64, 1536), block.first_media_frame);
            const p = block.payload.objects.planes[0];
            try std.testing.expectEqual(@as(f32, @floatFromInt(expected[1536 * 2])) / 32768, p.samples[0]);
            try std.testing.expectApproxEqAbs(@as(f32, 0.70710678), p.keys[0].position[1], 0.000001);
        }
    }
}

test "official v2 Advanced-1 shared parameters, mixed object and named channel bed maintain exact timing" {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const Outer = @import("../../nodes/decoder.zig").Decoder;
    for ([_]u16{ 900, 903 }, [_]format.Layout{ .mono, .five_one }) |fixture, layout| {
        const path = try std.fmt.allocPrintSentinel(a, "{s}/test_000{d}.iamf", .{ std.mem.span(directory), fixture }, 0);
        defer a.free(path);
        var native = try Outer.openPath(a, path, 48000, 2);
        defer native.deinit();
        const signal = native.spatialFormat().?;
        try std.testing.expectEqual(@as(usize, 4), signal.objects.maximum_objects);
        try std.testing.expect(layout.eql(&signal.objects.bed_layout.?));
        // In libiamf's sine_1000_4oa_48khz.wav all 25 input channels contain
        // the same sine. Check one channel's SHA-256 (LE s16), then compare
        // every plane and level-adjusted bed channel against that channel.
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        var total: usize = 0;
        while (try native.readBlock()) |block| {
            try block.validate(signal);
            try std.testing.expectEqual(total, block.first_media_frame);
            const scene = block.payload.objects;
            try std.testing.expectEqual(@as(usize, 4), scene.planes.len);
            for (scene.planes, 0..) |plane, i| {
                try std.testing.expectEqual(@as(u32, @intCast(301 + i)), plane.id);
                try std.testing.expectApproxEqAbs(@as(f32, 0.7079458), plane.keys[0].gain, 0.000001);
                try std.testing.expectEqualSlices(f32, scene.planes[0].samples, plane.samples);
            }
            const bed = scene.bed.?;
            try std.testing.expect(layout.eql(&bed.layout));
            for (scene.planes[0].samples, 0..) |v, i| {
                var bytes: [2]u8 = undefined;
                std.mem.writeInt(i16, &bytes, @intFromFloat(v * 32768), .little);
                hash.update(&bytes);
                for (bed.interleaved[i * layout.channels() ..][0..layout.channels()]) |bed_value| {
                    try std.testing.expectApproxEqAbs(v * 0.7079458, bed_value, 0.000001);
                }
            }
            total += block.frames;
        }
        try std.testing.expectEqual(@as(usize, 240000), total);
        var expected: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, "f821bbc4f24813e7b273c696d3045c07e8456702a98f0c8e7dcf3d9761ad459f");
        try std.testing.expectEqual(expected, hash.finalResult());
    }
}

test "official v2 object compatibility output uses the speaker graph before resampling" {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/test_000800.iamf", .{std.mem.span(directory)}, 0);
    defer a.free(path);
    const Outer = @import("../../nodes/decoder.zig").Decoder;
    var legacy = try Outer.openPathLayout(a, path, 44100, .stereo);
    defer legacy.deinit();
    var total: usize = 0;
    var peak: f32 = 0;
    while (true) {
        const pcm = try legacy.read();
        if (pcm.len == 0) break;
        for (pcm) |v| {
            try std.testing.expect(std.math.isFinite(v));
            peak = @max(peak, @abs(v));
        }
        total += pcm.len / 2;
    }
    try std.testing.expectEqual(@as(usize, 220500), total);
    try std.testing.expect(peak > 0.01);
    try std.testing.expectError(error.IamfReadModeConflict, legacy.readBlock());
}

test "raw IAMF seek never uses a byte guess and resets all HOA planes after rewind" {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/test_000038.iamf", .{std.mem.span(directory)}, 0);
    defer a.free(path);
    const wav = try std.fmt.allocPrintSentinel(a, "{s}/sawtooth_10000_foa_48khz.wav", .{std.mem.span(directory)}, 0);
    defer a.free(wav);
    const expected = try referenceSamples(wav, a);
    defer a.free(expected);
    const Outer = @import("../../nodes/decoder.zig").Decoder;
    var native = try Outer.openPath(a, path, 48000, 2);
    defer native.deinit();
    for ([_]u64{ 13, 211, 7, 0 }) |ms| {
        try native.seek(ms);
        const block = (try native.readBlock()) orelse return error.MissingSeekBlock;
        try std.testing.expectEqual(ms * 48, block.first_media_frame);
        try std.testing.expect(block.discontinuity);
        for (block.payload.ambisonics.planes, 0..) |plane, ch| {
            for (plane, @as(usize, @intCast(block.first_media_frame))..) |v, i| {
                const reference = @as(f32, @floatFromInt(expected[i * 4 + ch])) / 32768;
                try std.testing.expectEqual(reference, v);
            }
        }
    }
}

test "official v2 head-locked stereo retains two PCM channels and the authored headset directive" {
    const directory = getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/test_001100.iamf", .{std.mem.span(directory)}, 0);
    defer a.free(path);
    const wav = try std.fmt.allocPrintSentinel(a, "{s}/dialog_clip_stereo.wav", .{std.mem.span(directory)}, 0);
    defer a.free(wav);
    const expected = try referenceSamples(wav, a);
    defer a.free(expected);
    const Outer = @import("../../nodes/decoder.zig").Decoder;
    var native = try Outer.openPath(a, path, 48000, 2);
    defer native.deinit();
    try std.testing.expectEqual(HeadphonesMode.head_locked, native.iamfHeadphonesMode().?);
    const stereo: format.Layout = .stereo;
    try std.testing.expect(native.spatialFormat().?.pcm.eql(&stereo));
    var total: usize = 0;
    while (try native.readBlock()) |block| {
        try std.testing.expectEqual(total, block.first_media_frame);
        for (block.payload.pcm.interleaved, total * 2..) |v, i| {
            const reference = @as(f32, @floatFromInt(expected[i])) / 32768;
            try std.testing.expectApproxEqAbs(reference * 0.7079458, v, 0.000001);
        }
        total += block.frames;
    }
    try std.testing.expectEqual(expected.len / 2, total);
}
