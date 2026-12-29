//! An opt-in packet/native-frame bridge for the E-AC-3 JOC *basis* stage.
//! Do not call this on SWR output or publish its rows as object audio.
//! The demux/decoder orchestrator must provide the same access unit, validated
//! timestamp, and FFmpeg PCM with DRC, heavy compression and target level off.
const std = @import("std");
const basis = @import("basis.zig");
const matrix = @import("matrix.zig");
const qmf = @import("reconstruction.zig");

/// Generic over the build's pinned translate-c module so portable coefficient
/// code does not depend on FFmpeg.
pub fn Bridge(comptime c: type) type {
    return struct {
        const Self = @This();

        pub const PcmCarrier = struct {
            full_band: [qmf.max_input_channels]basis.Plane = undefined,
            base_lfe: ?basis.Plane = null,
        };

        pub const Result = struct {
            clock: basis.Outcome,
            raw_oamd: basis.carrier.Payload,
            has_base_lfe: bool,
        };

        decoder: basis.Decoder,
        pcm: PcmCarrier = .{},

        /// Configure an unopened dedicated FFmpeg E-AC-3 context for native
        /// sample rate/channel decode. Do not modify the ordinary PCM fallback
        /// context because changing its DRC policy would alter existing sound.
        pub fn configureBaseCodec(context: *c.AVCodecContext) !void {
            if (c.av_opt_set_double(context, "drc_scale", 0, c.AV_OPT_SEARCH_CHILDREN) < 0 or
                c.av_opt_set_int(context, "target_level", 0, c.AV_OPT_SEARCH_CHILDREN) < 0 or
                c.av_opt_set_int(context, "heavy_compr", 0, c.AV_OPT_SEARCH_CHILDREN) < 0)
                return error.UnavailableBaseDecoderOptions;
        }

        pub fn init(bank: *const qmf.Bank, tables: *const matrix.Tables) Self {
            return .{ .decoder = .init(bank, tables) };
        }

        /// Caller must match packet and frame using decoder timestamps and
        /// handle flush/seek discontinuity. The LFE copy (if present) remains
        /// readable in pcm.base_lfe until the next call. No retained AVFrame
        /// pointers are transferred to the downstream queue.
        pub fn decode(self: *Self, packet: []const u8, frame: *const c.AVFrame, first_media_frame: u64, discontinuity: bool, scratch: []u8, rows: []basis.Plane) !?Result {
            const found = (basis.carrier.probePacket(packet, .observed_vendor) catch |err| {
                self.decoder.reset();
                return err;
            }) orelse {
                self.decoder.reset();
                return null;
            };
            errdefer self.decoder.reset();
            const coded = try found.pair.joc.copy(scratch);
            var parsed: matrix.Frame = undefined;
            try matrix.Frame.parse(coded, self.decoder.tables, &parsed);
            const clock = try self.decodeParsed(&parsed, frame, first_media_frame, discontinuity, rows);
            return .{ .clock = clock, .raw_oamd = found.pair.oamd, .has_base_lfe = self.pcm.base_lfe != null };
        }

        pub fn decodeParsed(self: *Self, parsed: *const matrix.Frame, frame: *const c.AVFrame, first_media_frame: u64, discontinuity: bool, rows: []basis.Plane) !basis.Outcome {
            errdefer self.decoder.reset();
            try self.copyBase(frame, parsed.downmix_index, parsed.input_count);
            return self.decoder.decodeFrame(parsed, .{
                .planes = self.pcm.full_band[0..parsed.input_count],
                .sample_rate_hz = basis.sample_rate,
                .downmix_index = parsed.downmix_index,
                .first_media_frame = first_media_frame,
                .discontinuity = discontinuity,
            }, rows);
        }

        pub fn copyBase(self: *Self, frame: *const c.AVFrame, downmix: u3, channels: usize) !void {
            if (frame.format != c.AV_SAMPLE_FMT_FLTP or frame.sample_rate != basis.sample_rate or
                frame.nb_samples != basis.samples_per_unit or frame.extended_data == null or
                frame.decode_error_flags != 0 or frame.flags & c.AV_FRAME_FLAG_CORRUPT != 0)
            {
                return error.UnsupportedBasePcm;
            }
            const layout = &frame.ch_layout;
            const common: [5]c.enum_AVChannel = .{
                c.AV_CHAN_FRONT_LEFT, c.AV_CHAN_FRONT_RIGHT, c.AV_CHAN_FRONT_CENTER,
                c.AV_CHAN_SIDE_LEFT,  c.AV_CHAN_SIDE_RIGHT,
            };
            const positional = common ++ @as([2]c.enum_AVChannel, switch (downmix) {
                0, 3 => .{ c.AV_CHAN_NONE, c.AV_CHAN_NONE },
                1 => .{ c.AV_CHAN_BACK_LEFT, c.AV_CHAN_BACK_RIGHT },
                2, 4 => .{ c.AV_CHAN_TOP_FRONT_LEFT, c.AV_CHAN_TOP_FRONT_RIGHT },
                else => return error.UnsupportedBasePcm,
            });
            const lfe = c.av_channel_layout_index_from_channel(layout, c.AV_CHAN_LOW_FREQUENCY);
            if (layout.nb_channels != channels + @as(usize, @intFromBool(lfe >= 0)))
                return error.UnsupportedBasePcm;
            for (positional[0..channels], self.pcm.full_band[0..channels]) |id, *buf| {
                const lane = c.av_channel_layout_index_from_channel(layout, id);
                if (lane < 0) return error.UnsupportedBasePcm;
                try copyPlane(frame, @intCast(lane), buf);
            }
            self.pcm.base_lfe = null;
            if (lfe >= 0) {
                var copy: basis.Plane = undefined;
                try copyPlane(frame, @intCast(lfe), &copy);
                self.pcm.base_lfe = copy;
            }
        }

        fn copyPlane(frame: *const c.AVFrame, index: usize, into: *basis.Plane) !void {
            const ptr = frame.extended_data[index];
            if (ptr == null or @intFromPtr(ptr) % @alignOf(f32) != 0) return error.InvalidBasePcm;
            const data: [*]const f32 = @ptrCast(@alignCast(ptr));
            for (into, data[0..basis.samples_per_unit]) |*out, sample| {
                if (!std.math.isFinite(sample)) return error.InvalidBasePcm;
                out.* = sample;
            }
        }
    };
}
