const std = @import("std");
const formats = @import("../graph/format.zig");
const Iamf = @import("../decode/iamf/decoder.zig");
const NativeBlock = @import("../decode/block.zig");
const Joc = @import("../decode/eac3_joc/backend.zig");
const TrueHd = @import("../decode/truehd/backend.zig");
const TrueHdPrefix = @import("../decode/truehd/prefix.zig").Prefix;
const AmbisonicInput = @import("../spatial/input.zig").AmbisonicInput;
pub const c = @import("../c.zig").api;
const native = @import("builtin").os.tag;
extern fn fa_ios_log_first_pcm(i64, i64, i64, i64, i32, i32, u32, i32, u64, u64, i64, i64) callconv(.c) void;
const os = struct {
    extern "c" fn dup(c_int) c_int;
    extern "c" fn _dup(c_int) c_int;
    extern "c" fn close(c_int) c_int;
    extern "c" fn _close(c_int) c_int;
    extern "c" fn fdopen(c_int, [*:0]const u8) ?*c.FILE;
    extern "c" fn _fdopen(c_int, [*:0]const u8) ?*c.FILE;
    extern "c" fn fseeko(*c.FILE, i64, c_int) c_int;
    extern "c" fn ftello(*c.FILE) i64;
    extern "c" fn fseeko64(*c.FILE, i64, c_int) c_int;
    extern "c" fn ftello64(*c.FILE) i64;
    extern "c" fn _fseeki64(*c.FILE, i64, c_int) c_int;
    extern "c" fn _ftelli64(*c.FILE) i64;
};
pub fn duplicate(fd: c_int) !c_int {
    const result = if (native == .windows) os._dup(fd) else os.dup(fd);
    if (result < 0) return error.InvalidDescriptor;
    return result;
}
pub fn close(fd: c_int) void {
    _ = if (native == .windows) os._close(fd) else os.close(fd);
}
fn seekFile(file: *c.FILE, offset: i64, whence: c_int) c_int {
    return if (native == .windows) os._fseeki64(file, offset, whence) else if (native == .macos or native == .ios) os.fseeko(file, offset, whence) else os.fseeko64(file, offset, whence);
}
fn tellFile(file: *c.FILE) i64 {
    return if (native == .windows) os._ftelli64(file) else if (native == .macos or native == .ios) os.ftello(file) else os.ftello64(file);
}

const ReadPacket = *const fn (?*anyopaque, [*c]u8, c_int) callconv(.c) c_int;

/// Keep enough of a fragmented IAMF prefix in AVIO's first buffer so the
/// probe can rewind locally, even without a source seek callback. The
/// underlying callback still owns cancellation and EOF semantics.
const ProbeInput = struct {
    allocator: std.mem.Allocator,
    context: *anyopaque,
    read_packet: ReadPacket,
    first: bool = true,
    pending_status: ?c_int = null,

    fn read(context: ?*anyopaque, buffer: [*c]u8, count: c_int) callconv(.c) c_int {
        const self: *ProbeInput = @ptrCast(@alignCast(context.?));
        if (self.pending_status) |status| {
            self.pending_status = null;
            return status;
        }
        const received = self.read_packet(self.context, buffer, count);
        if (!self.first or received <= 0 or received > count) return received;
        self.first = false;
        var total: usize = @intCast(received);
        const limit: usize = @min(Iamf.probe_capacity, @as(usize, @intCast(count)));
        while (total < limit and Iamf.incompleteStandaloneProbe(buffer[0..total])) {
            const space: c_int = @intCast(limit - total);
            const more = self.read_packet(self.context, buffer + total, space);
            if (more <= 0 or more > space) {
                self.pending_status = if (more <= 0) more else -c.EIO;
                break;
            }
            total += @intCast(more);
        }
        return @intCast(total);
    }
};

/// Owns the container, custom AVIO, selected stream, and one leased packet.
/// The AVIO callback context is owned by Decoder and outlives this object.
const Demuxer = struct {
    format: ?*c.AVFormatContext = null,
    packet: ?*c.AVPacket = null,
    io: ?*c.AVIOContext = null,
    probe_input: ?*ProbeInput = null,
    stream_index: c_int = -1,
    origin: ?i64 = null,

    fn attach(self: *Demuxer, allocator: std.mem.Allocator, opaque_context: *anyopaque, read_packet: ReadPacket, seek_packet: ?*const fn (?*anyopaque, i64, c_int) callconv(.c) i64) !void {
        if (seek_packet == null) {
            const probe = try allocator.create(ProbeInput);
            probe.* = .{ .allocator = allocator, .context = opaque_context, .read_packet = read_packet };
            self.probe_input = probe;
        }
        const buffer: [*c]u8 = @ptrCast(c.av_malloc(32768) orelse return error.OutOfMemory);
        const context: *anyopaque = if (self.probe_input) |probe| probe else opaque_context;
        const read: ReadPacket = if (self.probe_input != null) ProbeInput.read else read_packet;
        self.io = c.avio_alloc_context(buffer, 32768, 0, context, read, null, seek_packet);
        if (self.io == null) {
            c.av_free(buffer);
            return error.OutOfMemory;
        }
        self.format = c.avformat_alloc_context() orelse return error.OutOfMemory;
        self.format.?.pb = self.io;
        self.format.?.flags |= c.AVFMT_FLAG_CUSTOM_IO;
    }

    fn deinit(self: *Demuxer) void {
        c.av_packet_free(&self.packet);
        c.avformat_close_input(&self.format);
        if (self.io) |io| {
            c.av_free(io.buffer);
            c.avio_context_free(&self.io);
        }
        if (self.probe_input) |probe| probe.allocator.destroy(probe);
        self.* = .{};
    }

    // FFmpeg's raw TrueHD probe needs hundreds of frames. For short files
    // validate the complete initial access unit, not a suffix or sync word.
    // A single partial read stays inside this AVIO's 32 KiB rewind window,
    // even for a pipe; only seekable inputs may refill across short reads.
    fn rawTrueHdHint(self: *Demuxer) ![*c]const c.AVInputFormat {
        const io = self.io.?;
        var buf: [8192]u8 = undefined;
        const n = c.avio_read_partial(io, &buf, buf.len);
        if (n <= 0) return null;
        var len: usize = @intCast(n);
        if (io.seekable != 0) {
            if (len < 8) {
                const more = c.avio_read(io, buf[len..].ptr, @intCast(8 - len));
                if (more > 0) len += @intCast(more);
            }
            if (len >= 8 and std.mem.readInt(u32, buf[4..8], .big) == 0xf8726fba) {
                const total = @as(usize, std.mem.readInt(u16, buf[0..2], .big) & 0xfff) * 2;
                if (len < total) {
                    const more = c.avio_read(io, buf[len..].ptr, @intCast(total - len));
                    if (more > 0) len += @intCast(more);
                }
            }
        }
        if (c.avio_seek(io, 0, c.SEEK_SET) != 0) return error.SeekFailed;
        if (len < 8 or std.mem.readInt(u32, buf[4..8], .big) != 0xf8726fba) return null;
        var parser: @import("../decode/truehd/access_unit.zig").Parser = .{};
        var scratch: [8192]u8 = undefined;
        _ = parser.inspect(buf[0..len], &scratch) catch return null;
        return c.av_find_input_format("truehd");
    }

    fn open(self: *Demuxer, format_hint: [*c]const c.AVInputFormat) !void {
        const hint = if (format_hint != null) format_hint else try self.rawTrueHdHint();
        if (c.avformat_open_input(&self.format, null, hint, null) < 0) return error.OpenFailed;
        if (Iamf.hasAudioElements(self.format.?)) {
            // Descriptor groups already contain codec configuration. This is
            // only the metadata stream; IAMF owns all substream packet reads.
            for (self.format.?.stream_groups[0..self.format.?.nb_stream_groups]) |group| {
                if (group.*.type != c.AV_STREAM_GROUP_PARAMS_IAMF_AUDIO_ELEMENT) continue;
                if (group.*.nb_streams == 0) return error.NoAudio;
                self.stream_index = group.*.streams[0].*.index;
                return;
            }
            unreachable;
        }
        // FLAC STREAMINFO and ALAC's configuration contain the complete decoder
        // parameters. Probing their packets again can pull megabytes over a remote
        // descriptor before the first sample is allowed to play.
        const header_audio = c.av_find_best_stream(self.format, c.AVMEDIA_TYPE_AUDIO, -1, -1, null, 0);
        const complete_lossless_header = if (header_audio >= 0) blk: {
            const parameters = self.format.?.streams[@intCast(header_audio)].*.codecpar;
            break :blk (parameters.*.codec_id == c.AV_CODEC_ID_ALAC or parameters.*.codec_id == c.AV_CODEC_ID_FLAC) and
                parameters.*.sample_rate > 0 and parameters.*.ch_layout.nb_channels > 0 and parameters.*.extradata_size > 0;
        } else false;
        if (!complete_lossless_header and c.avformat_find_stream_info(self.format, null) < 0) return error.StreamInfoFailed;
        self.stream_index = c.av_find_best_stream(self.format, c.AVMEDIA_TYPE_AUDIO, -1, -1, null, 0);
        if (self.stream_index < 0) return error.NoAudio;
        self.packet = c.av_packet_alloc() orelse return error.OutOfMemory;
    }

    fn stream(self: *const Demuxer) *c.AVStream {
        return self.format.?.streams[@intCast(self.stream_index)];
    }

    fn durationMs(self: *const Demuxer) u64 {
        if (self.format.?.duration >= 1000) return @intCast(@divTrunc(self.format.?.duration, 1000));
        const selected = self.stream();
        if (selected.duration <= 0) return 0;
        const value = c.av_rescale_q(selected.duration, selected.time_base, .{ .num = 1, .den = 1000 });
        return if (value > 0) @intCast(value) else 0;
    }

    /// Packet data is borrowed until releasePacket, seek, or close.
    fn nextPacket(self: *Demuxer, check_io_error: bool) !?*c.AVPacket {
        while (true) {
            const result = c.av_read_frame(self.format, self.packet);
            if (result < 0) {
                if (result != c.AVERROR_EOF) return error.ReadFailed;
                if (check_io_error and self.io.?.@"error" < 0 and self.io.?.@"error" != c.AVERROR_EOF) return error.ReadFailed;
                return null;
            }
            if (self.packet.?.stream_index == self.stream_index) return self.packet.?;
            self.releasePacket();
        }
    }

    fn releasePacket(self: *Demuxer) void {
        c.av_packet_unref(self.packet);
    }

    fn streamOrigin(self: *const Demuxer) !i64 {
        if (self.origin) |latched| return latched;
        const stream_time = self.stream().start_time;
        if (stream_time != c.AV_NOPTS_VALUE) return stream_time;
        const container_time = self.format.?.start_time;
        if (container_time == c.AV_NOPTS_VALUE) return 0;
        const tb = self.stream().time_base;
        if (tb.num <= 0 or tb.den <= 0) return error.InvalidSeek;
        const ticks = @divFloor(@as(i128, container_time) * tb.den, @as(i128, 1_000_000) * tb.num);
        return std.math.cast(i64, ticks) orelse error.InvalidSeek;
    }

    fn seek(self: *Demuxer, milliseconds: u64) !void {
        if (self.io.?.seekable == 0) return error.NotSeekable;
        const tb = self.stream().time_base;
        if (tb.num <= 0 or tb.den <= 0) return error.InvalidSeek;
        // Latch the pre-seek timeline origin before FFmpeg can populate an
        // unset AVStream.start_time from the first post-seek packet PTS
        // (e.g. ALAC/FLAC streams that skip avformat_find_stream_info on open).
        const origin = try self.streamOrigin();
        const relative = @divFloor(@as(i128, milliseconds) * tb.den, @as(i128, 1000) * tb.num);
        const pts = std.math.cast(i64, @as(i128, origin) + relative) orelse return error.InvalidSeek;
        if (pts == c.AV_NOPTS_VALUE) return error.InvalidSeek;
        self.origin = origin;
        if (c.av_seek_frame(self.format, self.stream_index, pts, c.AVSEEK_FLAG_BACKWARD) < 0) return error.SeekFailed;
        self.releasePacket();
    }

    fn prerollFrames(self: *const Demuxer, pts: i64, milliseconds: u64, rate: u32) !u64 {
        const tb = self.stream().time_base;
        if (tb.num <= 0 or tb.den <= 0) return error.InvalidSeek;
        const target = @divFloor(@as(i128, milliseconds) * rate, 1000);
        const elapsed = @as(i128, pts) - @as(i128, try self.streamOrigin());
        // The difference of i64 clocks times positive i32 and u32 fits i128.
        // Compute a single rational difference and round up to the first
        // sample at/after the requested output frame, not two rounded ms clocks.
        const distance = try std.math.sub(i128, target * tb.den, elapsed * tb.num * rate);
        if (distance <= 0) return 0;
        const frames = @divTrunc(distance, tb.den) + @as(i128, @intFromBool(@rem(distance, tb.den) != 0));
        return std.math.cast(u64, frames) orelse error.InvalidSeek;
    }

    fn tag(self: *const Demuxer, key: [:0]const u8) ?[]const u8 {
        var value = c.av_dict_get(self.format.?.metadata, key.ptr, null, 0);
        if (value == null) value = c.av_dict_get(self.stream().metadata, key.ptr, null, 0);
        return if (value != null) std.mem.span(value.*.value) else null;
    }
    fn cover(self: *const Demuxer) ?[]const u8 {
        for (self.format.?.streams[0..self.format.?.nb_streams]) |candidate| {
            if (candidate.*.disposition & c.AV_DISPOSITION_ATTACHED_PIC != 0 and candidate.*.attached_pic.size > 0)
                return candidate.*.attached_pic.data[0..@intCast(candidate.*.attached_pic.size)];
        }
        return null;
    }
};

/// Owns FFmpeg codec state. Decoded frames have the codec's native format and
/// remain valid only until released; no resampling or layout mapping occurs here.
const Codec = struct {
    context: ?*c.AVCodecContext = null,
    frame: ?*c.AVFrame = null,

    fn open(self: *Codec, parameters: [*c]const c.AVCodecParameters) !void {
        const codec = c.avcodec_find_decoder(parameters.*.codec_id) orelse return error.UnsupportedCodec;
        self.context = c.avcodec_alloc_context3(codec) orelse return error.OutOfMemory;
        if (c.avcodec_parameters_to_context(self.context, parameters) < 0) return error.CodecParameters;
        if (c.avcodec_open2(self.context, codec, null) < 0) return error.CodecOpenFailed;
        if (self.context.?.sample_rate <= 0) return error.InvalidOutputFormat;
        self.frame = c.av_frame_alloc() orelse return error.OutOfMemory;
    }

    fn deinit(self: *Codec) void {
        c.av_frame_free(&self.frame);
        c.avcodec_free_context(&self.context);
        self.* = .{};
    }

    fn receive(self: *Codec) c_int {
        return c.avcodec_receive_frame(self.context, self.frame);
    }

    fn send(self: *Codec, packet: ?*const c.AVPacket) c_int {
        return c.avcodec_send_packet(self.context, packet);
    }

    fn flush(self: *Codec) void {
        c.avcodec_flush_buffers(self.context);
    }

    fn releaseFrame(self: *Codec) void {
        c.av_frame_unref(self.frame);
    }
};

fn avChannel(speaker: formats.Speaker) !c_uint {
    return switch (speaker) {
        .mono, .front_center => c.AV_CHAN_FRONT_CENTER,
        .front_left => c.AV_CHAN_FRONT_LEFT,
        .front_right => c.AV_CHAN_FRONT_RIGHT,
        .lfe => c.AV_CHAN_LOW_FREQUENCY,
        .side_left => c.AV_CHAN_SIDE_LEFT,
        .side_right => c.AV_CHAN_SIDE_RIGHT,
        .back_left => c.AV_CHAN_BACK_LEFT,
        .back_right => c.AV_CHAN_BACK_RIGHT,
        .back_center => c.AV_CHAN_BACK_CENTER,
        .top_front_left => c.AV_CHAN_TOP_FRONT_LEFT,
        .top_front_right => c.AV_CHAN_TOP_FRONT_RIGHT,
        .top_front_center => c.AV_CHAN_TOP_FRONT_CENTER,
        .top_back_left => c.AV_CHAN_TOP_BACK_LEFT,
        .top_back_right => c.AV_CHAN_TOP_BACK_RIGHT,
        .top_back_center => c.AV_CHAN_TOP_BACK_CENTER,
        .top_center => c.AV_CHAN_TOP_CENTER,
        .top_side_left => c.AV_CHAN_TOP_SIDE_LEFT,
        .top_side_right => c.AV_CHAN_TOP_SIDE_RIGHT,
        .front_left_of_center => c.AV_CHAN_FRONT_LEFT_OF_CENTER,
        .front_right_of_center => c.AV_CHAN_FRONT_RIGHT_OF_CENTER,
        .bottom_front_left => c.AV_CHAN_BOTTOM_FRONT_LEFT,
        .bottom_front_right => c.AV_CHAN_BOTTOM_FRONT_RIGHT,
        .bottom_front_center => c.AV_CHAN_BOTTOM_FRONT_CENTER,
        .lfe2 => c.AV_CHAN_LOW_FREQUENCY_2,
        .wide_left => c.AV_CHAN_WIDE_LEFT,
        .wide_right => c.AV_CHAN_WIDE_RIGHT,
        else => error.UnsupportedOutputLayout,
    };
}

/// Compatibility output for existing playback/analysis callers, independent of
/// packet I/O and codec state. Output is interleaved f32 in the requested layout.
fn exactFrontStereo(layout: *const c.AVChannelLayout) bool {
    // Unspecified 2-channel or stereo-downmix aliases are not evidence.
    return layout.order == c.AV_CHANNEL_ORDER_NATIVE and layout.nb_channels == 2 and
        c.av_channel_layout_index_from_channel(layout, c.AV_CHAN_FRONT_LEFT) == 0 and
        c.av_channel_layout_index_from_channel(layout, c.AV_CHAN_FRONT_RIGHT) == 1;
}

const LegacyOutput = struct {
    resampler: ?*c.SwrContext = null,
    samples: std.ArrayList(f32) = .empty,
    channels: u16 = 0,
    reorder: ?[formats.max_channels]usize = null,
    direct_stereo_in_wide: bool = false,
    input_layout: c.AVChannelLayout = std.mem.zeroes(c.AVChannelLayout),
    input_format: c.AVSampleFormat = c.AV_SAMPLE_FMT_NONE,
    input_rate: c_int = 0,
    submitted_frame: bool = false,

    fn open(self: *LegacyOutput, source: *const c.AVCodecContext, rate: u32, channels: u16, named: ?formats.Layout) !void {
        return self.openFormat(&source.ch_layout, source.sample_fmt, source.sample_rate, rate, channels, named);
    }

    fn openFormat(self: *LegacyOutput, source_layout: *const c.AVChannelLayout, sample_format: c.AVSampleFormat, source_rate: c_int, rate: u32, channels: u16, named: ?formats.Layout) !void {
        if (source_rate <= 0 or sample_format == c.AV_SAMPLE_FMT_NONE or
            c.av_channel_layout_check(source_layout) == 0)
            return error.InvalidDecodedAudioFormat;
        self.channels = channels;
        var layout: c.AVChannelLayout = std.mem.zeroes(c.AVChannelLayout);
        if (named) |target| {
            if (!target.valid() or target.channels() != channels) return error.InvalidOutputFormat;
            var mask: u64 = 0;
            for (target.speakers()) |speaker| {
                const channel = try avChannel(speaker);
                if (channel >= 64) return error.UnsupportedOutputLayout;
                mask |= @as(u64, 1) << @as(u6, @intCast(channel));
            }
            if (c.av_channel_layout_from_mask(&layout, mask) < 0) return error.UnsupportedOutputLayout;
            var order: [formats.max_channels]usize = undefined;
            var identity = true;
            for (target.speakers(), 0..) |speaker, index| {
                const actual = c.av_channel_layout_index_from_channel(&layout, @intCast(try avChannel(speaker)));
                if (actual < 0) return error.UnsupportedOutputLayout;
                order[index] = @intCast(actual);
                identity = identity and order[index] == index;
            }
            if (!identity) self.reorder = order;
        } else c.av_channel_layout_default(&layout, channels);
        defer c.av_channel_layout_uninit(&layout);
        if (c.swr_alloc_set_opts2(&self.resampler, &layout, c.AV_SAMPLE_FMT_FLT, @intCast(rate), source_layout, sample_format, source_rate, 0, null) < 0) return error.ResamplerFailed;
        if (rate != @as(u32, @intCast(source_rate))) {
            if (c.av_opt_set_int(self.resampler, "filter_size", 64, 0) < 0 or
                c.av_opt_set_int(self.resampler, "exact_rational", 1, 0) < 0)
                return error.ResamplerFailed;
        }
        if (c.swr_init(self.resampler) < 0) return error.ResamplerFailed;
        if (c.av_channel_layout_copy(&self.input_layout, source_layout) < 0) return error.ResamplerFailed;
        self.input_format = sample_format;
        self.input_rate = source_rate;
        if (named) |wide| {
            var matrix_volume: f64 = 0;
            var matrix_max: f64 = 0;
            var encoding: i64 = 0;
            const speakers = wide.speakers();
            // This locally allocated SWR never receives a custom matrix.
            // For specified FL/FR present in the target the default matrix is
            // identity on the named fronts, zero elsewhere (unaccounted=0).
            self.direct_stereo_in_wide = channels > 2 and exactFrontStereo(source_layout) and
                std.mem.indexOfScalar(formats.Speaker, speakers, .front_left) != null and
                std.mem.indexOfScalar(formats.Speaker, speakers, .front_right) != null and
                c.av_opt_get_double(self.resampler, "rematrix_volume", 0, &matrix_volume) >= 0 and matrix_volume == 1 and
                c.av_opt_get_double(self.resampler, "rematrix_maxval", 0, &matrix_max) >= 0 and matrix_max == 0 and
                c.av_opt_get_int(self.resampler, "matrix_encoding", 0, &encoding) >= 0 and encoding == c.AV_MATRIX_ENCODING_NONE;
        }
    }

    fn ensureFrame(self: *LegacyOutput, allocator: std.mem.Allocator, frame: *const c.AVFrame, rate: u32, named: ?formats.Layout) !void {
        if (frame.sample_rate <= 0 or frame.format < 0 or c.av_channel_layout_check(&frame.ch_layout) == 0)
            return error.InvalidDecodedAudioFormat;
        const sample_format: c.AVSampleFormat = @intCast(frame.format);
        if (frame.sample_rate == self.input_rate and sample_format == self.input_format and
            c.av_channel_layout_compare(&self.input_layout, &frame.ch_layout) == 0) return;

        // A stale SWR can interpret the new AVFrame with the wrong plane
        // count or element width. Reconfigure before borrowing any input.
        // If the old converter still owes samples, fail explicitly rather
        // than silently discard its tail or splice different timelines.
        if (self.submitted_frame and c.swr_get_delay(self.resampler, self.input_rate) > 0)
            return error.LegacyInputFormatChanged;
        var replacement: LegacyOutput = .{};
        errdefer replacement.deinit(allocator);
        try replacement.openFormat(&frame.ch_layout, sample_format, frame.sample_rate, rate, self.channels, named);
        replacement.direct_stereo_in_wide = replacement.direct_stereo_in_wide and self.direct_stereo_in_wide and !self.submitted_frame;
        self.deinit(allocator);
        self.* = replacement;
    }

    fn reset(self: *LegacyOutput) !void {
        c.swr_close(self.resampler);
        if (c.swr_init(self.resampler) < 0) return error.ResamplerFailed;
        self.submitted_frame = false;
    }

    fn deinit(self: *LegacyOutput, allocator: std.mem.Allocator) void {
        c.swr_free(&self.resampler);
        c.av_channel_layout_uninit(&self.input_layout);
        self.samples.deinit(allocator);
        self.* = .{};
    }

    fn conceal(self: *LegacyOutput, allocator: std.mem.Allocator, frames: usize) ![]const f32 {
        try self.samples.resize(allocator, frames * self.channels);
        @memset(self.samples.items, 0);
        return self.samples.items;
    }
    fn convert(self: *LegacyOutput, allocator: std.mem.Allocator, input: [*c][*c]u8, frames: c_int) ![]const f32 {
        const capacity = c.swr_get_out_samples(self.resampler, frames);
        if (capacity < 0) return error.ResamplerFailed;
        try self.samples.resize(allocator, @as(usize, @intCast(@max(1, capacity))) * self.channels);
        var output = [_][*c]u8{@ptrCast(self.samples.items.ptr)};
        const converted = c.swr_convert(self.resampler, &output, capacity, @ptrCast(input), frames);
        if (converted < 0) return error.ResamplerFailed;
        if (frames > 0) self.submitted_frame = true;
        const converted_samples = self.samples.items[0 .. @as(usize, @intCast(converted)) * self.channels];
        if (self.reorder) |*order| {
            var sample: [formats.max_channels]f32 = undefined;
            for (0..@as(usize, @intCast(converted))) |i| {
                const frame = converted_samples[i * self.channels ..][0..self.channels];
                for (sample[0..self.channels], order[0..self.channels]) |*dst, index| dst.* = frame[index];
                @memcpy(frame, sample[0..self.channels]);
            }
        }
        return converted_samples;
    }
};

/// Composes demux, native-frame decode, and legacy packed PCM output on one
/// decoder worker; render never receives an FFmpeg context.
pub const Decoder = struct {
    allocator: std.mem.Allocator,
    demux: Demuxer = .{},
    codec: Codec = .{},
    output: LegacyOutput = .{},
    iamf: ?Iamf.Decoder = null,
    iamf_hoa: ?AmbisonicInput = null,
    iamf_objects: ?*@import("../spatial/track_graph.zig").Track = null,
    iamf_speaker_pcm: std.ArrayList(f32) = .empty,
    iamf_read_mode: enum { none, typed, legacy } = .none,
    iamf_started: bool = false,
    joc: ?*Joc.Backend = null,
    joc_held: bool = false,
    joc_mode: enum { none, native, legacy } = .none,
    truehd: ?*TrueHd.Backend = null,
    truehd_mode: enum { none, native, legacy } = .none,
    truehd_held: bool = false,
    truehd_prepared: ?TrueHd.Lease = null,
    truehd_prefix: ?*TrueHdPrefix = null,
    truehd_cursor: usize = 0,
    truehd_media_next: ?u64 = null,
    scene_pcm_cursor: ?u64 = null,
    pending_bed_output: ?LegacyOutput = null,
    scene_pcm_pending: []const f32 = &.{},
    scene_pcm_sample_format: c.AVSampleFormat = c.AV_SAMPLE_FMT_NONE,
    scene_pcm_discontinuity: bool = false,
    // Borrowed compatibility views for Cast remux. Demuxer alone owns the pointers.
    format: ?*c.AVFormatContext = null,
    file: ?*c.FILE = null,
    positioned: ?*@import("../file_io.zig").File = null,
    source_input: ?*@import("../audio_source.zig").Input = null,
    stream_index: c_int = -1,
    rate: u32,
    channels: u16,
    output_layout: ?formats.Layout = null,
    duration_ms: u64 = 0,
    eof: bool = false,
    flushed: bool = false,
    skip_frames: u64 = 0,
    seek_target_ms: ?u64 = null,
    ios_seek_pending: ?u64 = null,
    ios_first_pcm_observed: bool = false,
    ios_seek_evidence: ?IosSeekEvidence = null,
    damaged_packets: u8 = 0,
    packet_frames: usize = 0,

    pub const IosSeekEvidence = struct { requested_ms: u64, position_us: u64, rate: u32 };

    pub fn openPath(allocator: std.mem.Allocator, path: [:0]const u8, rate: u32, channels: u16) !Decoder {
        const file: *c.FILE = @ptrCast(@alignCast(c.fa_fopen_utf8(path.ptr) orelse return error.OpenFailed));
        return openFile(allocator, file, rate, channels, null);
    }
    pub fn openPathLayout(allocator: std.mem.Allocator, path: [:0]const u8, rate: u32, layout: formats.Layout) !Decoder {
        if (!layout.valid()) return error.InvalidOutputLayout;
        const file: *c.FILE = @ptrCast(@alignCast(c.fa_fopen_utf8(path.ptr) orelse return error.OpenFailed));
        return openFile(allocator, file, rate, @intCast(layout.channels()), layout);
    }
    pub fn openFdLayout(allocator: std.mem.Allocator, original: c_int, rate: u32, layout: formats.Layout) !Decoder {
        if (!layout.valid()) return error.InvalidOutputLayout;
        return openFdInternal(allocator, original, rate, @intCast(layout.channels()), layout);
    }
    pub fn openFd(allocator: std.mem.Allocator, original: c_int, rate: u32, channels: u16) !Decoder {
        return openFdInternal(allocator, original, rate, channels, null);
    }
    fn openFdInternal(allocator: std.mem.Allocator, original: c_int, rate: u32, channels: u16, layout: ?formats.Layout) !Decoder {
        const fd = try duplicate(original);
        const start = if (native == .windows) 0 else c.fa_fd_position(fd);
        const end = c.fa_fd_size(fd);
        // The positional descriptor path accepts regular files, not pipes.
        // Live I/O belongs to openSource and its cancellable worker callback.
        if (start < 0 or end < start) {
            close(fd);
            return error.NotSeekable;
        }
        const io_file = allocator.create(@import("../file_io.zig").File) catch |err| {
            close(fd);
            return err;
        };
        io_file.* = .{ .fd = fd, .start = start, .size = end - start };
        var self: Decoder = .{ .allocator = allocator, .positioned = io_file, .rate = rate, .channels = channels, .output_layout = layout };
        errdefer self.deinit();
        if (channels == 0 or channels > 32) return error.InvalidOutputFormat;
        try self.demux.attach(allocator, io_file, @import("../file_io.zig").File.read, @import("../file_io.zig").File.seek);
        try self.initialize(null);
        return self;
    }
    fn openFile(allocator: std.mem.Allocator, file: *c.FILE, rate: u32, channels: u16, layout: ?formats.Layout) !Decoder {
        var self: Decoder = .{ .allocator = allocator, .file = file, .rate = rate, .channels = channels, .output_layout = layout };
        errdefer self.deinit();
        if (channels == 0 or channels > 32) return error.InvalidOutputFormat;
        try self.demux.attach(allocator, file, readPacket, seekPacket);
        try self.initialize(null);
        return self;
    }
    pub fn openSource(allocator: std.mem.Allocator, source: @import("../audio_source.zig").Source, seekable: bool, rate: u32) !Decoder {
        return openSourceLayout(allocator, source, seekable, rate, null);
    }
    pub fn openSourceLayout(allocator: std.mem.Allocator, source: @import("../audio_source.zig").Source, seekable: bool, rate: u32, layout: ?formats.Layout) !Decoder {
        if (layout) |named| if (!named.valid()) return error.InvalidOutputLayout;
        const Input = @import("../audio_source.zig").Input;
        const input = try allocator.create(Input);
        input.* = .{ .source = source };
        var self: Decoder = .{ .allocator = allocator, .source_input = input, .rate = rate, .channels = if (layout) |named| @intCast(named.channels()) else 2, .output_layout = layout };
        errdefer self.deinit();
        try self.demux.attach(allocator, input, Input.read, if (seekable) Input.seek else null);
        self.demux.format.?.probesize = 1024 * 1024;
        self.demux.format.?.max_analyze_duration = 1000000;
        try self.initialize(null);
        return self;
    }
    fn initialize(self: *Decoder, format_hint: [*c]const c.AVInputFormat) !void {
        self.iamf = try Iamf.Decoder.openStandaloneV2(self.allocator, self.demux.format.?);
        if (self.iamf != null) {
            self.demux.stream_index = 0;
        } else {
            try self.demux.open(format_hint);
            self.iamf = try Iamf.Decoder.open(self.allocator, self.demux.format.?);
        }
        if (self.iamf) |*decoder| {
            if (self.rate == 0) self.rate = decoder.rate;
            self.duration_ms = self.demux.durationMs();
            self.format = self.demux.format;
            self.stream_index = self.demux.stream_index;
            return;
        }
        try self.codec.open(self.demux.stream().codecpar);
        const source = self.codec.context.?;
        // A zero requested rate keeps decoding at the source clock; the
        // compatibility output still packs or maps channels when requested.
        if (source.sample_rate <= 0) return error.InvalidDecodedAudioFormat;
        if (self.rate == 0) self.rate = @intCast(source.sample_rate);
        self.duration_ms = self.demux.durationMs();
        try self.output.open(source, self.rate, self.channels, self.output_layout);
        self.format = self.demux.format;
        self.stream_index = self.demux.stream_index;
    }

    fn closeBackend(self: *Decoder) void {
        if (self.joc) |backend| backend.destroy(self.allocator);
        self.joc = null;
        self.joc_held = false;
        self.joc_mode = .none;
        self.releaseTrueHdPrefix();
        if (self.truehd) |backend| self.allocator.destroy(backend);
        self.truehd = null;
        self.truehd_mode = .none;
        self.truehd_prepared = null;
        self.truehd_held = false;
        self.truehd_cursor = 0;
        self.truehd_media_next = null;
        if (self.iamf) |*decoder| decoder.close();
        self.iamf = null;
        self.iamf_hoa = null;
        if (self.iamf_objects) |renderer| renderer.destroy();
        self.iamf_objects = null;
        self.iamf_read_mode = .none;
        self.iamf_started = false;
        self.iamf_speaker_pcm.deinit(self.allocator);
        self.iamf_speaker_pcm = .empty;
        self.discardBedOffer();
        self.output.deinit(self.allocator);
        self.codec.deinit();
        self.demux.deinit();
        self.format = null;
        self.stream_index = -1;
    }

    pub fn deinit(self: *Decoder) void {
        self.closeBackend();
        if (self.file) |file| _ = c.fclose(file);
        if (self.positioned) |file| {
            close(file.fd);
            self.allocator.destroy(file);
        }
        if (self.source_input) |input| self.allocator.destroy(input);
        self.* = undefined;
    }
    fn readPacket(context: ?*anyopaque, buffer: [*c]u8, size: c_int) callconv(.c) c_int {
        const file: *c.FILE = @ptrCast(@alignCast(context.?));
        const count = c.fread(buffer, 1, @intCast(size), file);
        if (count > 0) return @intCast(count);
        return if (c.ferror(file) != 0) c.FA_AVERROR_EIO else c.AVERROR_EOF;
    }
    fn seekPacket(context: ?*anyopaque, offset: i64, flags: c_int) callconv(.c) i64 {
        const file: *c.FILE = @ptrCast(@alignCast(context.?));
        if (flags & c.AVSEEK_SIZE != 0) {
            const current = tellFile(file);
            if (current < 0 or seekFile(file, 0, c.SEEK_END) != 0) return -1;
            const length = tellFile(file);
            if (seekFile(file, current, c.SEEK_SET) != 0) return -1;
            return length;
        }
        if (seekFile(file, offset, flags & ~@as(c_int, c.AVSEEK_FORCE)) != 0) return -1;
        return tellFile(file);
    }
    pub fn seek(self: *Decoder, milliseconds: u64) !void {
        if (@import("builtin").os.tag == .ios) {
            self.ios_seek_pending = null;
            self.ios_seek_evidence = null;
            self.ios_first_pcm_observed = false;
        }
        const bounded = if (self.duration_ms > 0) @min(milliseconds, self.duration_ms) else milliseconds;
        if (bounded > std.math.maxInt(i64) / 1000) return error.InvalidSeek;
        if (self.iamf) |*decoder| {
            const frame = try std.math.mul(u64, bounded, decoder.rate) / 1000;
            decoder.seek(frame) catch |err| switch (err) {
                error.IamfReopenRequired => try self.rewindIamf(decoder, frame),
                else => return err,
            };
            if (self.output.resampler != null) try self.output.reset();
            self.iamf_started = false;
            self.skip_frames = 0;
            return;
        }
        if (self.joc) |backend| {
            // Pre-roll both MDCT and QMF histories before slicing the target
            // sample. Raw E-AC-3 has no seek table: rebuild from byte zero.
            const target = try std.math.mul(u64, bounded, 48);
            const fmt = self.demux.format.?;
            if (self.demux.io.?.seekable == 0) return error.NotSeekable;
            const raw = fmt.iformat == c.av_find_input_format("eac3") or fmt.iformat == c.av_find_input_format("ac3");
            const stream = self.demux.stream();
            const origin = if (stream.start_time == c.AV_NOPTS_VALUE) 0 else stream.start_time;
            const preroll = c.av_rescale_q(@intCast(bounded -| 96), .{ .num = 1, .den = 1000 }, stream.time_base);
            const timestamp = try std.math.add(i64, origin, preroll);
            const status = if (raw) c.av_seek_frame(fmt, -1, 0, c.AVSEEK_FLAG_BYTE) else c.av_seek_frame(fmt, self.stream_index, timestamp, c.AVSEEK_FLAG_BACKWARD);
            if (status < 0) return error.SeekFailed;
            self.demux.releasePacket();
            self.joc_held = false;
            self.joc_mode = .native;
            backend.reset(target);
            return;
        }
        const scene_frame: ?u64 = if (self.scene_pcm_cursor != null)
            std.math.cast(u64, @divFloor(@as(i128, bounded) * self.rate, 1000)) orelse return error.InvalidSeek
        else null;
        self.joc_held = false;
        if (self.isTrueHd() and self.truehd_mode != .legacy) {
            // A restart header is not an OAMD random-access point. Rebuild
            // predictors, pending metadata and active ramps from the origin on
            // the decode worker, then trim the exact target AU in readBlock.
            const ctx = self.demux.format.?;
            if (self.demux.io.?.seekable == 0) return error.NotSeekable;
            const raw = ctx.iformat == c.av_find_input_format("truehd");
            const origin = self.demux.stream().start_time;
            const status = if (raw)
                c.av_seek_frame(ctx, -1, 0, c.AVSEEK_FLAG_BYTE)
            else
                c.av_seek_frame(ctx, self.stream_index, if (origin == c.AV_NOPTS_VALUE) 0 else origin, c.AVSEEK_FLAG_BACKWARD);
            if (status < 0) return error.SeekFailed;
            self.demux.releasePacket();
        } else try self.demux.seek(bounded);
        self.releaseTrueHdPrefix();
        if (self.truehd) |backend| backend.reset();
        if (self.truehd_mode != .legacy) self.truehd_mode = .none;
        self.truehd_prepared = null;
        self.truehd_held = false;
        self.truehd_cursor = 0;
        self.truehd_media_next = null;
        self.codec.flush();
        try self.output.reset();
        self.eof = false;
        self.flushed = false;
        self.damaged_packets = 0;
        self.packet_frames = 0;
        self.skip_frames = 0;
        self.seek_target_ms = bounded;
        if (@import("builtin").os.tag == .ios and !self.isTrueHd()) self.ios_seek_pending = bounded;
        if (scene_frame) |frame| {
            self.scene_pcm_cursor = frame;
            self.scene_pcm_pending = &.{};
            self.scene_pcm_discontinuity = true;
        }
    }
    /// Raw IAMF has no timestamp index, and avformat_flush alone does not
    /// clear its private mix-gain cache. Reparse descriptors from byte zero;
    /// the outer demuxer retains its custom AVIO lease until replacement.
    fn rewindIamf(self: *Decoder, decoder: *Iamf.Decoder, frame: u64) !void {
        const io = self.demux.io.?;
        if (io.seekable == 0) return error.NotSeekable;
        const saved = c.avio_seek(io, 0, c.SEEK_CUR);
        if (saved < 0 or c.avio_seek(io, 0, c.SEEK_SET) != 0) return error.IamfSeekUnavailable;
        errdefer _ = c.avio_seek(io, saved, c.SEEK_SET);
        var replacement: Demuxer = .{ .format = c.avformat_alloc_context() orelse return error.OutOfMemory };
        errdefer replacement.deinit();
        replacement.format.?.pb = io;
        replacement.format.?.flags |= c.AVFMT_FLAG_CUSTOM_IO;
        try replacement.open(c.av_find_input_format("iamf"));
        var fresh = (try Iamf.Decoder.open(self.allocator, replacement.format.?)) orelse return error.InvalidIamfHeader;
        errdefer fresh.close();
        if (fresh.rate != decoder.rate or fresh.headphones_mode != decoder.headphones_mode or
            !std.meta.eql(fresh.signalFormat(), decoder.signalFormat())) return error.IamfSourceChanged;
        try fresh.seek(frame);
        decoder.close();
        self.demux.io = null;
        self.demux.deinit();
        self.demux = replacement;
        self.demux.io = io;
        self.format = self.demux.format;
        self.stream_index = self.demux.stream_index;
        decoder.* = fresh;
    }

    /// Null means the source did not expose a supported rendering directive.
    /// Never infer a mode from a scene's channel count.
    pub fn iamfHeadphonesMode(self: *const Decoder) ?Iamf.HeadphonesMode {
        return if (self.iamf) |*decoder| decoder.headphones_mode else null;
    }

    /// Native lease without output resampling or channel rendering. Do not
    /// alternate typed and already-rendered reads on the same decoder.
    pub fn spatialFormat(self: *const Decoder) ?NativeBlock.Format {
        if (self.iamf) |*decoder| return decoder.signalFormat();
        if (self.joc != null) return Joc.Backend.spatialFormat();
        if (self.truehd_mode == .native or self.truehd_prepared != null) {
            var fmt = self.truehd.?.spatialFormat() orelse return null;
            if (self.truehd_prefix) |prefix| fmt.objects.bed_layout = prefix.layout;
            return fmt;
        }
        return null;
    }

    pub fn nativeSampleRate(self: *const Decoder) ?u32 {
        if (self.iamf) |*decoder| return decoder.rate;
        if (self.joc != null) return 48000;
        if (self.truehd_mode == .native or self.truehd_prepared != null) return @intCast(self.codec.context.?.sample_rate);
        return null;
    }

    /// Off-thread, before the first read. An unsuccessful activation or
    /// choosing the legacy route afterwards preserves the complete first AU.
    /// The verified asset is borrowed until decoder destruction.
    pub fn enableJoc(self: *Decoder, asset: *const Joc.Asset) !void {
        if (self.joc != null) return;
        if (self.joc_mode == .legacy or self.codec.context == null or self.seek_target_ms != null or
            self.demux.stream().codecpar.*.codec_id != c.AV_CODEC_ID_EAC3 or self.codec.context.?.sample_rate != 48000 or
            self.codec.context.?.ch_layout.nb_channels != 6) return error.UnsupportedJocProfile;
        const packet = if (self.joc_held) self.demux.packet.? else try self.demux.nextPacket(self.source_input != null) orelse return error.UnsupportedJocProfile;
        self.joc_held = true;
        const backend = try Joc.Backend.create(self.allocator, asset, self.demux.stream().codecpar);
        errdefer backend.destroy(self.allocator);
        _ = backend.push(packet, self.demux.stream()) catch return error.UnsupportedJocProfile;
        self.joc = backend;
    }

    /// Decline a probed scene before the first typed seek/read. The original
    /// packet is still held for PCM decode or a conventional seek.
    pub fn declineJoc(self: *Decoder) void {
        self.discardBedOffer();
        if (self.joc_mode != .none) return;
        if (self.joc) |backend| {
            backend.destroy(self.allocator);
            self.joc = null;
        }
        self.joc_mode = .legacy;
    }

    fn readJocBlock(self: *Decoder, backend: *Joc.Backend) !?NativeBlock.Block {
        if (self.joc_held) {
            // The first AU was fully validated and primed by enableJoc.
            self.demux.releasePacket();
            self.joc_held = false;
        }
        self.joc_mode = .native;
        while (!backend.exhausted) {
            const packet = try self.demux.nextPacket(self.source_input != null);
            defer if (packet != null) self.demux.releasePacket();
            if (try backend.push(packet, self.demux.stream())) |block| return block;
        }
        return null;
    }

    pub const NamedPcm = struct { layout: formats.Layout, rate: u32 };

    /// Select only named source roles. Unknown, discrete and unspecified
    /// beds must use the compatibility decoder, not invented speaker geometry.
    pub fn namedPcm(self: *const Decoder) ?NamedPcm {
        if (self.iamf != null) return null;
        const codec = self.codec.context orelse return null;
        const channel_layout = &codec.ch_layout;
        const n = channel_layout.nb_channels;
        if (n < 1 or n > formats.max_channels or channel_layout.order == c.AV_CHANNEL_ORDER_UNSPEC or
            codec.sample_rate < 8000 or codec.sample_rate > 384000) return null;
        var roles: [formats.max_channels]formats.Speaker = undefined;
        for (roles[0..@intCast(n)], 0..) |*dst, i| {
            const channel = c.av_channel_layout_channel_from_index(channel_layout, @intCast(i));
            var found = false;
            for (std.enums.values(formats.Speaker)) |speaker| {
                if (speaker == .mono) continue;
                if ((avChannel(speaker) catch continue) != channel) continue;
                dst.* = speaker;
                found = true;
                break;
            }
            if (!found) return null;
        }
        const layout: formats.Layout = .{ .custom = formats.SpeakerLayout.init(roles[0..@intCast(n)]) catch return null };
        // FFmpeg calls a single center feed FC. Within a one-channel
        // presentation it is mono; in a multi-channel recording FC remains FC.
        const ordered: formats.Layout = if (n == 1 and roles[0] == .front_center) .mono
            else if (layout.eql(&@as(formats.Layout, .stereo))) .stereo else layout;
        return .{ .layout = ordered, .rate = @intCast(codec.sample_rate) };
    }

    /// Called before the first PCM read. Keep native layout/rate and use swr
    /// only to pack samples; the presentation bridge does the final SRC.
    fn discardBedOffer(self: *Decoder) void {
        if (self.pending_bed_output) |*candidate| candidate.deinit(self.allocator);
        self.pending_bed_output = null;
    }

    pub fn prepareNamedPcm(self: *Decoder, pcm: NamedPcm) !void {
        self.discardBedOffer();
        var output: LegacyOutput = .{};
        errdefer output.deinit(self.allocator);
        const codec = self.codec.context.?;
        var packing_layout: c.AVChannelLayout = std.mem.zeroes(c.AVChannelLayout);
        c.av_channel_layout_default(&packing_layout, @intCast(pcm.layout.channels()));
        defer c.av_channel_layout_uninit(&packing_layout);
        try output.openFormat(&packing_layout, codec.sample_fmt, @intCast(pcm.rate), pcm.rate, @intCast(pcm.layout.channels()), null);
        self.scene_pcm_sample_format = codec.sample_fmt;
        self.pending_bed_output = output;
    }

    /// No fallible preparation after the scene queue is handed to the producer.
    pub fn beginNamedPcm(self: *Decoder, pcm: NamedPcm) void {
        const output = self.pending_bed_output.?;
        self.pending_bed_output = null;
        self.declineJoc();
        self.output.deinit(self.allocator);
        self.output = output;
        self.channels = @intCast(pcm.layout.channels());
        self.rate = pcm.rate;
        self.output_layout = pcm.layout;
        self.scene_pcm_cursor = 0;
        // A TrueHD probe that declined native objects must replay its PCM
        // packets; seek and read now use its conventional path.
        self.truehd_mode = .legacy;
    }

    pub fn readBlock(self: *Decoder) !?NativeBlock.Block {
        if (self.scene_pcm_cursor != null) {
            if (self.scene_pcm_pending.len == 0) self.scene_pcm_pending = try self.read();
            if (self.scene_pcm_pending.len == 0) return null;
            const cursor = self.scene_pcm_cursor.?;
            const channels: usize = self.channels;
            const frames: usize = @min(NativeBlock.max_pcm_scene_frames, self.scene_pcm_pending.len / channels);
            const samples = self.scene_pcm_pending[0 .. frames * channels];
            self.scene_pcm_cursor = try std.math.add(u64, cursor, frames);
            self.scene_pcm_pending = self.scene_pcm_pending[samples.len..];
            const discontinuity = self.scene_pcm_discontinuity;
            self.scene_pcm_discontinuity = false;
            return .{ .sample_rate = self.rate, .first_media_frame = cursor, .frames = frames, .discontinuity = discontinuity, .payload = .{ .pcm = .{ .layout = self.output_layout.?, .interleaved = samples } } };
        }
        if (self.joc) |backend| return self.readJocBlock(backend);
        if (self.iamf == null and self.isTrueHd()) return self.readTrueHdBlock();
        if (self.iamf_read_mode == .legacy) return error.IamfReadModeConflict;
        const decoder = if (self.iamf) |*d| d else return error.NoNativeBlockDecoder;
        self.iamf_read_mode = .typed;
        return decoder.read();
    }

    pub fn isTrueHd(self: *const Decoder) bool {
        return self.codec.context != null and self.demux.stream().codecpar.*.codec_id == c.AV_CODEC_ID_TRUEHD;
    }

    /// Probe one AU without committing to typed or legacy output. A scene
    /// which cannot render this layout may read conventional FFmpeg PCM
    /// starting at the original, still-leased packet. Repeated probes are free.
    pub fn probeTrueHd(self: *Decoder) !?u32 {
        if (!self.isTrueHd() or self.truehd_mode == .legacy) return null;
        if (self.truehd_mode == .native) return @intCast(self.codec.context.?.sample_rate);
        const prepared = try self.prepareTrueHdUnit() orelse return null;
        return prepared.block.sample_rate;
    }

    fn readTrueHdBlock(self: *Decoder) !?NativeBlock.Block {
        if (self.truehd_mode == .legacy) return error.TrueHdReadModeConflict;
        while (try self.prepareTrueHdUnit()) |result| {
            const block = result.block;
            self.truehd_mode = .native;
            self.truehd_media_next = std.math.add(u64, block.first_media_frame, block.frames) catch return error.InvalidTrueHdPacket;
            self.truehd_cursor += result.consumed;
            self.truehd_prepared = null;
            if (result.consumed != 0 and self.truehd_cursor == @as(usize, @intCast(self.demux.packet.?.size))) {
                self.demux.releasePacket();
                self.truehd_held = false;
                self.truehd_cursor = 0;
                if (self.truehd_prefix) |prefix| prefix.discardPackets();
            }
            if (self.seek_target_ms) |ms| {
                const target = try std.math.mul(u64, ms, block.sample_rate) / 1000;
                if (target >= self.truehd_media_next.?) continue;
                self.seek_target_ms = null;
                return try self.truehd.?.afterPreroll(block, target);
            }
            return block;
        }
        return null;
    }

    fn prepareTrueHdUnit(self: *Decoder) !?TrueHd.Lease {
        if (self.truehd_prepared) |lease| return lease;
        if (self.truehd_prefix) |prefix| {
            if (self.truehd_mode != .native) return error.MetadataNotReady;
            if (prefix.takeStaged()) |lease| return lease;
        }
        if (self.truehd == null) {
            const backend = try self.allocator.create(TrueHd.Backend);
            backend.* = .{};
            self.truehd = backend;
        }
        const packet = if (self.truehd_held) self.demux.packet.? else (try self.demux.nextPacket(self.source_input != null) orelse return null);
        self.truehd_held = true;
        if (packet.size <= 0 or packet.data == null) return error.InvalidTrueHdPacket;
        const bytes = packet.data[0..@intCast(packet.size)];
        if (self.truehd_cursor >= bytes.len) return error.InvalidTrueHdPacket;

        const stream = self.demux.stream();
        const source_rate = self.codec.context.?.sample_rate;
        if (source_rate <= 0) return error.InvalidAudioRate;
        const pts = if (packet.pts != c.AV_NOPTS_VALUE) packet.pts else packet.dts;
        const origin = if (stream.start_time != c.AV_NOPTS_VALUE) stream.start_time else 0;
        const time = if (pts == c.AV_NOPTS_VALUE) c.AV_NOPTS_VALUE else c.av_rescale_q(pts -| origin, stream.time_base, .{ .num = 1, .den = source_rate });
        const media: u64 = self.truehd_media_next orelse if (time < 0) 0 else @intCast(time);
        if (self.truehd_cursor == 0 and self.truehd_media_next != null and time >= 0) {
            // Container packet timestamps may be quantized (e.g. Matroska ms).
            // Keep the sample counter unless disagreement exceeds one tick.
            const tick = @max(1, c.av_rescale_q(1, stream.time_base, .{ .num = 1, .den = source_rate }));
            const actual: u64 = @intCast(time);
            if (@max(actual, media) - @min(actual, media) > @as(u64, @intCast(tick))) return error.TrueHdPacketTimelineDiscontinuity;
        }
        var result = self.truehd.?.decode(bytes[self.truehd_cursor..], media) catch |err| {
            if (err == error.MetadataNotReady and media == 0 and self.truehd_mode == .none and self.truehd_cursor == 0)
                return try self.prepareTrueHdPrefix(packet, @intCast(source_rate));
            return err;
        };
        if (self.truehd_prefix) |prefix| result = try prefix.mapAuthored(result);
        if (result.block.sample_rate != @as(u32, @intCast(source_rate))) return error.TrueHdPacketTimelineDiscontinuity;
        self.truehd_prepared = result;
        return result;
    }

    fn releaseTrueHdPrefix(self: *Decoder) void {
        const prefix = self.truehd_prefix orelse return;
        prefix.discardPackets();
        self.allocator.destroy(prefix);
        self.truehd_prefix = null;
    }

    /// Only a single raw elementary stream can be looked ahead this way:
    /// exactly one AU per packet, no other stream's packets to disturb.
    /// A separate FFmpeg codec keeps the legacy decoder pristine on decline.
    fn prepareTrueHdPrefix(self: *Decoder, first: *c.AVPacket, rate: u32) !TrueHd.Lease {
        const ctx = self.demux.format.?;
        if (ctx.iformat != c.av_find_input_format("truehd") or ctx.nb_streams != 1 or rate != 48000)
            return error.MetadataNotReady;
        const prefix = try self.allocator.create(TrueHdPrefix);
        prefix.* = .{};
        self.truehd_prefix = prefix;
        var core: Codec = .{};
        defer core.deinit();
        try core.open(self.demux.stream().codecpar);
        var packet = first;
        while (true) {
            if (packet.size <= 0 or packet.size > 8190 or packet.data == null or packet.stream_index != self.stream_index)
                return error.InvalidTrueHdPacket;
            const au = try self.truehd.?.decodeWindow(packet.data[0..@intCast(packet.size)], prefix.count);
            if (au.consumed != packet.size or au.block.sample_rate != rate or au.block.payload != .objects)
                return error.MetadataNotReady;
            const frames = self.truehd.?.pcm.count;
            if (core.send(packet) < 0 or core.receive() != 0) return error.MetadataNotReady;
            defer core.releaseFrame();
            try prefix.append(core.frame.?, rate, frames, frames - au.block.frames);
            if (au.block.frames != 0) {
                const prepared = try prefix.begin(au, @intCast(first.size));
                self.truehd_prepared = prepared;
                return prepared;
            }
            packet = try prefix.fetch(ctx);
        }
    }

    fn replayTrueHdPacket(self: *Decoder) bool {
        const prefix = self.truehd_prefix orelse return false;
        if (prefix.replay(self.demux.packet.?)) return true;
        self.releaseTrueHdPrefix();
        return false;
    }

    /// Legacy Cast's Matroska packer accepts exactly one audio elementary
    /// stream, and cannot carry IAMF groups/parameter OBUs.
    pub fn canRemuxSingleStream(self: *const Decoder) bool {
        return self.iamf == null;
    }

    fn namedIamfTarget(self: *const Decoder) !formats.Layout {
        return self.output_layout orelse switch (self.channels) {
            1 => .mono,
            2 => .stereo,
            6 => .five_one,
            8 => .seven_one,
            10 => .five_one_four,
            12 => .seven_one_four,
            else => error.UnsupportedOutputLayout,
        };
    }

    fn readIamf(self: *Decoder) ![]const f32 {
        if (self.iamf_read_mode == .typed) return error.IamfReadModeConflict;
        self.iamf_read_mode = .legacy;
        const decoder = &self.iamf.?;
        const target = try self.namedIamfTarget();
        while (true) {
            const out = blk: {
                const block = try decoder.read() orelse {
                    if (self.output.resampler == null) return &.{};
                    break :blk try self.output.convert(self.allocator, null, 0);
                };
                if (block.discontinuity and self.iamf_started) return error.IamfTimelineRequiresNativeBlocks;
                self.iamf_started = true;
                const input: []const f32, const input_layout: formats.Layout = switch (block.payload) {
                    .pcm => |pcm| .{ pcm.interleaved, pcm.layout },
                    .ambisonics => |hoa| result: {
                        // This compatibility sink is loudspeaker PCM. The native
                        // source node consumes readBlock() instead for headphone
                        // HRTF and presentation-time head tracking.
                        if (self.iamf_hoa == null) self.iamf_hoa = try AmbisonicInput.init(hoa.format.order, target, &.{});
                        try self.iamf_speaker_pcm.resize(self.allocator, block.frames * target.channels());
                        try self.iamf_hoa.?.matrix.decode(self.iamf_speaker_pcm.items, hoa.planes);
                        break :result .{ self.iamf_speaker_pcm.items, target };
                    },
                    .objects => result: {
                        // Compatibility PCM receivers (including non-native
                        // rates) use the same spatial adapter, then resample.
                        // Head tracking requires the native scene route.
                        if (self.iamf_objects == null) {
                            const Track = @import("../spatial/track_graph.zig").Track;
                            self.iamf_objects = try Track.create(self.allocator, block.sample_rate, decoder.signalFormat(), .{ .speakers = .{ .layout = target } });
                        }
                        const channels = target.channels();
                        try self.iamf_speaker_pcm.resize(self.allocator, block.frames * channels);
                        var offset: usize = 0;
                        while (offset < block.frames) {
                            const frames = @min(block.frames - offset, @import("../graph/graph.zig").block_frames);
                            const dest = self.iamf_speaker_pcm.items[offset * channels ..][0 .. frames * channels];
                            try self.iamf_objects.?.render(block, offset, frames, block.first_media_frame + offset, null, dest);
                            offset += frames;
                        }
                        break :result .{ self.iamf_speaker_pcm.items, target };
                    },
                };
                if (block.sample_rate == self.rate and input_layout.eql(&target)) break :blk input;
                if (self.output.resampler == null) {
                    var av_layout: c.AVChannelLayout = std.mem.zeroes(c.AVChannelLayout);
                    if (c.av_channel_layout_custom_init(&av_layout, @intCast(input_layout.channels())) < 0)
                        return error.InvalidIamfOutput;
                    defer c.av_channel_layout_uninit(&av_layout);
                    for (input_layout.speakers(), 0..) |speaker, i| av_layout.u.map[i].id = @intCast(try avChannel(speaker));
                    try self.output.openFormat(&av_layout, c.AV_SAMPLE_FMT_FLT, @intCast(block.sample_rate), self.rate, self.channels, target);
                }
                var bytes = [_][*c]u8{@ptrCast(@constCast(input.ptr))};
                const converted = try self.output.convert(self.allocator, &bytes, @intCast(block.frames));
                if (converted.len == 0) continue;
                break :blk converted;
            };
            if (out.len == 0) return out;
            const skip = @min(out.len / self.channels, self.skip_frames);
            self.skip_frames -= skip;
            if (skip * self.channels == out.len) continue;
            return out[skip * self.channels ..];
        }
    }

    /// The original encoded source is ordinary, labeled FL/FR and its
    /// legacy wide conversion preserved exactly that subspace. Do not infer
    /// eligibility from the output channel count or any nonzero sample.
    pub fn directWideStereo(self: *const Decoder) bool {
        return self.output.direct_stereo_in_wide and self.iamf == null and self.joc == null and
            (self.codec.context != null and switch (self.codec.context.?.codec_id) {
                c.AV_CODEC_ID_TRUEHD, c.AV_CODEC_ID_EAC3, c.AV_CODEC_ID_AC3 => false,
                else => true,
            });
    }

    fn recordIosSeekEvidence(self: *Decoder, frame: *const c.AVFrame, converted_frames: usize, dropped: usize, delay: i64) void {
        const requested_ms = self.ios_seek_pending orelse return;
        // A missing timestamp on the *first returned* frame cannot later
        // be retroactively turned into a successful paused seek by a later
        // frame. Don't change ordinary decode behavior to fabricate proof.
        self.ios_seek_pending = null;
        const pts = frame.best_effort_timestamp;
        if (self.seek_target_ms != null or pts == c.AV_NOPTS_VALUE or frame.pts != pts or
            frame.sample_rate != @as(c_int, @intCast(self.rate)) or delay != 0 or
            converted_frames != @as(usize, @intCast(frame.nb_samples))) return;
        const stream = self.demux.stream();
        const time_base = stream.time_base;
        if (time_base.den <= 0 or time_base.num <= 0 or self.rate == 0) return;
        if (stream.start_time == c.AV_NOPTS_VALUE and self.demux.format.?.start_time == c.AV_NOPTS_VALUE) return;
        const origin = self.demux.streamOrigin() catch return;
        const elapsed_ticks = @as(i128, pts) - @as(i128, origin);
        // Keep one rational clock sum: frame PTS relative to the original
        // stream + actually discarded samples, then floor only once.
        const numerator = elapsed_ticks * time_base.num * self.rate + @as(i128, dropped) * time_base.den;
        const micros_scaled = std.math.mul(i128, numerator, 1000000) catch return;
        const micros = @divFloor(micros_scaled, @as(i128, time_base.den) * self.rate);
        const position = std.math.cast(u64, micros) orelse return;
        self.ios_seek_evidence = .{ .requested_ms = requested_ms, .position_us = position, .rate = self.rate };
        // Rebase only when the first returned sample's exact same-rate PTS proves an overshoot.
        if (self.scene_pcm_discontinuity) {
            if (self.scene_pcm_cursor) |requested_frame| {
                const actual_frame = std.math.cast(u64, @divFloor(numerator, @as(i128, time_base.den))) orelse return;
                if (actual_frame > requested_frame) self.scene_pcm_cursor = actual_frame;
            }
        }
    }

    /// Returned PCM remains valid until the next read. Empty means end of stream.
    pub fn read(self: *Decoder) ![]const f32 {
        if (self.iamf != null) return self.readIamf();
        if (self.joc_mode == .native) return error.JocReadModeConflict;
        self.declineJoc();
        if (self.truehd_mode == .native) return error.TrueHdReadModeConflict;
        if (self.isTrueHd()) {
            self.truehd_prepared = null;
            self.truehd_mode = .legacy;
        }
        while (true) {
            const received = self.codec.receive();
            if (received == 0) {
                self.damaged_packets = 0;
                const frame = self.codec.frame.?;
                defer self.codec.releaseFrame();
                if (frame.nb_samples == 0) continue;
                if (frame.nb_samples < 0 or frame.extended_data == null) return error.InvalidDecodedAudioFormat;
                if (self.scene_pcm_cursor != null) {
                    // The codec context used for probing is not authoritative for
                    // each later frame. An order-only change is cheap to reorder;
                    // a new set/rate requires renegotiation, not a stale remix.
                    const expected = self.output_layout.?;
                    if (frame.ch_layout.nb_channels != self.channels or
                        frame.ch_layout.order == c.AV_CHANNEL_ORDER_UNSPEC or
                        frame.sample_rate != @as(c_int, @intCast(self.rate)) or
                        frame.format != self.scene_pcm_sample_format)
                        return error.NamedBedFormatChanged;
                    var order: [formats.max_channels]usize = undefined;
                    var identity = true;
                    for (expected.speakers(), 0..) |speaker, i| {
                        const index = c.av_channel_layout_index_from_channel(&frame.ch_layout, @intCast(try avChannel(speaker)));
                        if (index < 0 or index >= self.channels) return error.NamedBedFormatChanged;
                        order[i] = @intCast(index);
                        identity = identity and order[i] == i;
                    }
                    self.output.reorder = if (identity) null else order;
                } else try self.output.ensureFrame(self.allocator, frame, self.rate, self.output_layout);
                if (!exactFrontStereo(&frame.ch_layout)) self.output.direct_stereo_in_wide = false;
                if (self.seek_target_ms) |target| {
                    const pts = frame.best_effort_timestamp;
                    if (pts != c.AV_NOPTS_VALUE) {
                        self.skip_frames = try self.demux.prerollFrames(pts, target, self.rate);
                        self.seek_target_ms = null;
                    }
                }
                const unconverted_delay = if (@import("builtin").os.tag == .ios and (self.ios_seek_pending != null or !self.ios_first_pcm_observed))
                    c.swr_get_delay(self.output.resampler, self.rate)
                else
                    0;
                const output = try self.output.convert(self.allocator, frame.extended_data, frame.nb_samples);
                const skip = @min(output.len / self.channels, self.skip_frames);
                self.skip_frames -= skip;
                const result = output[skip * self.channels ..];
                if (result.len != 0) {
                    if (@import("builtin").os.tag == .ios) {
                        const target = self.ios_seek_pending;
                        self.recordIosSeekEvidence(frame, output.len / self.channels, @intCast(skip), unconverted_delay);
                        if (!self.ios_first_pcm_observed) {
                            self.ios_first_pcm_observed = true;
                            const tb = self.demux.stream().time_base;
                            const origin = self.demux.streamOrigin() catch c.AV_NOPTS_VALUE;
                            const target_ms: i64 = if (target) |ms| @intCast(ms) else -1;
                            const verified_us: i64 = if (self.ios_seek_evidence) |e| std.math.cast(i64, e.position_us) orelse -1 else -1;
                            fa_ios_log_first_pcm(target_ms, frame.best_effort_timestamp, frame.pts, origin, tb.num, tb.den, self.rate, frame.sample_rate, @intCast(output.len / self.channels), @intCast(skip), unconverted_delay, verified_us);
                        }
                    }
                    return result;
                }
                continue;
            }
            if (received == c.AVERROR_EOF) return self.output.convert(self.allocator, null, 0);
            if (received == c.AVERROR_INVALIDDATA) return self.concealDamagedPacket();
            if (received != c.FA_AVERROR_EAGAIN) return error.DecodeFailed;
            if (self.eof) {
                if (self.flushed) return &.{};
                const sent = self.codec.send(null);
                if (sent < 0 and sent != c.AVERROR_EOF) return error.DecodeFailed;
                self.flushed = true;
                continue;
            }
            const packet = if (self.truehd_held or self.joc_held or self.replayTrueHdPacket()) self.demux.packet.? else try self.demux.nextPacket(self.source_input != null) orelse {
                self.eof = true;
                continue;
            };
            self.truehd_held = false;
            self.joc_held = false;
            const frames = c.av_rescale_q(packet.duration, self.demux.stream().time_base, .{ .num = 1, .den = @intCast(self.rate) });
            self.packet_frames = if (frames > 0 and frames <= self.rate) @intCast(frames) else 0;
            const sent = self.codec.send(packet);
            self.demux.releasePacket();
            if (sent == c.AVERROR_INVALIDDATA) return self.concealDamagedPacket();
            if (sent < 0) return error.DecodeFailed;
        }
    }
    fn concealDamagedPacket(self: *Decoder) ![]const f32 {
        if (@import("builtin").os.tag == .ios) self.ios_seek_pending = null;
        // Preserve the timeline across an isolated damaged packet. Do not hide a
        // broken stream indefinitely or return an empty buffer (which means EOF).
        if (self.damaged_packets >= 8 or self.packet_frames == 0) return error.DecodeFailed;
        self.damaged_packets += 1;
        self.codec.releaseFrame();
        return self.output.conceal(self.allocator, self.packet_frames);
    }
    pub fn tag(self: *const Decoder, key: [:0]const u8) ?[]const u8 {
        return self.demux.tag(key);
    }
    pub fn replayGain(self: *const Decoder, key: [:0]const u8) ?f32 {
        const value = self.tag(key) orelse return null;
        const db = std.fmt.parseFloat(f32, std.mem.trim(u8, std.mem.trimEnd(u8, value, "dB"), " ")) catch return null;
        return if (std.math.isFinite(db)) db else null;
    }
    pub fn cover(self: *const Decoder) ?[]const u8 {
        return self.demux.cover();
    }
};

test {
    _ = @import("../decode/truehd/conformance.zig");
    _ = @import("../decode/eac3_joc/validation.zig");
}
